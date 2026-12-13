# Using the TUI

The terminal client is one way to drive a Yach session. It subscribes to the
session's events and sends your input back; the session itself lives in the
runtime, so closing the client does not lose anything.

## Prompting

Type and press Enter. Shift-Enter or Alt-Enter inserts a newline, and pasting
multi-line text works. Up and Down walk through your earlier prompts in this
session, like shell history. Down past the newest one brings back what you
were typing.

**Editor:** Ctrl-G opens the prompt in your editor (`$VISUAL`, else
`$EDITOR`, else `vi`). Save and quit to put the text back in the input, then
press Enter to send it. Quitting with an error, such as Vim's `:cq`, keeps the
input as it was. GUI editors need their wait flag, for example
`EDITOR="code --wait"`.

**While a turn runs**, you can keep typing. New prompts wait above the input
and join the turn as soon as the running tool calls finish, so the model reads
them mid-task. If the turn ends first, the next queued prompt starts a new
turn. Esc cancels the running turn and keeps the queue.

**Files:** type `@` and part of a path to open a menu of project files,
ranked fuzzily (`@ytmod` finds `apps/yach_tui/lib/yach_tui/model.ex`). Up and
Down move, Tab or Enter replaces the mention with the path. The list honours
`.gitignore` and comes from `rg --files`, or `git ls-files` without ripgrep.
The model gets the plain path and reads the file when it needs to.

**Images:** mention an image path in the prompt, or drag the file into the
terminal, and it goes to the model as a picture:

```text
what is wrong in ./shot.png
```

PNG, JPEG, GIF and WebP up to 5 MB work, with absolute, `~` or relative paths.
The model can also open images itself with the `read` tool, and sees the
images MCP tools return, such as screenshots. Those show in the transcript
after the tool call, under a line naming the tool. Terminals with Kitty, Sixel
or iTerm2 graphics show pictures inline; others get a half-block preview.

**Pasting:** a paste with a line break or over 200 characters shows in the
input as a coloured `[text #1 (120 tokens)]`, and a pasted or dropped image
path as `[image #1]`. The full text is sent when you press Enter, and Ctrl-G
opens it in your editor. Editing a placeholder by hand turns it into plain
text.

## Moving around

Tab cycles focus: input, transcript, diff panel (when shown), queue (when not
empty), and back. Esc returns to the input.

- In the **transcript**, Up/Down/PageUp/PageDown select a message and Enter
  expands a tool call or reasoning block.
- In the **diff panel**, the same keys scroll.
- In the **queue**, Delete or Backspace removes the selected prompt.

The mouse wheel scrolls whatever is under the pointer, and you can drag the
scrollbar. Dragging over the transcript selects text and copies it on release
(`pbcopy`, `wl-copy`, `xclip`, `xsel`, or an OSC 52 escape over SSH). Hold
Shift (Option in iTerm2) to use your terminal's own selection instead, or turn
off `tui.mouse_capture`.

## What's on screen

- **Status line:** model, permission mode, reasoning effort, `git <branch>` or
  `jj <bookmark>` with `±<n>` changed files, cache state, running jobs, and
  segments set by plugins. On a Claude or ChatGPT plan it also shows how much
  of the 5-hour and weekly limits is used (`5h 34% · wk 12%`), as reported by
  the latest response; it turns yellow at 80%.
- **Diff panel:** while the repository has uncommitted changes, it shows the
  diff against the last commit, including changes made outside Yach. `/diff`
  toggles it and `tui.diff_panel_position` docks it on any side. It hides
  itself when the terminal is too narrow.
- **Task list:** when the model plans multi-step work with its `todo` tool,
  the list sits above the input and survives `/resume`.
