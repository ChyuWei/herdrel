# herdrel Architecture

Status: P0, P1 (MVP), and P2 (`herdrel-transport`, `herdrel-rpc`, `herdrel-state`, `herdrel-color`, `herdrel-vt`, `herdrel-session`, `herdrel-ui`, `herdrel-extras`, `herdrel`) are implemented and verified with strict byte-compilation, ERT unit tests, dual-viewer `size_control` protocol simulation, and isolated `hc 0.1.23` end-to-end integration tests. Remaining verification items are live `size_control: true` testing against `hc 0.1.24+` and interactive GUI Emacs polish.

## Goals and Dependencies

`herdrel` is a native Emacs frontend for Herdr Core covering the primary terminal and coding-agent workflows of Herdr App while fitting naturally into the Emacs ecosystem.

- **Pure Emacs Lisp & minimal dependencies**: Prefer Emacs built-ins (`buffer`, `window`, `display-buffer`, `tabulated-list-mode`, `completing-read`, `jsonrpc.el`, `transient`, `project.el`, `bookmark.el`, `desktop.el`, `notifications.el`). External dependencies are strictly `hc` (Herdr Core) and a single validated VT backend (`ghostel`).
- **Ecosystem compatibility via standard protocols**: No bundled completion framework, window manager, or Git UI; following Emacs native extension contracts ensures compatibility with Vertico, Marginalia, Orderless, Embark, Evil, Meow, Magit, Activities, and Burly.
- **Clear ownership boundary**: Herdr Core owns PTYs, process lifetimes, raw terminal streams, OSC 7501 status, and remote machines. Emacs owns display, input, window layout, and editing workflows.

## Object Model and Display Boundaries

| Herdr Concept | Emacs Object / Mechanism |
| --- | --- |
| Desktop App window | Frame (supports GUI, TTY, and daemon multi-client frames) |
| Logical group | Metadata stored in the `herdrel` Core document and `herdrel.group` label; no `tab-bar` dependency — layout stays under native Emacs windows and user workflows |
| Pane | Window |
| Terminal view | Buffer hosting one VT instance attached to one Core terminal |
| Agent / shell | Program running inside a Core terminal |

Boundary rules:

- **Decoupled lifecycles**: Emacs has no standalone pane object — a window is a viewport and a buffer holds content. Deleting a window hides the view; killing a buffer silently detaches (`CLOSE`); terminating a Core program requires an explicit kill command; exiting Emacs keeps Core programs alive. The shared `hc connect` pipe process uses `:noquery t` so detaching or exiting never triggers process-kill confirmation prompts.
- **Delegated window placement**: All terminal buffers, list views, diffs, and file previews open through `display-buffer` / `pop-to-buffer` with stable major modes and configurable buffer names, honoring `display-buffer-alist` and never hijacking user layout tools (`winner-mode`, `tab-bar`, `activities`, frames, etc.).
- **Single buffer in multiple windows**: A terminal buffer can be displayed in multiple windows simultaneously, sharing one VT state, while at most one **leader window** owns outbound resize requests to prevent multi-window resize ping-pong.

## Module Layering and Communication Architecture

```text
herdrel           (top-level umbrella entry point requiring session, ui, and extras)
herdrel-extras    (compose, send-region, project.el, bookmark/desktop, mode-line, put_*, Evil)
herdrel-ui        (tabulated-list, completing-read metadata, transient menus, diff/file views)
herdrel-session   (session singleton, auto-reconnect, recovery, groups, herdr.seen/pinned, RPC APIs)
      ↕
herdrel-vt        (1 terminal = 1 ghostel-bridged buffer; FIFO backpressure queue, sizing, input modes, TRAMP mapping)
herdrel-color     (pure WCAG 2.1 contrast enforcement & color conversion helpers)
herdrel-state     (in-memory source of truth: events channel NDJSON parser, seq/missed, doc CAS)
      ↕
herdrel-rpc       (custom `jsonrpc-connection` subclass for channel 0 requests/responses & `hello`)
      ↕
herdrel-transport (single `hc connect` pipe, plain→framed switch, 9B framing, routing & `early` buffer)
      ↕
hc connect (stdin/stdout binary pipe) ↔ Herdr Core → PTY → Agent / shell
```

### Transport and Binary Framing

