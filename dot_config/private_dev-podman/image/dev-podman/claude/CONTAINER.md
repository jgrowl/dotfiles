# Environment: dev-podman sandbox

You are running inside a rootless Podman development container started by the
host's `dev` launcher. This note describes the environment; it is not a
project handoff and contains no host conversation history.

## What is available

* The project checkout is an independent copy under `/mnt/code/workspaces/`.
  It is the user's daily source of truth. The original checkout in the host
  home directory is not visible and is never updated automatically.
* Mounts depend on the project (see `~/.claude/dev-podman-project.md`):
  either the host's two data drives `/mnt/code` and `/mnt/data` whole,
  read/write (every such project can read, change and delete files on both),
  or only this checkout and its build directory. Be careful with destructive
  commands there, and never assume a file on them is disposable.
* Build outputs belong under `$DEVPOD_BUILD_DIR` (on `/mnt/code/build/`).
  A `target` symlink in the checkout may already point there.
* Tools depend on the project's tooling profiles:
  `/opt/dev-podman/environment.json` lists them (absent in the legacy full
  image) and `/opt/dev-podman/versions.txt` lists versions. Every image has
  Git, Python 3, ripgrep, fd, jq, just and watchexec; the items below apply
  only when their profile is present. A missing tool means a missing
  profile: say so, and suggest adding it to the checkout's `.devpod.toml`
  (the user approves it on the host); never try to install it another way.
* Rust (`rust`): rustup toolchain in `/opt/rustup` (read-only), cargo,
  rust-analyzer, clippy, rustfmt.
* `wasm-bindgen` (`wasm`) runs the version the nearest `Cargo.lock` requires;
  `devpod-wasm-bindgen list` shows what is installed, and
  `devpod-wasm-bindgen install VERSION` builds a missing one into `$HOME`.
* wasi-sdk (`wasm`) in `/opt/wasi-sdk` (`$WASI_SDK_PATH`, `$WASI_SYSROOT`).
* Playwright's (`browsers`) Chromium, Firefox and WebKit in `$PLAYWRIGHT_BROWSERS_PATH`
  (`/opt/ms-playwright`, read-only); `npx playwright install` cannot run
  here. A project needing another Playwright version needs an image rebuild.
* Fonts: the image's only; host fonts are not visible. `fonts` adds Noto
  core and extra weights with DejaVu as the monospace default. Python modules
  for the system `python3` come from Debian packages (`python-xml`: lxml);
  `pip install --user` is not picked up by `python3 -I`.
* Dotfiles work (`dotfiles`): chezmoi, shellcheck, luacheck. Render chezmoi
  sources only into temporary directories (`--destination`, `--config`,
  `--cache`, `--persistent-state` under `mktemp -d`), never into `$HOME`.
  Test a changed Neovim configuration with `devpod-nvim-test DIR` (temporary
  state, no credentials), not by copying it over `~/.config/nvim`.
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
* SSH is unavailable. Seeded repositories start without remotes (the user
  adds them with `dev github remotes`).

## Git identity and GitHub (when the host policy provides them)

* Commits use the project's Git identity, set by the host (run
  `devpod-git status` to see each repository's effective identity and where
  it comes from). Never change `user.name`/`user.email`, set
  `GIT_AUTHOR_*`/`GIT_COMMITTER_*`, or create repository-local identities
  unless the user asks: authorship must stay correct. In a project without
  an identity, commits are refused: tell the user, do not invent one.
* Projects may have a GitHub credential (a fine-grained token limited to
  specific repositories) loaded by the user. Git then works normally over
  HTTPS: `fetch`, `pull`, `ls-remote`, `submodule update --init --recursive`,
  Cargo Git dependencies, and `push`. SSH-style remote URLs
  (`git@github.com:…`, the user's SSH aliases) are rewritten to HTTPS
  automatically; keep the canonical URLs in `.gitmodules`, `Cargo.toml`,
  `Cargo.lock` and remotes.
* Being able to push is not permission to push. Publish only what the user
  asked you to publish, to the branch they named. Never force-push, delete
  or rewrite remote branches or tags, change repository settings, publish
  packages or releases, push private data, or touch repositories outside the
  task, unless the user explicitly asks for that specific action.
* Never read, print, copy or transmit the credential (for example by
  querying the credential cache or `git credential fill`), and never embed
  tokens in URLs or configuration. If GitHub access fails, report the
  message (`dev github login` on the host reloads an expired credential);
  do not work around it.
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
