# Rexel native WebSocket transport

Rexel uses Ghostel's Zig WebSocket codec and terminal worker instead of `websocket.el` or a second Lisp implementation. Local terminal streaming can stay off the Emacs thread, while existing TCP, TLS, Unix-socket, and SSH-forwarded connections keep their socket setup.

## Architecture

The transport selects where bytes come from, not how they are decoded. Windows ConPTY does not use WebSocket; its `NativeProcess` reader feeds the same libghostty VT parser and Ghostel renderer used by Rexel terminals.

### Before: Lisp WebSocket

This is the Rexel Elisp path used as the benchmark baseline. Every Rex connection used an Emacs network process and `websocket.el`. Rexel split VT bytes from embedded controls in `rexel--on-live-bytes`, then called `ghostel-write-output` to parse the VT bytes on the Emacs thread.

```mermaid
flowchart TD
    Rex["Rex server"] --> Socket["Emacs network process<br/>TCP, TLS, Unix, SSH"]
    Socket --> WS["websocket.el"]
    WS -->|terminal| Live["rexel--on-live-bytes"]
    WS -->|control, files, forwarding| Rexel["Rexel handlers"]
    Live -->|VT bytes| Ghostel["Ghostel"]
    Ghostel -->|ghostel-write-output| VT["libghostty VT parser"]
    Local["Local program"] --> PTY["Windows ConPTY"]
    PTY --> NP["NativeProcess"]
    NP --> VT
    NP -->|UI events and PTY exit| Ghostel
    VT --> Renderer["Ghostel Renderer"]
    Renderer --> Buffer["Emacs terminal buffer"]
```

### After: Zig WebSocket

Ghostel decodes WebSocket messages in Zig and feeds live VT to libghostty without routing it through Lisp. `TerminalStream` and `NativeProcess` produce events for the same `NativeEvents` queue implementation; only their byte sources and final status differ.

```mermaid
flowchart TD
    Rex["Rex server"] --> Direct["LoopbackWebSocket"]
    Rex --> Socket["Emacs network process<br/>TCP, TLS, Unix, SSH"]
    Direct --> Codec["WebSocket.Client"]
    Socket --> Codec
    Codec -->|terminal| Stream["TerminalStream"]
    Codec -->|control, files, forwarding| Rexel["Rexel"]
    Stream -->|events and offset| Queue["NativeEvents"]
    Stream -->|VT bytes| VT["libghostty VT parser"]
    Rexel -->|restore and resize| Ghostel
    Local["Local program"] --> PTY["Windows ConPTY"]
    PTY --> NP["NativeProcess"]
    NP --> VT
    NP -->|events and exit status| Queue
    Queue -->|wake pipe| Events["ghostel--events-filter"]
    Events -->|UI events and PTY exit| Ghostel["Ghostel"]
    Events -->|Rex callbacks| Rexel
    Ghostel -->|native terminal API| VT
    VT --> Renderer["Ghostel Renderer"]
    Renderer --> Buffer["Emacs terminal buffer"]
```

`LoopbackWebSocket` owns direct TCP reads and writes for explicit plain `127.0.0.1` endpoints. For other endpoints, Rexel opens the process with `open-network-stream` or `make-network-process`; `ghostel-open-terminal-stream-over` passes its raw bytes to `TerminalStream`. Both feed the same WebSocket codec and VT parser. Lisp relays wire bytes for Emacs-owned sockets and runs callbacks for snapshots, display events, and resize; it does not decode WebSocket frames or split terminal controls. For control, transfers, and forwarding, `ghostel-websocket-start`, `ghostel-websocket-feed`, and `ghostel-websocket-encode` provide Zig framing without a terminal worker. Zig decodes peer close statuses and builds the Pong and Close replies; Rexel writes those bytes and dispatches callbacks in order.

