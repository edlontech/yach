defmodule Yach.Session.Progress do
  @moduledoc "Detects repeated tool batches with unchanged results within one turn."

  @max_period 4

  @doc "Returns the updated fingerprint history and the shortest repeated period, if any."
  @spec observe([binary()], [map()], String.t()) :: {[binary()], pos_integer() | nil}
  def observe(history, batch, cwd) do
    if batch == [] or Enum.any?(batch, &wait?/1) do
      {[], nil}
    else
      compare(history, batch, cwd)
    end
  end

  defp wait?(%{"tool_name" => name, "tool_input" => %{"action" => "wait"}}),
    do: name in ["jobs", "agents"]

  defp wait?(_), do: false

  defp compare(history, batch, cwd) do
    fingerprint = batch |> Enum.map(&entry(&1, cwd)) |> Enum.sort() |> digest()
    recent = [fingerprint | history]

    period =
      Enum.find(1..@max_period, fn n ->
        {cycle, rest} = Enum.split(recent, n)
        cycle == Enum.take(rest, n)
      end)

    {Enum.take(recent, 2 * @max_period - 1), period}
  end

  defp entry(
         %{"tool_name" => "read", "tool_input" => %{"path" => path}, "tool_response" => text},
         cwd
       )
       when is_binary(path) do
    digest({:read, Path.expand(path, cwd), text})
  end

  defp entry(call, _cwd), do: digest(Map.delete(call, "tool_use_id"))

  defp digest(term), do: :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
end
