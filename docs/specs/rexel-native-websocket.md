# Rexel native WebSocket transport

Rexel uses Ghostel's Zig WebSocket codec and terminal worker instead of `websocket.el` or a second Lisp implementation. Ghostel owns transport, WebSocket framing, and terminal parsing; Elisp provides Rex policy through callbacks and receives lifecycle events.

## Architecture

The transport selects where bytes come from, not how Rex messages are decoded. Windows ConPTY does not use WebSocket; its `NativeProcess` reader feeds the same libghostty VT parser and Ghostel renderer used by Rexel terminals.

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

### After: generic Zig transport

Ghostel exposes one endpoint-generic connection API. A transport adapter provides bytes; the shared WebSocket client parses frames; a profile handles either raw Rex messages or Rex terminal output.

```mermaid
flowchart TD
    Rex["Rex server"] --> TCP["TCP / named pipe"]
    Rex --> EmacsSock["Emacs-owned stream<br/>TLS or SSH fallback"]
    TCP --> Transport["Zig transport adapter"]
    EmacsSock --> Transport
    Transport --> Codec["WebSocket.Client"]
    Codec -->|terminal profile| Stream["TerminalStream"]
    Codec -->|message profile| Conn["MessageConnection"]
    Stream -->|events and offset| Queue["NativeEvents"]
    Conn -->|message/close events| Queue
    Stream -->|VT bytes| VT["libghostty VT parser"]
    Local["Local program"] --> PTY["Windows ConPTY"]
    PTY --> NP["NativeProcess"]
    NP --> VT
    NP -->|UI events and PTY exit| Queue
    Rexel["Rexel handlers"] -->|restore and resize| Ghostel
    Queue -->|wake pipe| Events["ghostel--events-filter"]
    Events -->|Rex callbacks| Rexel
    Events -->|UI events and PTY exit| Ghostel["Ghostel"]
    Ghostel -->|native terminal API| VT
    VT --> Renderer["Ghostel Renderer"]
    Renderer --> Buffer["Emacs terminal buffer"]
```

Endpoints describe transport only:

| Endpoint | Owner | Use |
|---|---|---|
| `(:tcp HOST PORT)` | Zig | Direct plain TCP/WebSocket endpoints, including loopback |
| `(:named-pipe NAME)` | Zig | Windows Rex named pipes |
| `(:emacs-stream PROCESS)` | Emacs | Compatibility for TLS/SSH or other pre-connected Elisp streams |
| `(:unix PATH)` | Future | Native Unix socket transport when available; currently use `:emacs-stream` |

The public Elisp surface is connection-oriented, not websocket-codec-oriented:

```elisp
(ghostel-open-connection
 :endpoint ENDPOINT :path PATH :protocol PROTOCOL :host HOST
 :on-open ... :on-message ... :on-close ...)

(ghostel-open-terminal
 :endpoint ENDPOINT :path PATH :protocol PROTOCOL :hello HELLO :host HOST
 :on-message ... :on-control ... :on-close ...)
```

`ghostel-connection-send/close` and `ghostel-terminal-ack/close` operate on opaque tokens. `ghostel-websocket-start/feed/encode`, `ghostel-open-terminal-stream`, and `ghostel-open-terminal-stream-over` are removed; direct and Emacs-fed terminals both use `ghostel-open-terminal` with an endpoint.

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

## Generic API

Elisp passes an endpoint descriptor; Ghostel owns transport, WebSocket framing, and profile-specific parsing. The public API has no websocket codec/feed helpers and no separate "over" terminal opener.

```elisp
;; Raw message channel (control, transfer, port-forward, etc.).
(ghostel-open-connection
 :endpoint '(:named-pipe "\\\\.\\pipe\\rex")
 :path "/api/control"
 :protocol "rex.control.v1"
 :on-open    (lambda (conn) ...)
 :on-message (lambda (conn opcode payload) ...)
 :on-close   (lambda (conn status reason) ...))
;; => connection token
(ghostel-connection-send CONN OPCODE PAYLOAD)
(ghostel-connection-close CONN &optional STATUS REASON)

;; Terminal channel (Rex data stream + VT + control markers).
(ghostel-open-terminal
 :endpoint '(:tcp "127.0.0.1" 7297)
 :path "/api/data"
 :protocol "rex.data.terminal.v1"
 :hello HELLO
 :on-message (lambda (term payload) ...) ; bootstrap bytes
 :on-control (lambda (term body) ...)
 :on-close   (lambda (term offset reason) ...))
;; => terminal token
(ghostel-terminal-ack TERM MODE &optional TAIL)
(ghostel-terminal-close TERM)
```

`PATH`, `PROTOCOL`, and `HELLO` remain WebSocket/Rex inputs; the transport only carries bytes. Named pipes use the same WebSocket protocol as TCP endpoints. Optional `:host HOST` supplies the HTTP `Host` header when it cannot be inferred from an Emacs stream; the default is `HOST:PORT` for TCP (bracketed IPv6), `rex` for a pipe/local stream, and the process host for a network stream when available. `(:emacs-stream PROCESS)` is the compatibility endpoint for pre-connected TLS/SSH/Unix streams; its fed-byte path is internal to that endpoint kind, not a public Elisp codec protocol. Future native endpoints, such as `(:tls HOST PORT ...)` or `(:unix PATH)`, can be added without changing the WebSocket or profile API.

Tokens are opaque integers. Internally, Lisp maps each token to a native user pointer registered with dyn-loader; calls pass that pointer as a top-level argument so they route to its owning generation across module reloads. Elisp never holds a raw WebSocket client. The terminal token identifies the original worker, not the buffer's replaceable `ghostel--term`.