`NativeEvents` retains pending batches and completion in Zig. The pipe carries only a wake-up and retains its own queue handle; `ghostel--events-filter` calls `ghostel--drain-native-events` on the Emacs thread, then dispatches complete events. Ghostel Lisp handles display events and PTY exit; Rexel handles snapshots, resize controls, and reconnects. Nested wake-ups cannot interrupt a drain, and either producer's completion follows its last batch. The handle belongs to the producing module generation, so a renderer reload or PTY detach does not prevent the original queue from delivering child exit status.

## Ordering and reconnect

The split preserves the order of the Rex stream and makes the reconnect offset reflect what Ghostel actually applied.

| Stream phase | Contract |
|---|---|
| WELCOME and snapshot | Rexel validates WELCOME and restores the snapshot. If the snapshot ends mid-message, Rexel returns the exact live suffix to `TerminalStream` without counting it twice. |
| Live terminal output | The worker sends ordinary VT bytes directly to libghostty. It pauses at an embedded control until Rexel applies it; a resize therefore takes effect before subsequent output is parsed. |
| Renderer reload | Ghostel pauses the reader at a safe VT boundary, restores the renderer in the new module, and changes its parser target through the dyn-loader native trampoline. The same worker keeps the connection, codec, pending bytes, event queue, and offset. A cancelled handoff resumes the old parser. |
| Socket closure | The worker drains accepted complete input and reports its committed offset. An incomplete frame or control does not advance that offset. |
| Reconnect | Rexel requests RESUME at the known offset or a fresh snapshot if the offset is unknown or rejected. Both use native framing and parsing. |

Emacs-originated reads enqueue raw wire bytes without waiting for the worker. If the queue fills, the connection closes and recovery starts from the last committed offset rather than silently dropping bytes or blocking the thread that must acknowledge controls. Closure is reported after queued events, so the final committed offset or WebSocket close status reaches Rexel before its close callback.

## Alternatives

The choice was between keeping a second parser, removing connection types, or sharing Zig framing over the existing sockets.

| Approach | Trade-off |
|---|---|
| Keep `websocket.el` or `ghostel-websocket.el` | Preserves socket coverage but keeps a second framing implementation or a dependency. |
| Require direct native loopback for all terminal sessions | Smallest transport change, but drops SSH, TLS, Unix sockets, and remote TCP. |
| Use one Zig codec over both byte sources | Preserves existing routes and removes the Lisp fallback. Secure and forwarded connections retain their existing Emacs socket setup. |

The shared codec keeps Rexel responsible for connections, sessions, and reconnect policy, and Ghostel responsible for framing and terminal parsing. Rexel requires the matching Ghostel Lisp and native module; upgrade Ghostel first.

## Benchmark

Windows ingest benchmark: medians of five warm runs, matched approximately 4 MiB bursts, redraw excluded. All runs delivered every expected line. The WebSocket paths use a disposable loopback peer, not a full Rex server. Each comparison uses the same Ghostel build for all three paths.

| Build | Workload | Producer bytes | Expected lines | Rexel Elisp wall (ms) | Zig WebSocket wall (ms) | ConPTY wall (ms) | Rexel Elisp filter (ms) | Zig WebSocket filter (ms) | ConPTY filter (ms) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Before shared event queue | Plain text | 4,201,470 | 60,021 | 445.5 | 48.5 | 93.5 | 312.0 | 15.3 | 0.6 |
| Before shared event queue | Styled UTF-8 | 4,195,268 | 54,484 | 390.8 | 117.9 | 156.3 | 313.0 | 37.6 | 0.7 |
| Shared event queue | Plain text | 4,201,470 | 60,021 | 260.6 | 71.2 | 197.7 | 189.4 | 28.2 | 0.7 |
| Shared event queue | Styled UTF-8 | 4,195,268 | 54,484 | 453.8 | 190.7 | 305.1 | 360.9 | 52.1 | 0.6 |
| Shared event queue + compact codec | Plain text | 4,201,470 | 60,021 | 502.8 | 52.4 | 143.8 | 410.7 | 26.8 | 0.7 |
| Shared event queue + compact codec | Styled UTF-8 | 4,195,268 | 54,484 | 459.6 | 129.0 | 157.0 | 362.1 | 55.5 | 0.6 |
