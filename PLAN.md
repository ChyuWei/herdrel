# herdrel Implementation Plan (P0 / P1 MVP / P2)

Status: P0, P1 (MVP), and P2 (including optional Evil adaptation) are implemented and verified with strict byte-compilation (7 modules, zero warnings), ERT unit tests, and isolated `hc 0.1.23` end-to-end integration tests. Remaining external verification is limited to live `size_control: true` testing on `hc 0.1.24+` and interactive GUI polish. See [ARCHITECTURE.md](ARCHITECTURE.md) and [AGENTS.md](AGENTS.md).

## Overview and MVP Scope

- **P0 (Foundation Verification & Core Engine)**: De-risk VT selection, binary framing + `jsonrpc-connection` + independent events channel, single-thread backpressure, and `SIZE_CONTROL` via isolated spikes, then solidify the core modules.
- **P1 (Daily-Usable MVP)**: Cover Herdr App's core daily workflows inside Emacs (terminal lifecycle, agent monitoring/seen/pinned/jumping, logical groups, remote machines, files & diffs, disconnect recovery).
- **P2 (Deep Emacs Ecosystem Integrations)**: Leverage Emacs's editing and extension protocols (region sending, compose buffer, `project.el`, `bookmark`/`desktop`, mode-line & desktop notifications, TRAMP mapping, `terminal.put_*` uploads, optional Evil support).

### Herdr App Capability Mapping

| Herdr App Capability | herdrel Design | Phase |
| --- | --- | --- |
| Launch shell / Agent (templates, cwd, initial task) | `herdrel-run` / `herdrel-run-template` (`terminal.run` + `templates.list`) | P1 (MVP) |
| Terminal I/O, scroll, search, copy, paste, key forwarding | `herdrel-vt` input/read-only modes, `ghostel-send-next-key`, bracketed paste | P0 |
| Attach, silent detach, interrupt, kill, remove finished | `herdrel-attach`, kill-buffer detach, `herdrel-interrupt`, `herdrel-kill`, `herdrel-rm` | P1 (MVP) |
| Peek / read-only observe without stealing size | `herdrel-observe` (`observe: true` + `resize_notifications` / `SIZE_CONTROL`) | P1 (MVP) |
| Agents list, status, turns, sub-agent nesting | `herdrel-list` (`tabulated-list-mode`) + `herdrel-switch` (`completion-metadata`) | P1 (MVP) |
| Seen/unread (`herdr.seen`) and pin (`herdr.pinned`) | Foreground visibility seen tracking, `herdrel-mark-unread`, `herdrel-toggle-pin` | P1 (MVP) |
| Jump to next agent needing attention | `herdrel-next-attention`, `herdrel-next` / `herdrel-prev` | P1 (MVP) |
| Logical grouping (replacing Spaces/Tabs) & restart recovery | Core `herdrel` document (CAS) + `herdrel.*` labels | P1 (MVP) |
| Remote machines & cross-machine terminals | `herdrel-machines`, `machine.add/connect/rename/rm`, remote `run`/`attach` | P1 (MVP) |
| Inspect code files & git diffs | Local `default-directory` sync + `herdrel-diff` / `herdrel-find-file` (remote `file.read` & `machine.exec`) | P1 (MVP) |
| Disconnect / Core restart / keep recovery | Exponential-backoff reconnect, `missed` resync, `lost`/`restarted` auto-reattach | P1 (MVP) |
| Send text / code snippets / long prompts | `herdrel-send` (P1); `herdrel-send-region` & `herdrel-compose` (P2) | P1 / P2 |
| GPUI chrome, JS Mods, private `herdr-app` document | **Explicit non-goals** (replaced by native Emacs workflows & Elisp hooks) | Non-goal |

---

## P0: Foundation Verification & Core Engine (Completed)

