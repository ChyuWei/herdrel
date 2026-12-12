# herdrel Development Guidelines

## Project Overview

`herdrel` is a native Emacs frontend for Herdr Core. See [ARCHITECTURE.md](ARCHITECTURE.md) for the design and verification status, and [Implementation history](docs/implementation-history.md) for phased milestones.

Never present unverified designs or untested behavior as implemented or verified. Clearly distinguish source verification, design inference, live runtime verification, and open items.

## Architecture Boundaries

- Herdr Core manages PTYs, process lifetimes, terminal output streams, OSC 7501 status, and remote machines; Emacs manages display, input, layout, and editing workflows.
- Frames map to system windows; windows map to panes; each terminal buffer hosts one VT instance attached to one Core terminal. Do not depend on `tab-bar` — leave layout to native Emacs windows and user workflows, keeping groups strictly as logical metadata.
- All views must open through `display-buffer` / `pop-to-buffer`, respecting the user's `display-buffer-alist`.
- Emacs has no standalone pane object. Windows are viewports and buffers hold content; do not couple either to process lifetime.
- Deleting a window only hides the view; killing a buffer silently detaches (`CLOSE`); terminating a Core program requires an explicit kill command; quitting Emacs leaves Core programs running.
- A single buffer may be shown in multiple windows; terminal size ownership rules must be explicit so multiple windows never fight over dimensions.

## Native Capabilities and Dependencies

- Prefer Emacs built-ins (`buffer`, `window`, `display-buffer`, `tabulated-list-mode`, `completing-read`, `jsonrpc.el`, `transient`, `project.el`, `bookmark.el`, `desktop.el`, `notifications.el`). Support third-party ecosystems via standard Emacs extension protocols without adding external completion frameworks, window managers, or Git frontends.
- Keep `herdrel` 100% pure Emacs Lisp; external runtime dependencies are limited to `hc` and a single validated VT backend (`ghostel`).
- Never bind global keys by default. Prefix commands with `herdrel-`, expose options with `defcustom`, and provide extensibility via ordinary Elisp functions and hooks.
- Maintain clear boundaries between input mode and read-only mode; preserve Emacs command, window, and help entry points, and provide explicit single-key forwarding for conflicting keys.
- Align with Herdr App's core user workflows without mechanically cloning GPUI chrome or JS Mods.

## Communication and VT

- Use a single long-lived asynchronous `hc connect` stdin/stdout binary pipe for all terminals and events; never spawn `hc` per user action.
- Subclass Emacs's built-in `jsonrpc-connection` directly for channel-0 JSON-RPC requests and responses (never use the `Content-Length` subclass `jsonrpc-process-connection`, and never use global advice). In framed mode, `events.subscribe` uses its own independent non-zero channel (cross-frame NDJSON + `CREDIT`) and is not forced into channel 0.
- The framing layer handles incremental decoding, channel routing, and `early` frame buffering; only JSON payloads are decoded to UTF-8 text, while terminal output stays raw unibyte bytes into the VT.
- Handle plain-to-framed `hello` transitions, arbitrary chunking/coalescing, `CREDIT`, `RESIZE`, `FOCUS`, `FACTS`, `SIZE_CONTROL`, and reconnection cleanly.
- Separate terminal-generated automatic replies from human input at their call site and send `AUTOMATIC_INPUT` (kind 6) when negotiated; never guess by inspecting bytes.
- Do not implement a custom VT emulator. Use the validated `ghostel` Bridged Terminal API (see [docs/p0.1-vt-evaluation.md](docs/p0.1-vt-evaluation.md)).
- Never infer agent status from screen text; use only Core's OSC 7501 status reports.

## Data Ownership and Protocol Source of Truth

- Use the dedicated Core document `herdrel` and `herdrel.*` labels; never modify Herdr App's private `herdr-app` document or `herdr.space` / `herdr.tab` labels.
- Follow the shared cross-client conventions for `herdr.seen` and `herdr.pinned`. Keep shared logical group metadata separate from local Emacs window layout, focus, and reading state.
- Treat the Herdr Core protocol specification and OpenRPC schema (`hc schema` / `rpc.discover`) as the protocol source of truth.

## Verification and Reporting

- Run all integration experiments and automated tests against an isolated `HC_SESSION` with temporary XDG directories under `/tmp`; never touch the user's real Core session or running terminals.
- Never treat a dropped connection as process exit; verify `missed`, `lost`, `restarted`, reconnection resubscription, and reattach recovery.
- Clearly distinguish source verification, design inference, runtime verification, and remaining limitations when reporting results.
- Keep the implementation minimal; avoid premature multi-backend abstractions, over-engineered configuration layers, or unnecessary dependencies.
