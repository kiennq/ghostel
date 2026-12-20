# Ghostel generic connections and optional Rexel WebSocket

Ghostel exposes one public connection opener.  It owns endpoint transport,
byte framing, native terminal attachment, and event delivery; applications
provide policy through Lisp callbacks.

Rexel is one optional application of the WebSocket framing.  It supplies
Rex-specific paths, protocols, HELLO/WELCOME markers, control callbacks,
reconnect policy, and terminal acknowledgements.  Ghostel core does not require
Rex, a Rex server, or a Rex-specific native protocol.

## Architecture

These before-and-after diagrams show the Rexel paths used for the benchmark below. The generic opener also supports non-WebSocket endpoints and framing, as described in the API sections.

### Before: Lisp WebSocket

Rexel split terminal bytes from embedded controls in `rexel--on-live-bytes`, then called `ghostel-write-output` to parse VT output on the Emacs thread.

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

In the native Rexel path, WebSocket framing and terminal parsing move off the Emacs thread. Native PTYs still feed the same VT parser without WebSocket framing.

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

## Public API

The primary form is:

```elisp
(ghostel-open-connection
 :endpoint ENDPOINT
 :terminal BUFFER-or-nil
 :framing FRAMING
 :control '(:delimited :start START :terminator END)
 :on-open OPTIONAL-OPEN-CALLBACK
 :on-data OPTIONAL-DATA-CALLBACK
 :on-message OPTIONAL-WEBSOCKET-MESSAGE-CALLBACK
 :on-control OPTIONAL-CONTROL-CALLBACK
 :on-close OPTIONAL-CLOSE-CALLBACK)
```

`:terminal` may be a Ghostel buffer or `nil`.  A buffer attaches the connection
to native terminal parsing and rendering; `nil` keeps it connection-oriented.
The old `ghostel-open-terminal` function remains a compatibility wrapper over
the same opener and current Rex callers.  For terminal in-band control,
`:control '(:delimited :start START :terminator END)` specifies the framing and
`:on-control` receives `(CONNECTION CONTROL)`.

## Endpoints

| Endpoint | Owner | Purpose |
|---|---|---|
| `(:tcp HOST PORT)` | Zig | Direct TCP socket |
| `(:named-pipe NAME)` | Zig | Native named-pipe socket |
| `(:emacs-stream PROCESS)` | Emacs | Attach an existing TLS, SSH, Unix, or other Elisp stream; Ghostel closes it when the connection ends |
| `(:process COMMAND)` | Emacs | Binary process pipe; `COMMAND` may be a string or executable list |
| `(:pty COMMAND)` | Zig | Native PTY process, used by ordinary Ghostel terminal launches |
| `(:fed)` | Caller | Caller-fed bytes via `ghostel-connection-feed`; useful for bridged sessions |
| `(:tls HOST PORT)` | Emacs compatibility | Convenience wrapper for a TLS stream |
| `(:unix PATH)` | Emacs compatibility | Convenience wrapper for a Unix/local stream |

`:tls` and `:unix` are compatibility endpoints until native implementations
are exposed.  They adapt ordinary Emacs network processes to the generic
worker; they do not add a second public codec or transport protocol.

## Framing

| Framing | Native behavior |
|---|---|
| `:raw` | Delivers byte chunks unchanged through `:on-data` |
| `(:lines :separator SEPARATOR)` | Splits at a configured separator; LF is the default; CRLF is accepted; a final partial line is delivered at EOF |
| `(:websocket :path PATH :protocol PROTOCOL :host HOST)` | Parses and encodes WebSocket frames, including optional control-frame and close behavior |

`(:lines :separator SEPARATOR :max-line-length LENGTH)` sets the delimiter and
line-length limit.  A line's separator is not included in delivery.  Sending
through a line-framed connection does not append a separator automatically.

When `:framing` is omitted, legacy `:protocol`, `:path`, or `:on-message`
inputs infer `(:websocket ...)`; otherwise the default is `:raw`.  WebSocket
remains optional and is not a dependency for raw, line, process, PTY, fed,
TCP, or named-pipe connections.

Generic callbacks are:

- `:on-open (CONNECTION)` when the endpoint is ready.
- `:on-data (CONNECTION DATA)` for raw and line data.
- `:on-message (CONNECTION OPCODE PAYLOAD)` for legacy WebSocket compatibility.
- `:on-control (CONNECTION CONTROL)` for generic or terminal control payloads.
- `:on-close (CONNECTION STATUS REASON)` for close, EOF, HTTP upgrade, or transport failure.