### P0.1 — VT Backend Selection & `AUTOMATIC_INPUT` Separation (Completed)
See [docs/p0.1-vt-evaluation.md](docs/p0.1-vt-evaluation.md).
- **Decision**: Keep `herdrel` 100% pure Emacs Lisp and select **`ghostel` Bridged Terminal API** (`libghostty-vt`) as the sole VT backend; rejected `vterm + hc attach`, direct `vterm-module`, `eat`, and a custom native module.
- **Verified**: Process-free `ghostel-make-terminal`, unibyte split UTF-8 / CJK / TrueColor / alt-screen rendering, call-site `AUTOMATIC_INPUT` (kind 6) vs user `DATA` (kind 0) split on isolated `hc 0.1.23`, and 7×–91× benchmark advantage over `eat`.

### P0.2 — Framed Transport, `jsonrpc-connection` & Independent Events Channel (Completed)
- **Implemented**: [herdrel-transport.el](herdrel-transport.el), [herdrel-rpc.el](herdrel-rpc.el), [herdrel-state.el](herdrel-state.el).
- **Verified**:
  - Unit tests ([test/herdrel-p0-unit-test.el](test/herdrel-p0-unit-test.el)): 1-byte fragmentation, glued plain `hello` → framed switch, `early` frame replay, reentrancy guard, `jsonrpc-connection` subclass (no `jsonrpc-process-connection`, no global advice), `{}` empty object encoding, immediate disconnect failure & timer cleanup, 3-byte split NDJSON event lines, all event types, `missed`, and `herdr.seen` high-water tracking.
  - Isolated Core E2E ([test/herdrel-p0-integration-test.el](test/herdrel-p0-integration-test.el)): live `hc 0.1.23` framed handshake, independent events channel (`created`/`title`/OSC 7501 `status`/`finished`), and `doc.get`/`doc.set` real `conflict` CAS retry.

### P0.3 — Single-Thread Backpressure, Modes & `SIZE_CONTROL` (Completed)
- **Implemented**: [herdrel-vt.el](herdrel-vt.el) (including mode-2048 reply suppression under `size_control: true`).
- **Verified**:
  - Unit & protocol simulation ([test/herdrel-p0-unit-test.el](test/herdrel-p0-unit-test.el), 10/10 passed): unified FIFO queue ordering (`SIZE_CONTROL`/observer `RESIZE` ahead of subsequent `DATA`), chunked budget draining + exact batched `CREDIT`, `AUTOMATIC_INPUT` vs `DATA` split, strict read-only observe mode, single leader-window arbitration, zero-size guard, TTY/GUI `FACTS`, local `default-directory` sync, and full dual-viewer `size_control: true` handoff + `FACTS.size` + mode-2048 suppression + `size_control_lost`.
  - Isolated Core E2E ([test/herdrel-p0-integration-test.el](test/herdrel-p0-integration-test.el)): real `vim` (CJK, alt screen, detach & reattach first-paint recovery, `:q!` exit), real `less -R` (TrueColor `#64b4ff`, CJK paging, `G`, `q`), concurrent active + observer attach, mode-2048 `AUTOMATIC_INPUT` + user `DATA` delivery, and 3 MiB flood backpressure while 5ms timers stay responsive.
- **Remaining external verification**: Live `size_control: true` run once `hc 0.1.24+` ships (via `HERDREL_TEST_HC`), plus manual GUI Emacs visual/IME polish.

---

## P1: Daily-Usable MVP (Completed)

Delivered [herdrel.el](herdrel.el), [herdrel-ui.el](herdrel-ui.el), and [test/herdrel-p1-test.el](test/herdrel-p1-test.el).