- A single long-lived `hc connect` process is spawned via `make-process` (`:connection-type 'pipe`, `:coding 'binary`, `:noquery t`), multiplexing all RPC calls, event streams, and terminal attach channels.
- The connection starts in **plain mode** (newline-delimited JSON-RPC), sends `hello {"framed": true}`, and switches synchronously to **framed mode** upon receiving the `hello` reply — handling glued packets where the `hello` line and initial binary frames arrive in the same chunk, as well as arbitrary 1-byte splits.
- Frame wire format: `[channel u32 LE][kind u8][len u32 LE][payload]` (max payload 16 MiB):
  - `0 DATA`: channel 0 carries one JSON-RPC message; other channels carry raw stream bytes
  - `1 CREDIT`: u32 LE bytes consumed by the receiver
  - `2 CLOSE`: channel termination (from Core, JSON reason payload)
  - `3 RESIZE`: u16 LE cols + u16 LE rows (viewer → Core, or legacy Core → observer)
  - `4 FOCUS`: viewer → Core (`1` gained focus, `0` lost focus)
  - `5 FACTS`: viewer → Core, JSON display facts (`fg`, `bg`, `cursor`, `cell`, optional preferred `size`)
  - `6 AUTOMATIC_INPUT`: viewer → Core, terminal-generated query replies (not human input)
  - `7 SIZE_CONTROL`: Core → viewer, u16 LE cols + u16 LE rows + u8 flags (bit 0 = this viewer leads)
- Only JSON messages are UTF-8 decoded; terminal output remains raw unibyte bytes all the way into the VT backend.

### `jsonrpc.el` Integration and Channel Isolation

- Emacs built-in `jsonrpc.el` separates the `jsonrpc-connection` base class from `Content-Length` framing (`jsonrpc-process-connection`). `herdrel-rpc-connection` subclasses `jsonrpc-connection` directly (zero global advice), implementing `jsonrpc-connection-send`, `jsonrpc-running-p`, and `jsonrpc-shutdown`, and feeding decoded channel-0 messages to `jsonrpc-connection-receive`.
- Three `jsonrpc.el` details handled explicitly:
  1. **`early` frame buffering**: Because `jsonrpc-connection-receive` dispatches asynchronously via 0-second timers (avoiding reentrancy and synchronous `throw` inside process filters), frames on a newly opened non-zero channel can arrive before the `terminal.attach` / `events.subscribe` callback registers its handler. `herdrel-transport` buffers unclaimed frames per channel and replays them in exact arrival order upon registration.
  2. **Disconnect cleanup**: The base `jsonrpc-connection` class does not fail pending requests on disconnect; `herdrel-rpc` cancels all continuation and deferred-action timers and invokes pending error handlers immediately when the transport drops.
  3. **JSON serialization**: Emacs `json-serialize` encodes `nil` as `null` rather than `{}`; empty RPC parameter objects use empty hash tables (`herdrel-rpc-empty-object`), and boolean false uses `:json-false`.

### Independent Event Stream (`events.subscribe`)

- In framed mode, `events.subscribe` returns an initial snapshot (`seq`, `terminals`) and a dedicated **non-zero channel**. Notifications (`event`, `heartbeat`, `missed`) do not arrive on channel 0.
- `DATA` frames on this channel carry `\n`-delimited NDJSON whose frame boundaries may split lines anywhere, and the subscriber must return `CREDIT`.
- `herdrel-state` owns this channel directly with an incremental unibyte line buffer, UTF-8 decoding per complete line, `seq` deduplication, `missed` snapshot resync, document change hooks, and batched `CREDIT` returns.

### Flow Control, Ordered Size Control, and Automatic Replies