`ghostel-connection-send TOKEN DATA &optional METADATA` sends raw or line
bytes and preserves the legacy Rex/WebSocket `(CONNECTION OPCODE PAYLOAD)` form.
`ghostel-connection-feed TOKEN BYTES-or-nil` feeds a `:fed` connection;
`nil` means EOF.  `ghostel-connection-close TOKEN &optional STATUS REASON`
closes or aborts a connection.  Terminal callers use
`ghostel-connection-ack TOKEN MODE &optional TAIL` or
`ghostel-terminal-ack TERMINAL MODE &optional TAIL` on the same opaque-token
model.

Tokens are opaque integers and are registered together so connection and
terminal tokens cannot collide.  Native handles belong to the producing module
generation and remain usable across supported renderer reload handoffs.

## Native execution and wake-up

Endpoint transport, generic framing, WebSocket framing, and terminal VT parsing
run in native worker threads.  Emacs process filters enqueue bytes and do not
parse terminal escape sequences.  UI and application policy callbacks run on
the Emacs thread.

Native workers wait on their transport FDs, wake events, condition variables,
or bounded real deadlines.  A producer signals readiness immediately; the
Emacs side drains typed native event batches when the wake channel fires.
There is no fixed 250 ms transport polling, 1 ms event-queue sleep, or
`read-from-string` parsing of typed native events.  Real handshake,
keepalive, operation, and close deadlines are bounded protocol timers, not
polling intervals.

Terminal output, control, resize, snapshot restore, ACK, and close are ordered
through one worker.  A renderer or snapshot operation that requires Emacs
`Env` uses an explicit typed fence/barrier, performs the Emacs-thread operation,
and acknowledges the worker before subsequent output proceeds.  PTY process
ownership retains PID, child handle, foreground queries, reaper, resize, reply,
exit status, and module reload behavior.

The typed generic path uses `ghostel-open-connection` with endpoint and framing;
legacy Rex/PTY compatibility dispatch retains profile behavior and terminal
ownership over the same server transport and unified opaque-token registry.
It is not a second public protocol.

## Rexel and Rex

Rexel adapts a Rex endpoint to the generic opener:

```elisp
(ghostel-open-connection
 :endpoint '(:named-pipe "\\\\.\\pipe\\rex")
 :framing '(:websocket)
 :path "/api/control"
 :protocol "rex.control.v1"
 :on-message ...)

(ghostel-open-connection
 :endpoint '(:tcp "127.0.0.1" 7297)
 :terminal ghostel-buffer
 :framing '(:websocket)
 :path "/api/data"
 :protocol "rex.data.terminal.v1"
 :hello hello
 :on-message ...
 :on-control ...)
```

The Rex examples use Ghostel WebSocket configuration; they do not define it as
a Ghostel core requirement.  TCP, named pipe, Emacs stream, process, PTY, and
fed endpoints share the generic framing and event machinery.

Existing Rex behavior remains compatible:

- The old opcode/payload send and close-status shapes remain accepted.
- HELLO/WELCOME, terminal markers, and committed resume offsets remain
  Rex profile behavior.
- `ghostel-open-terminal` remains the compatibility wrapper.
- Old Rex and `ghostel-open-terminal` callers do not need to migrate immediately.

## tmux

tmux integration has no tmux-specific Ghostel endpoint or native protocol.
It has no native tmux profile.  A tmux control client uses an ordinary
`:process` or `:pty` pipe.  tmux control
mode may pass its DCS body through the native VT handler, but the external tmux
package owns pane selection, UI, and control policy.

Fed pane terminals attach a Ghostel buffer and use `:fed` with
`ghostel-connection-feed`, native line or raw framing, and native VT parsing.
The external package owns snapshot, pane resize, and control dispatch; Ghostel
owns bytes, framing, terminal state, rendering, and event ordering.

## Alternatives

| Approach | Trade-off |
|---|---|
| Keep `websocket.el` or a second Lisp codec | Preserves Lisp transport coverage but duplicates framing and still routes native PTY and WebSocket parsing differently |
| Public Elisp WebSocket codec/feed helpers | Small Elisp surface but cannot own native TCP/named-pipe reads or native terminal parsing |
| Separate tmux native protocol | Would couple core Ghostel to one multiplexer and duplicate generic process/fed terminal behavior |
| Generic endpoint plus native framing and terminal workers | One transport/framing path for sockets, processes, PTYs, fed bridges, and optional Rexel |

The generic endpoint keeps application policy outside Ghostel and keeps
transport I/O, framing, VT parsing, and event delivery in Ghostel's native
workers.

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