- **P1.1 Terminal Lifecycle & Observe Mode**: `herdrel-run` (default `TERM=xterm-256color`), `herdrel-run-template`, `herdrel-attach`, `herdrel-observe`, silent detach on `kill-buffer`, `herdrel-interrupt`, confirmed `herdrel-kill` (noting live sub-agents), `herdrel-rm`, `herdrel-rename`, `herdrel-send`.
- **P1.2 Monitoring, Switching & Cross-Client `seen`/`pinned`**: `herdrel-list` (`tabulated-list-mode` with `└─ ` sub-agent nesting, filters, single-key actions, and `?` `transient` menu), `herdrel-switch` (`herdrel-terminal` `completion-metadata`), `herdrel-next-attention`, `herdrel-next`/`prev`, foreground-visibility `herdr.seen`, `herdr.pinned`, `herdrel-command-map`, and `herdrel-menu`.
- **P1.3 Logical Groups & Persistence**: CAS-managed `herdrel` Core document + `herdrel.group` labels (`herdrel-group-new/rename-command/remove`, `herdrel-set-group`, `herdrel-restore-group`); never writes `herdr-app` or `herdr.space`/`herdr.tab`.
- **P1.4 Remote Machines**: `herdrel-machines` (`tabulated-list-mode` + `?` `transient` menu), `machine.add/connect/rename/rm`, remote terminal launch/attach, parent address normalization.
- **P1.5 Files & Diffs**: Automatic local `default-directory` sync from `foreground.cwd`; `herdrel-diff` via Core `machine.exec` + `diff-mode`; `herdrel-find-file` (local native, remote `file.read`).
- **P1.6 Reconnect & Recovery**: Exponential-backoff auto-reconnect, `missed` resync, `lost`/`restarted` auto-reattach, and `size_control_lost` fallback.

---

## P2: Deep Emacs Ecosystem Integrations (Completed)

Delivered [herdrel-extras.el](herdrel-extras.el) and [test/herdrel-p2-test.el](test/herdrel-p2-test.el), all built on Emacs built-ins (zero added dependencies):

1. **Editor ↔ Agent Collaboration**: `herdrel-send-region` (relative path, line range, Markdown fence) and `herdrel-compose` (`C-c C-c` send, `C-c C-k` cancel, `C-c C-t` retarget).
2. **`project.el` Workflow**: `herdrel-project-run`, `herdrel-project-switch`, `herdrel-project-list` (with symlink-safe path matching).
3. **Native Session Persistence**: `bookmark.el` (`herdrel-bookmark-make-record` / `herdrel-bookmark-jump`) and `desktop.el` (`herdrel-desktop-save-buffer` / `herdrel-desktop-restore-buffer`), compatible with `activities.el` and `burly`.
4. **Global Status & Notifications**: Optional `herdrel-mode-line-mode` (`global-mode-string` clickable counts) and `herdrel-notify-mode` (`notifications.el` for background agents).
5. **Read-Mode Jumps, TRAMP & Uploads**: Read-mode `goto-address-mode` + `herdrel-open-at-point`, optional `herdrel-machine-tramp-alist` for writable remote editing and TRAMP cwd sync, and chunked `terminal.put_begin/chunk/finish/abort` wired into `herdrel-put-file` and `ghostel-send-files-function`.
6. **Optional Evil Adaptation**: Lazy `with-eval-after-load 'evil` bindings preserving `j`/`k`/`?` in list views (`D` kill, `a` new, `gr` refresh, `g?`/`H` menu) and starting `herdrel-compose-mode` in `insert` state.

---

## Repository Layout

- [herdrel-transport.el](herdrel-transport.el) — `hc connect` pipe, framing, routing, `early` buffer
- [herdrel-rpc.el](herdrel-rpc.el) — `jsonrpc-connection` subclass, `hello` handshake & feature-gating
- [herdrel-state.el](herdrel-state.el) — Independent `events.subscribe` NDJSON channel, state store & doc CAS
- [herdrel-vt.el](herdrel-vt.el) — `ghostel` bridged VT buffer, backpressure queue, `SIZE_CONTROL` & `AUTOMATIC_INPUT`
- [herdrel-ui.el](herdrel-ui.el) — `tabulated-list-mode` views, `completion-metadata`, commands & `transient` menus
- [herdrel-extras.el](herdrel-extras.el) — P2 ecosystem integrations & optional Evil support
- [herdrel.el](herdrel.el) — Entry point, session manager, groups, reconnect & domain APIs
- `test/` — ERT unit tests and strictly isolated `HC_SESSION` integration tests
