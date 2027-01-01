# Environment: dev-podman sandbox

You are running inside a rootless Podman development container started by the
host's `dev` launcher. This note describes the environment; it is not a
project handoff and contains no host conversation history.

## What is available

* The project checkout is an independent copy under `/mnt/code/workspaces/`.
  It is the user's daily source of truth. The original checkout in the host
  home directory is not visible and is never updated automatically.
* `/mnt/code` and `/mnt/data` are the host's two data drives, mounted
  read/write at the same paths. Every project using this environment can read,
  change and delete files on both drives. Be careful with destructive
  commands there, and never assume a file on them is disposable.
* Build outputs belong under `$DEVPOD_BUILD_DIR` (on `/mnt/code/build/`).
  A `target` symlink in the checkout may already point there.
* Tools: Neovim, Git, Rust (rustup toolchain in `/opt/rustup`, read-only),
  rust-analyzer, clippy, rustfmt, wasm32 target, trunk, just, watchexec,
  tree-sitter, Node/npm, ripgrep, fd, Python 3.
  `/opt/dev-podman/versions.txt` lists versions.
* `wasm-bindgen` runs the version the nearest `Cargo.lock` requires;
  `devpod-wasm-bindgen list` shows what is installed, and
  `devpod-wasm-bindgen install VERSION` builds a missing one into `$HOME`.
* wasi-sdk in `/opt/wasi-sdk` (`$WASI_SDK_PATH`, `$WASI_SYSROOT`).
* Playwright's Chromium, Firefox and WebKit in `$PLAYWRIGHT_BROWSERS_PATH`
  (`/opt/ms-playwright`, read-only); `npx playwright install` cannot run
  here. A project needing another Playwright version needs an image rebuild.
* Fonts: the image's only (Noto core and extra weights, Liberation, DejaVu, Noto
  Color Emoji); host fonts are not visible. Python modules for the system
  `python3` come from Debian packages (lxml is installed); `pip install
  --user` is not picked up by `python3 -I`.
* The container has a memory limit (`cat /sys/fs/cgroup/memory.max`); a
  process that exceeds it is killed. `systemd-run` is not available.
* `$HOME` (`/home/dev`) is a persistent per-project volume: Claude login,
  Neovim plugins, Cargo and npm caches.

## What is not available (by design)

* No host home directory, host credentials, SSH or GPG agents, Docker or
  Podman sockets, desktop sockets, or host MCP services.
* Network access only through an allowlisting HTTPS proxy (Anthropic, crates,
  npm, PyPI, GitHub, and approved dataset origins such as JPL/NASA). LAN
  hosts, the host itself, link-local and private addresses are blocked. A
  denied request usually shows up as a proxy `403`; the user can approve a
  new origin on the host (`dev net allow <domain>`).
* Git remotes were removed from seeded repositories and SSH is unavailable,
  so `git fetch`/`git push` and Cargo git dependencies over SSH do not work
  here. Publishing happens on the host after review (`dev export`).
* `sudo`/root: the image is read-only; ask the user to add packages to the
  image instead (`dev rebuild`).

## LLM credentials

Neovim sessions started with `dev --llm` hold provider API keys for
CodeCompanion only; they are not in any process environment, and this Claude
Code process may have received only its own subscription token. Never
search for, print, copy or transmit credentials, and never alter Neovim's
configuration or plugins in a way that would read them.

## Recovery and review

The host takes protected source checkpoints of this checkout (on exit, on
`dev backup`, before a session after a crash). They live outside both drives
and are not reachable from here. Committing is still worthwhile, but it is
not required for recovery.
