# Sending context

**`M-x herdrel-send-context`** (`C-c h e`, also in `herdrel-menu`) uses
the selection or the current line. The prompt shows the range and the
project agent when there is a single match.

For example, select a few lines and press `C-c h e r p` to paste a reference
without submitting it. Use `C-c h e c c` to put the code in a draft instead.

## Choose the content

| First key | Content |
| --- | --- |
| `r` | Reference such as `src/main.el:12-18` |
| `f` | File path without line numbers |
| `t` | Plain text |
| `c` | Code with path, lines and a Markdown fence |
| `b` | Whole accessible buffer as code, with path and line range |

Press `b` then choose an action directly. This ignores the selection,
includes unsaved edits and respects narrowing. Use `C-x h` then `t`
for plain text instead.
To send a diff hunk, select its lines in `diff-mode`. Within one
unified hunk, `r` references the selected source lines (the current line
without a selection) and `f` references the source file. Deletion-only
ranges are marked `(old)`. Without a source location, `t`, `c` and `b`
are available. In a diff, `b` sends the diff buffer itself.

## Choose an action

Use `i` to add an instruction. Press `i` again and
submit a blank line to clear it. Spaces are literal and TAB completes
`herdrel-context-instructions`. A `C-u` prefix also prompts for an
instruction on Paste, Submit and Run.

| Action | Automatic target | Pick a target |
| --- | --- | --- |
| Paste without Enter | `p` | `P` |
| Submit with Enter | — | `s` |
| Append to the latest draft for this Core and terminal | `c` | `C` |
| Start a separate draft | `n` | `N` |

Repeat `r c` across files to collect inline references. Other additions
start a new paragraph. Use `r n` to start a different question without
changing the earlier draft. Plain text drops one final newline.

## Run a new agent

Press **`r` at the action prompt** to start a new agent with the chosen
content as its first task. For example, select a task in an Org or Markdown
buffer and press `C-c h e t r` for plain text. To send code with a note,
choose `c`, then `i`, type the note, press `RET` and choose `r`. At the
first prompt `r` still means a file reference.

Run follows the [usual machine, group and directory prompts](usage.md#start-or-duplicate-a-terminal).
Edit the prefilled `herdrel-agent-command` to choose an installed agent. The
option may be a command string or an argv list such as `("codex" "--no-daemon")`.
A blank command is rejected. Run works even without any live terminals.
It leaves your last destination for Paste and Compose unchanged.

Herdrel opens the new terminal and waits asynchronously for up to 30 seconds
for Core to report `idle` or `done` via OSC 7501. A blocked or failed agent,
a program without status reports or a lost attachment gets no automatic
submission. Check the terminal before sending manually. Herdrel never retries
the task automatically.

## Choose a terminal

The picker lists project terminals first. Its prompt shows the default
for RET. The last eligible destination in the same Core and project
(or directory outside a project) takes priority over the project agent.
A unique project agent reporting status is the automatic target, including
in mapped TRAMP projects. Paste excludes blocked agents, observers and
terminals in copy mode.

For a background terminal, Herdrel attaches temporarily at its current
dimensions and detaches after pasting. Core can transfer size control on
user input. Multiline text and tabs need bracketed paste. Herdrel waits
asynchronously for up to one second for the initial replay to enable it.
Use `M-x herdrel-switch` to inspect the destination before submitting.

## File references

References use the target's working directory when possible and point
to the saved file. Set `herdrel-context-reference-prefix` to `"@"` for
agents using that syntax. With `herdrel-context-reference-quoting` set
to `auto`, paths with spaces use backslash escapes with a prefix and
double quotes without one. Choose `escape`, `double` or `literal` to
override this. Remote references require a matching
[`herdrel-machine-tramp-alist` entry](configuration.md#writable-remote-editing-via-tramp).

## Compose and send a region

- Select a code region in any source buffer and run **`M-x herdrel-send-region`** (`C-c h w`) to send the snippet with relative path, line range (`L12-L34`), and Markdown code fence (use `C-u` to prepend an instruction).
- Run **`M-x herdrel-compose`** (`C-c h C`) to open a dedicated compose buffer (pre-filled if a region is active). Write freely with full Emacs editing, then press **`C-c C-c`** to send or **`C-c C-k`** to cancel.

![Herdrel Compose prefilled with the selected lines of search.js, the file name, and the line range](showcase/compose-region.jpg)

*Select a function, open Compose, and add your question below the code before sending it to Pi.*

See [Wrap editor context delivery](lisp.md#wrap-editor-context-delivery) to
bind a specific format and action to a custom command.