- **Panels:** status boards above the input. In `/panels`, press Enter on an
  active panel to open it. Action rows appear below the fields. Select one
  and press Enter to run it and return to the main view. See
  [Panel actions](panels.md#actions).
- **Questions:** when the model calls `ask_user_question`, a panel opens below
  the input. Up/Down move, Space toggles in a multi-select, Enter answers, the
  last row lets you type your own answer, and Esc cancels.
- **Reasoning:** model thinking shows as collapsed blocks. Ctrl-T or
  `/thinking` hides or shows them. For supported OpenAI and ChatGPT models,
  these blocks show the provider's reasoning summary when it returns one.
  If the model defaults to no reasoning, try `/effort low`.

## Permission mode and effort

Shift-Tab cycles the permission mode: **ask** (dim), **auto** (yellow) and
**yolo** (red). `/permissions-mode auto` sets one directly. See
[Permissions](permissions.md) for what each mode does.

`/effort high` sets reasoning effort (`none`, `minimal`, `low`, `medium`,
`high`, `xhigh`). Bare `/effort` cycles it and `/effort default` goes back to
the provider default. Both settings are saved with the session and carried
into `/new` and `/fork`.

## Commands

Type `/` to see completions.

| Command | What it does |
|---|---|
| `/models` | pick the session's model; `/models refresh` lists ChatGPT plan models again first |
| `/new` | fresh session, same model and directory |
| `/sessions`, `/resume` | reopen a session from this project, or from any project |
| `/fork` | branch a new session from an earlier message |
| `/compact [instructions]` | summarise older history to free context |
| `/effort`, `/permissions-mode` | see above |
| `/skill`, `/skill <name>` | toggle skills, or arm one for the next prompt |
| `/tools` | list the tools the session can call |
| `/agents` (Ctrl-O), `/agent`, `/team` | work with [agents](agents.md) |
| `/agents-view` | watch and prompt every running [agent](agents.md#watching-the-team) side by side |
| `/jobs` | [background jobs](background-jobs.md) |
| `/panels` | [panels](panels.md) |
| `/mcp` | [MCP servers](mcp.md) |
| `/a2a` | [A2A agents](a2a.md) |
| `/plugins` | view, stop and configure [plugins](plugins.md) |
| `/codemode` | toggle the [codemode](codemode.md) tool |
| `/usage` | token and cost history by day, model or project |
| `/diff`, `/thinking` | toggle the diff panel or reasoning blocks |
| `/settings` | view and change [settings](configuration.md) |
| `/login`, `/logout` | [sign in](models-and-sign-in.md) to providers |
| `/help` | list commands |
| `/quit` (Ctrl-C) | exit |

Pickers share the same keys: type to filter, Enter to choose, Esc to close.
In `/usage`, Left/Right switch between Day, Model and Project and Up/Down
change the period. Plan usage (ChatGPT, Claude) shows as a separate cost, and
`≥` marks totals that include unpriced calls.

## Vim mode

Turn on `tui.vim_mode` and the input starts in insert mode. The status line
shows `INSERT`, `NORMAL`, `VISUAL` or `V-LINE`. Pickers, dialogs and `/usage`
keep their usual keys.

**Input.** Esc enters normal mode, and Esc again cancels the running turn.

- Move with `h` `l` `w` `b` `e` `0` `^` `$`. `j` and `k` move between lines,
  and on the first or last line they browse earlier prompts.
- Delete with `x` `dd` `D` `cc` `C`, insert with `i` `a` `I` `A` `o` `O`.
- `p` and `P` paste the last yank, `u` undoes, Ctrl-r redoes.
- Enter sends the prompt and returns to insert mode.

Deleted text is not yanked.

**Panes.** Ctrl-w `h` `j` `k` `l` moves focus in that direction, Ctrl-w `w`
cycles like Tab, and Ctrl-w `H` `J` `K` `L` docks the diff panel left, bottom,
top or right.

**Transcript.** `j` `k` select, Ctrl-d and Ctrl-u page, `gg` and `G` jump to
the ends, Enter expands, and `yy` copies the selected message (or a tool
call's result).

**Visual mode.** `v` starts a selection, `V` selects whole rows. Move with
`h` `j` `k` `l` `0` `$` `gg` `G`, copy with `y`, cancel with Esc. The
selection covers what is on screen, so text scrolling in during a turn moves
under it.

**Diff panel and queue.** `j` `k` scroll or select, Ctrl-d and Ctrl-u page,
`gg` and `G` jump, and `dd` removes the selected queued prompt.

There are no counts, text objects or `:` commands.
