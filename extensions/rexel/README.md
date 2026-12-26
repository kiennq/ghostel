# Rexel

Rexel attaches to [Rex](https://www.superlogical.com/rex) sessions and shows
their terminal blocks in Ghostel buffers. This directory vendors the core
Rexel package and project integration from
[`kiennq/rexel` commit `a9a68e0`](https://github.com/kiennq/rexel/commit/a9a68e0f7a6c8acccf5bac63faede9c93c689b27).
It is separate from the core Ghostel package; installing Ghostel does not
automatically load Rexel. Vendored docstrings are adjusted for Ghostel's
lint rules and Windows named-pipe configuration.

## Installation

Requires Emacs 28.1+, Ghostel 0.70.0+ with its matching native module, and
Rex 1.0.0+ with a running server.

```emacs-lisp
(use-package rexel
  :vc (:url "https://github.com/kiennq/ghostel"
       :lisp-dir "extensions/rexel"
       :rev :newest))
```

For a checkout, add the directory to `load-path`:

```emacs-lisp
(add-to-list 'load-path "/path/to/ghostel/extensions/rexel")
(require 'rexel)
```

Use `M-x rexel-attach` to pick a session or `M-x rexel-new-session` to create
one. `rexel-project.el` provides project integration.

Each terminal block opens in its own Ghostel buffer. Set `rexel-attach-display` to `focused` to open the focused terminal automatically, or use `C-u M-x rexel-attach` to pick a terminal. Rexel does not mirror the Rex pane layout; arrange the buffers with Emacs's normal window commands.

On Windows, Rexel discovers the local Rex named pipe automatically; no TCP
listener is required. Run `rex server status` to see its endpoint. To select a
custom pipe explicitly:

```emacs-lisp
(setq rexel-hosts
      '(("my-rex" . "npipe:////./pipe/my-rex")))
```

The optional `consult-rexel` package remains separate in the upstream Rexel
repository. See the [Rexel manual](https://github.com/dakra/rexel) for full
usage and the [license](LICENSE) for redistribution terms.