- **Single-thread backpressure**: Core grants 256 KiB initial credit per stream and sends a fresh repaint if a viewer falls more than 4 MiB behind. To avoid freezing single-threaded Emacs under heavy output, `herdrel-vt` never feeds entire floods synchronously inside the process filter. Every attach channel uses a unified FIFO receive queue drained in bounded slices (`herdrel-vt-chunk-budget`, default 32 KiB) via 0-second yield timers, returning batched `CREDIT` strictly after VT consumption.
- **Ordered size control (`SIZE_CONTROL`)**: Negotiated via both `hello.features` and the `terminal.attach` reply (`size_control: true`).
  - `SIZE_CONTROL` (kind 7) and observer `RESIZE` (kind 3) frames share the same FIFO queue as `DATA` so grid changes always apply at their exact stream position before subsequent bytes.
  - Passive joins (`resumed: true`) and read-only observers never steal size ownership; non-leading viewers report preferred dimensions via `FACTS.size` instead of `RESIZE`, and `leads=false` never triggers reciprocal `RESIZE` frames.
  - Zero/invalid dimensions and non-alt-screen minibuffer row shrinks are filtered out; outbound resizes are debounced (`herdrel-vt-resize-debounce`).
  - On `size_control_lost`, the buffer reattaches to negotiate fallback. On paths without `size_control`, observers negotiate `resize_notifications: true` and refuse silent fallback to a sizing viewer.
- **Per-frame `FACTS`**: Collected dynamically from the leader window's frame faces and font metrics (omitting pixel `cell` on TTY frames) and refreshed on `enable-theme-functions` and leader-frame changes.
- **Source-level `AUTOMATIC_INPUT` separation**: Used only when both `hello.features` and `terminal.attach` confirm `automatic_input: true` (otherwise falls back to `DATA`). Terminal-generated replies are separated strictly at their call site (dynamic `ghostel-pty-out-function` binding around `ghostel-write-output`) rather than guessing byte contents. Locally generated DEC mode 2048 size reports are suppressed when `size_control` is active.
- **Reconnect and recovery**: Unexpected disconnects trigger exponential-backoff reconnection (`hello` → `events.subscribe` → refetch `herdrel` document and machines → passive `:resumed t` reattach of open buffers). `lost`, `restarted`, `finished`, `removed`, and `missed` are handled explicitly without mistaking disconnects for process exits.

## VT Backend Decision

See [docs/p0.1-vt-evaluation.md](docs/p0.1-vt-evaluation.md) for the full comparison, benchmarks, and isolated Core verification data.

- **Selected backend**: **`ghostel` Bridged Terminal API** (backed by `libghostty-vt`), keeping `herdrel` 100% pure Emacs Lisp with a single minimal backend and no multi-backend abstraction.
- **Key reasons**: Zero local OS subprocesses (`ghostel-make-terminal`), direct unibyte byte feeding (`ghostel-write-output`), exact call-site `AUTOMATIC_INPUT` separation (`ghostel-pty-out-function`), clean external sizing hooks (`ghostel-resize-function` + `ghostel-set-size`), `ghostel-send-files-function` upload hook, engine parity with Herdr App (`libghostty-vt`), and 7×–91× higher throughput than pure-Elisp `eat`.
- **Rejected alternatives**: `vterm` running `hc attach` (breaks single connection, flow control, sizing, and `AUTOMATIC_INPUT`), direct `vterm-module` integration (no public bridged API, missing modern protocols, build friction), pure-Elisp `eat` (60×–90× slower on bulk/CJK streams, invisible-space wide-char buffer pollution, no raw split-UTF-8 feeding, missing Kitty keyboard / mode 2048), and a custom native module inside `herdrel` (breaks pure-Elisp repository scope).

## Native Workflows and Emacs Ecosystem Integration

- **Commands & keymaps**: All commands use the `herdrel-` prefix; options use `defcustom`; `herdrel-command-map` is composable and never bound globally by default; built-in `transient` menus (`?` / `herdrel-menu`) provide interactive discoverability.
- **Rich completion metadata**: `herdrel-switch` registers completion category `herdrel-terminal` with `group-function` and `affixation-function`, integrating natively with `fido`/`icomplete`, Vertico, Marginalia, Orderless, and Embark.
- **`default-directory` synchronization**: Local terminal buffers track `foreground.cwd` (falling back to initial `cwd`) so `find-file`, `project.el`, `vc`, `grep`, `dired`, and Magit follow the agent's current directory. Remote terminals sync `default-directory` only when explicitly mapped in `herdrel-machine-tramp-alist`.
- **Foreground visibility**: Driven by `after-focus-change-function`, `frame-focus-state`, and `window-buffer-change-functions`, unifying Core `FOCUS` frames and `herdr.seen` updates.
- **Editor ↔ Agent & session workflows**: `herdrel-send-region`, dedicated `herdrel-compose` buffer, `project.el` commands, `bookmark.el` / `desktop.el` persistence, optional `herdrel-mode-line-mode` and `herdrel-notify-mode`, read-mode `goto-address-mode` + `herdrel-open-at-point`, `terminal.put_*` uploads, and lazy `with-eval-after-load 'evil` support.