Implementation shape:

```text
Transport (tcp | named_pipe | emacs_stream)
  -> WebSocket.Client over Transport
     -> MessageConnection profile: frames, send, close callbacks
     -> TerminalStream profile: VT/control/offset logic, bootstrap/ack/close
```

`TerminalStream` keeps VT parsing, Rex control markers, and committed-offset accounting. `MessageConnection` surfaces only WebSocket message/open/close events and send/close operations.

Raw-message `:on-close` reports integer WebSocket status (empty peer close is `1005`), integer HTTP status for upgrade rejection (for example `403`), or `nil` plus a reason string for transport EOF, timeout, or failure. An explicit `ghostel-connection-close` suppresses the callback; non-nil `STATUS` queues Close after preceding sends and flushes with a bounded deadline, while no `STATUS` aborts immediately. Terminal `:on-close` receives committed offset and reason; an explicit `ghostel-terminal-close` suppresses the callback.

The terminal profile requires its caller to acknowledge `:on-message` and `:on-control` synchronously with `ghostel-terminal-ack`; Ghostel auto-acknowledges only its own redraw events. The control callback runs with the resize buffer bound so a resize takes effect before the worker resumes. The callback receives the terminal token as its first argument; `MODE` is a marker string when one is available and `nil` to continue without a marker, while `t` is reserved for Ghostel's redraw acknowledgement. `TAIL` is the uncommitted snapshot suffix if present.

Rexel selects an endpoint and passes it to the profile-specific opener:

```elisp
(defun rexel--ghostel-endpoint (endpoint)
  (cond ((rexel--named-pipe-endpoint-p endpoint)
         (list :named-pipe (rexel--named-pipe-name endpoint)))
        ((rexel--plain-network-endpoint-p endpoint)
         (list :tcp (rexel--host endpoint) (rexel--port endpoint)))
        (t
         (list :emacs-stream (rexel--open-socket endpoint)))))

(ghostel-open-connection
 :endpoint (rexel--ghostel-endpoint endpoint)
 :path "/api/control" :protocol "rex.control.v1" ...)

(ghostel-open-terminal
 :endpoint (rexel--ghostel-endpoint endpoint)
 :path "/api/data" :protocol "rex.data.terminal.v1" :hello HELLO ...)
```

## Alternatives

The choice was between keeping a second parser, removing connection types, or sharing Zig framing over the existing sockets.

| Approach | Trade-off |
|---|---|
| Keep `websocket.el` or `ghostel-websocket.el` | Preserves socket coverage but keeps a second framing implementation or a dependency. |
| Require direct native loopback for all terminal sessions | Smallest transport change, but drops SSH, TLS, Unix sockets, and remote TCP. |
| Public Elisp WS codec (`start/feed/encode`) | Reusable, but leaks framing to Elisp and cannot own native named-pipe/TCP reads. |
| Generic endpoint + Zig WS/profile layer | One framing path, native named pipes/TCP, and a small Elisp adapter for pre-connected streams. |

The generic endpoint keeps Rexel responsible for connections, sessions, and reconnect policy, and Ghostel responsible for transport I/O, WebSocket framing, and terminal parsing. Rexel requires the matching Ghostel Lisp and native module; upgrade Ghostel first.

## Benchmark

Windows ingest benchmark: medians of five warm runs, matched approximately 4 MiB bursts, redraw excluded. All runs delivered every expected line. The WebSocket paths use disposable TCP loopback and Windows named-pipe peers, not a full Rex server. Each comparison uses the same Ghostel build for all measured paths.

| Build | Workload | Producer bytes | Expected lines | Rexel Elisp wall (ms) | Zig TCP wall (ms) | Zig named-pipe wall (ms) | ConPTY wall (ms) | Rexel Elisp filter (ms) | Zig TCP filter (ms) | Zig named-pipe filter (ms) | ConPTY filter (ms) |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Before shared event queue | Plain text | 4,201,470 | 60,021 | 445.5 | 48.5 | n/a | 93.5 | 312.0 | 15.3 | n/a | 0.6 |
| Before shared event queue | Styled UTF-8 | 4,195,268 | 54,484 | 390.8 | 117.9 | n/a | 156.3 | 313.0 | 37.6 | n/a | 0.7 |
| Shared event queue | Plain text | 4,201,470 | 60,021 | 260.6 | 71.2 | n/a | 197.7 | 189.4 | 28.2 | n/a | 0.7 |
| Shared event queue | Styled UTF-8 | 4,195,268 | 54,484 | 453.8 | 190.7 | n/a | 305.1 | 360.9 | 52.1 | n/a | 0.6 |
| Shared event queue + compact codec | Plain text | 4,201,470 | 60,021 | 502.8 | 52.4 | n/a | 143.8 | 410.7 | 26.8 | n/a | 0.7 |
| Shared event queue + compact codec | Styled UTF-8 | 4,195,268 | 54,484 | 459.6 | 129.0 | n/a | 157.0 | 362.1 | 55.5 | n/a | 0.6 |
| Generic endpoint + named pipe | Plain text | 4,201,470 | 60,021 | 506.9 | 91.9 | 65.1 | 225.7 | 363.7 | 26.2 | 54.0 | 0.7 |
| Generic endpoint + named pipe | Styled UTF-8 | 4,195,268 | 54,484 | 550.7 | 183.0 | 76.6 | 420.6 | 472.3 | 61.9 | 58.5 | 0.7 |
