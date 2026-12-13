defmodule YachTui.App do
  @moduledoc """
  The terminal client process: a thin `ExRatatui.App` adapter around
  `YachTui.Model` and `YachTui.View`.

  It routes terminal input and session events into the Model, runs the
  effects the Model returns against `Yach.Session`, `Yach.Sessions`,
  `Yach.Team`, `Yach.Settings`, `Yach.Auth.ChatGPT`, `Yach.Auth.Claude` and
  `Yach.Auth.ApiKey`, and
  feeds each outcome back with `YachTui.Model.effect_result/3`. These are the
  only side effects in the client besides headless measurement. A finished
  text selection redraws the frame headlessly and hands the selected text to
  `YachTui.Clipboard`. `{:edit_input, text}` runs `YachTui.Editor` inside
  the event callback, which keeps the runtime from drawing or reading input
  while the editor owns the terminal, then queues `:repainted` so the frame
  after the blank repaint frame is drawn in full.

  Options: `session_id` (required), `login` (open the `/login` picker on
  launch), plus `test_mode` and `name`, which pass through to the ex_ratatui
  runtime.
  """
  use ExRatatui.App

  alias ExRatatui.Event
  alias Yach.Auth.ApiKey
  alias Yach.Auth.ChatGPT
  alias Yach.Auth.Claude
  alias Yach.MCP.Catalog
  alias Yach.Session
  alias Yach.Sessions
  alias YachTui.Alert
  alias YachTui.Browser
  alias YachTui.Clipboard
  alias YachTui.Commands
  alias YachTui.Editor
  alias YachTui.Model
  alias YachTui.Selection
  alias YachTui.View

  @event_batch 100

  @impl true
  def mount(opts) do
    {width, height} = Keyword.get(opts, :test_mode) || terminal_size()

    {model, effects} =
      Model.new(Keyword.fetch!(opts, :session_id),
        textarea: ExRatatui.textarea_new(),
        width: width,
        height: height,
        login: Keyword.get(opts, :login, false),
        show_thinking: Yach.Settings.get("tui.show_thinking"),
        vim: Yach.Settings.get("tui.vim_mode"),
        mouse_capture: Keyword.get(opts, :mouse_capture, false)
      )

    # Detects Kitty / Sixel / iTerm2 support so attached images draw as pixels.
    {:ok, run(model, effects), probe_image_protocol: true}
  end

  @impl true
  def render(model, frame), do: View.render(model, frame)

  @impl true
  def handle_event(%Event.Key{} = key, model) do
    {reply, model, effects} = Model.handle_key(model, key)
    {reply, run(model, effects)}
  end

  def handle_event(%Event.Mouse{} = mouse, model) do
    {model, effects} = Model.handle_mouse(model, mouse)
    {:noreply, run(model, effects)}
  end

  def handle_event(%Event.Paste{content: content}, model) do
    {model, effects} = Model.paste(model, content)
    {:noreply, run(model, effects)}
  end

  def handle_event(%Event.Resize{width: width, height: height}, model),
    do: {:noreply, Model.resize(model, width, height)}

  def handle_event(_event, model), do: {:noreply, model}

  @impl true
  def handle_info(%Yach.Event{} = event, model),
    do: {:noreply, apply_events(model, event, @event_batch)}

  def handle_info(:tick, model), do: {:noreply, Model.tick(model)}
  def handle_info(:repainted, model), do: {:noreply, %{model | repaint: false}}

  def handle_info({ChatGPT, outcome}, model) do
    {model, effects} = Model.auth_outcome(model, outcome)
    {:noreply, run(model, effects)}
  end

  def handle_info({Claude, outcome}, model) do
    {model, effects} = Model.auth_outcome(model, outcome, :claude)
    {:noreply, run(model, effects)}
  end

  def handle_info(_message, model), do: {:noreply, model}

  # Applies `event` and up to `budget - 1` session events queued behind it,
  # measuring the transcript once at the end of the burst. Mailbox length can't
  # mark the end: the local runtime always keeps its next `:poll` queued.
  defp apply_events(model, event, budget) do
    receive do
      %Yach.Event{} = next when budget > 1 ->
        model |> apply_event(event, false) |> apply_events(next, budget - 1)
    after
      0 -> apply_event(model, event, true)
    end
  end

  defp apply_event(model, event, measure?) do
    {model, effects} = Model.apply_event(model, event, measure?)
    run(model, effects)
  end

  defp run(model, []), do: model

  defp run(model, [effect | rest]) do
    {model, more} = Model.effect_result(model, effect, execute(effect, model))
    run(model, more ++ rest)
  end

  defp execute(:attach, %Model{root_id: root, session_id: id}) do
    Session.unsubscribe(root)
    :ok = Session.subscribe(root)
    Session.detach_client(root)

    with %{info: info} = state <- load_viewed(id, root),
         {:ok, client_id} <- Session.attach_client(root) do
      Map.merge(state, %{
        client_id: client_id,
        vcs: Session.vcs(root),
        ask_trust?: Yach.ProjectTrust.needs_prompt?(info.cwd)
      })
    end
  end

  defp execute({:view, id}, %Model{root_id: root, session_id: old}) do
    resubscribe(old, id, root)

    with {:error, _} = error <- load(id) do
      resubscribe(id, old, root)
      error
    end
  end

  defp execute({:ui_reply, request_id, reply}, model),
    do: Session.ui_reply(model.root_id, request_id, reply)

  defp execute({:check_trust, cwd}, _model), do: Yach.ProjectTrust.needs_prompt?(cwd)

  defp execute({:trust, cwd}, _model) do
    with :ok <- Yach.ProjectTrust.grant(cwd),
         :ok <- Yach.Plugins.reload(cwd),
         do: Yach.Plugins.install_missing(cwd)
  end

  defp execute({:prompt, text}, model), do: Session.prompt(model.session_id, text)

  defp execute({:command, name, args}, model),
    do: Session.command(model.session_id, name, args)

  defp execute(:load_commands, model), do: command_list(model)
  defp execute(:load_files, model), do: YachTui.Completion.list_files(model.cwd)

  defp execute(:cancel, model), do: Session.cancel(model.session_id)
  defp execute({:dequeue, prompt_id}, model), do: Session.dequeue(model.session_id, prompt_id)
  defp execute({:open_picker, :sessions}, _model), do: Sessions.list()

  defp execute({:open_picker, {:project_sessions, cwd}}, _model),
    do: Sessions.list(cwd: cwd)

  defp execute({:open_picker, :models}, _model), do: Yach.Models.available()
  defp execute(:refresh_models, _model), do: Yach.Models.available(refresh: true)
  defp execute({:open_picker, :agents}, model), do: Yach.Team.roster(model.root_id)
  defp execute({:stop_agent, handle}, model), do: Yach.Team.stop(model.root_id, handle)
  defp execute(:agents_view, model), do: Yach.Team.roster(model.root_id)
  defp execute({:watch_agents, members}, model), do: Enum.flat_map(members, &watch(&1, model))

  defp execute({:unwatch_agents, ids}, model) do
    for id <- ids, id not in [model.root_id, model.session_id], do: Session.unsubscribe(id)
    :ok
  end

  defp execute({:prompt_agent, id, text}, _model), do: Session.prompt(id, text)
  defp execute({:kill_job, id}, model), do: Session.kill_job(model.session_id, id)

  defp execute({:open_picker, :jobs}, model), do: Session.jobs(model.session_id)
  defp execute({:open_picker, :panels}, model), do: panels(model)
  defp execute({:open_picker, {:panel, _name}}, model), do: Session.panels(model.root_id)
  defp execute({:activate_panel, name}, model), do: Session.activate_panel(model.root_id, name)

  defp execute({:deactivate_panel, name}, model),
    do: Session.deactivate_panel(model.root_id, name)

  defp execute({:run_panel_action, name, action}, model),
    do: Session.run_panel_action(model.root_id, name, action)

  defp execute({:delete_panel_structure, scope, name}, model),
    do: Yach.Panels.delete(model.cwd, scope, name)

  defp execute({:open_picker, {:job_output, _id}}, model), do: Session.jobs(model.session_id)
  defp execute({:usage_report, period}, _model), do: Yach.Usage.report(period)

  defp execute({:open_picker, :skills}, model),
    do: {Yach.Skills.catalog(model.cwd), Yach.Skills.load_stats()}

  defp execute({:open_picker, :tools}, model), do: Yach.Plugins.entries(model.cwd).tools

  defp execute({:open_picker, :mcp}, model),
    do: Catalog.servers(Yach.ProjectTrust.scope_keys(model.cwd))

  defp execute({:open_picker, {:mcp_tools, server}}, model),
    do: Catalog.tools(Yach.ProjectTrust.scope_keys(model.cwd), server)

  defp execute({:open_picker, :plugins}, model), do: Yach.Plugins.list(model.cwd)

  defp execute({:open_picker, {:plugin, id}}, model), do: Yach.Plugins.details(model.cwd, id)

  defp execute({:mcp_server, server, enabled?}, model),
    do: Catalog.set_server_enabled(model.cwd, server, enabled?)

  defp execute({:mcp_lifecycle, server, lifecycle}, model),
    do: Catalog.set_server_lifecycle(model.cwd, server, lifecycle)

  defp execute({:mcp_tool, server, tool, enabled?}, model),
    do: Catalog.set_tool_enabled(model.cwd, server, tool, enabled?)

  defp execute({:skill, name, enabled?}, _model), do: Yach.Skills.set_enabled(name, enabled?)

  defp execute({:open_picker, :settings}, _model) do
    problems =
      case Yach.Settings.load() do
        {:ok, warnings} -> warnings
        {:error, message} -> ["#{Yach.Settings.path()}: #{message}"]
      end

    {Yach.Settings.list(), problems}
  end

  defp execute({:set_setting, key, value}, _model), do: Yach.Settings.set(key, value)
  defp execute({:set_secret, key, value}, _model), do: Yach.Settings.put_secret(key, value)
  defp execute({:cycle_setting, key}, _model), do: Yach.Settings.cycle(key)
  defp execute({:reset_setting, key}, _model), do: Yach.Settings.reset(key)

  defp execute({:set_model, spec}, model), do: Session.set_model(model.session_id, spec)
  defp execute({:set_mode, mode}, model), do: Session.set_mode(model.session_id, mode)
  defp execute({:start, opts}, _model), do: Sessions.start(opts)
  defp execute({:resume, id}, _model), do: Sessions.resume(id)
  defp execute({:resume_view, id}, _model), do: Sessions.resume(id)
  defp execute({:fork, row_id}, model), do: Sessions.fork(model.session_id, row_id)

  defp execute({:switch, _id}, model) do
    Session.detach_client(model.root_id)
    Session.unsubscribe(model.session_id)
    Session.unsubscribe(model.root_id)
  end

  defp execute({:login, :start}, _model), do: ChatGPT.start_login(self())
  defp execute({:login, :claude}, _model), do: Claude.start_login(self())
  defp execute({:login, {:complete, url}}, _model), do: complete_login(url)
  defp execute(:logout, _model), do: ChatGPT.logout()
  defp execute({:logout, :claude}, _model), do: Claude.logout()
  defp execute({:open_picker, :login}, _model), do: [chat_gpt(), claude() | ApiKey.providers()]

  defp execute({:open_picker, :logout}, _model),
    do:
      Enum.filter(
        [chat_gpt(), claude() | ApiKey.providers()],
        &(&1.source in [:signed_in, :keychain])
      )

  defp execute({:save_api_key, provider, key}, _model), do: ApiKey.put(provider.id, key)
  defp execute({:delete_api_key, provider}, _model), do: ApiKey.delete(provider.id)
  defp execute({:adopt_model, _provider}, _model), do: Yach.Models.available()
  defp execute({:open_browser, url}, _model), do: Browser.open(url)
  defp execute({:alert, title, body}, _model), do: Alert.send(title, body)

  defp execute({:copy, text}, _model) when is_binary(text) do
    Clipboard.copy(text)
    {:ok, text}
  end

  defp execute({:copy, selection}, model), do: copy(selection, model)

  defp execute({:edit_input, text}, model) do
    result = Editor.edit(text, model.mouse_capture)
    send(self(), :repainted)
    result
  end

  defp execute({:timer, :start}, _model), do: :timer.send_interval(1_000, :tick)
  defp execute({:timer, :stop}, model), do: :timer.cancel(model.timer)

  # Redraws the frame headlessly to read the selected cells, the same way
  # `YachTui.Measure` reads widget heights.
  defp copy(selection, %Model{width: width, height: height} = model) do
    with terminal when is_reference(terminal) <- ExRatatui.init_test_terminal(width, height),
         :ok <-
           ExRatatui.draw(
             terminal,
             View.render(model, %ExRatatui.Frame{width: width, height: height})
           ),
         screen when is_binary(screen) <- ExRatatui.get_buffer_content(terminal) do
      text = Selection.text(selection, screen)
      if text != "", do: Clipboard.copy(text)
      {:ok, text}
    end
  end

  defp panels(model) do
    case Session.panels(model.root_id) do
      {:error, _reason} = error -> error
      active -> {active, Yach.Panels.list(model.cwd)}
    end
  end

  # Subscribes to a teammate for the agents view, unless the root or viewed
  # subscription already delivers its events, then loads what its tile shows.
  # A member gone in between is skipped.
  defp watch(member, model) do
    id = member.session_id
    if id not in [model.root_id, model.session_id], do: :ok = Session.subscribe(id)

    with status when is_atom(status) <- Session.status(id),
         history when is_list(history) <- Session.history(id) do
      [%{member: member, status: status, history: history, textarea: ExRatatui.textarea_new()}]
    else
      _error ->
        if id not in [model.root_id, model.session_id], do: Session.unsubscribe(id)
        []
    end
  end

  defp load(id) do
    with %{} = info <- Session.info(id),
         status when is_atom(status) <- Session.status(id),
         history when is_list(history) <- Session.history(id),
         queue when is_list(queue) <- Session.queue(id),
         segments when is_map(segments) <- Session.segments(id),
         widgets when is_map(widgets) <- Session.widgets(id) do
      %{
        info: info,
        status: status,
        history: history,
        queue: queue,
        segments: segments,
        widgets: widgets
      }
    end
  end

  # Loads the viewed session, or the root when a viewed teammate is gone, so
  # the root client is attached either way. `session_id` names the one loaded.
  defp load_viewed(id, root) do
    case load(id) do
      %{} = state ->
        Map.put(state, :session_id, id)

      error when id == root ->
        error

      _error ->
        resubscribe(id, root, root)
        with %{} = state <- load(root), do: Map.put(state, :session_id, root)
    end
  end

  # Moves the viewed subscription from `from` to `to`; the root subscription
  # stays put so its asks keep arriving.
  defp resubscribe(from, to, root) do
    if from != root, do: Session.unsubscribe(from)
    if to != root, do: :ok = Session.subscribe(to)
  end

  defp chat_gpt do
    source = if match?({:signed_in, _}, ChatGPT.status()), do: :signed_in
    %{id: :chatgpt, name: "ChatGPT (subscription)", env: nil, source: source}
  end

  defp claude do
    source = if match?({:signed_in, _}, Claude.status()), do: :signed_in
    %{id: :claude, name: "Claude Pro/Max (subscription)", env: nil, source: source}
  end

  # A pasted redirect URL belongs to whichever sign-in is waiting for it.
  defp complete_login(url) do
    with {:error, claude} <- Claude.complete_login(url),
         {:error, :no_pending_login} <- ChatGPT.complete_login(url) do
      {:error, claude}
    end
  end

  defp command_list(model) do
    commands =
      if model.cwd,
        do: Yach.Plugins.entries(model.cwd).commands,
        else: Yach.Command.Registry.list()

    runtime = for entry <- commands, do: {"/" <> entry.name, entry.description}
    Commands.list() ++ Enum.sort(runtime)
  end

  defp terminal_size do
    case ExRatatui.terminal_size() do
      {:error, _reason} -> {80, 24}
      size -> size
    end
  end
end