## State Ownership and Remote Files

- **Status source**: Strictly Core's OSC 7501 `status` and `turn`; never inferred from terminal text.
- **Document & label isolation**:
  - Logical groups live in the `herdrel` Core document (CAS updates with `conflict` retry) and `herdrel.*` labels. Local Emacs window layouts, focus, and reading positions are never persisted in Core documents.
  - Herdr App's private `herdr-app` document and `herdr.space` / `herdr.tab` labels are never modified.
  - Shared cross-client label conventions:
    - `herdr.seen=<turn>`: missing is not `0`; newly created terminals initialize `herdr.seen=0`; written at most once per turn while visibly displayed in a focused frame; mark-unread writes `turn - 1`.
    - `herdr.pinned=1`: non-empty means pinned; empty string (`herdr.pinned=`) unpins.
- **Remote files & diffs**: Read-only file inspection and diffs use Core `file.read` and `machine.exec` (opening built-in `diff-mode`) without assuming SSH/TRAMP equivalence. Full writable remote editing is opt-in via `herdrel-machine-tramp-alist`.

## Verification Status

All automated integration tests run against an isolated `HC_SESSION` with temporary XDG directories under `/tmp` and never touch the user's real Core session.

| Priority | Area | Status | Evidence |
| --- | --- | --- | --- |
| P0 | VT backend & `AUTOMATIC_INPUT` split | Verified | [docs/p0.1-vt-evaluation.md](docs/p0.1-vt-evaluation.md), [test/herdrel-p0-unit-test.el](test/herdrel-p0-unit-test.el), [test/herdrel-p0-integration-test.el](test/herdrel-p0-integration-test.el) |
| P0 | First paint, `vim`, `less -R`, CJK, TrueColor, reattach | Verified (headless); GUI polish pending | [test/herdrel-p0-integration-test.el](test/herdrel-p0-integration-test.el) |
| P0 | `jsonrpc-connection` subclass & channel 0 isolation | Verified | [test/herdrel-p0-unit-test.el](test/herdrel-p0-unit-test.el), [test/herdrel-p0-integration-test.el](test/herdrel-p0-integration-test.el) |
| P0 | Framing, `events.subscribe` NDJSON channel & `early` buffer | Verified | [test/herdrel-p0-unit-test.el](test/herdrel-p0-unit-test.el), [test/herdrel-p0-integration-test.el](test/herdrel-p0-integration-test.el) |
| P0 | Single-thread backpressure & batched `CREDIT` | Verified (3 MiB flood) | [test/herdrel-p0-unit-test.el](test/herdrel-p0-unit-test.el), [test/herdrel-p0-integration-test.el](test/herdrel-p0-integration-test.el) |
| P0 | Multi-window leader arbitration & `SIZE_CONTROL` | Verified in protocol simulation; live `hc 0.1.24+` test pending | [test/herdrel-p0-unit-test.el](test/herdrel-p0-unit-test.el), [test/herdrel-p0-integration-test.el](test/herdrel-p0-integration-test.el) |
| P1 | Lifecycle, reconnect, observe mode, groups CAS, `seen`/`pinned`, diff/file | Verified | [test/herdrel-p1-test.el](test/herdrel-p1-test.el) |
| P2 | Compose, `send-region`, `project.el`, `bookmark`/`desktop`, mode-line, TRAMP, `put_*`, Evil | Verified | [test/herdrel-p2-test.el](test/herdrel-p2-test.el) |

## References

- [PLAN.md](PLAN.md) — Phased implementation plan (P0 / P1 MVP / P2).
- [docs/p0.1-vt-evaluation.md](docs/p0.1-vt-evaluation.md) — VT backend evaluation, benchmarks, and isolated Core verification.
- Herdr Core protocol & OpenRPC specification (`hc schema` / `rpc.discover`).
- GNU Emacs built-in `jsonrpc.el` (`jsonrpc-connection` extension API).
- `ghostel` Bridged Terminal API (`ghostel-make-terminal`, `ghostel-write-output`, `ghostel-set-size`).
