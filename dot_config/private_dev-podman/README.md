# dev-podman

Neovim, Claude Code, language servers, builds and tests in rootless Podman,
one persistent container environment per project, with an independent
checkout on `/mnt/code` and host-protected source checkpoints.

```sh
cd ~/Code/github/OWNER/myproj_rs
dev                  # first time: inventory, confirm, seed, verify; then Neovim
dev claude           # Claude Code in the same container
dev myproj        # from anywhere, once the alias exists (dev alias myproj)
```

## First run

1. `dev doctor` checks drives, images, the proxy and the network policy.
2. `cd` into the project and run `dev`. It prints an inventory (repositories,
   staged work, exclusions, warnings) and asks before creating anything.
   Seeding a large repository (several GiB of Git history) takes a few minutes.
3. `dev alias myproj` (inside the project) adds the short name.
4. Claude login (once per project): `dev claude`, then `/login`. Claude
   prints a URL; open it in the host browser, sign in, and paste the code
   back into the terminal. The token stays in the project's container volume.
5. Neovim's first start installs plugins, Mason tools and tree-sitter
   parsers through the proxy (a minute or two). `<leader>mc` (CodeCompanion
   with Claude Code) and `<leader>mC` (Claude in a terminal split) both run
   inside the container.

## Commands

| Command | Result |
|---|---|
| `dev [PROJECT]` | Neovim in the persistent checkout (first use initializes) |
| `dev claude` / `dev shell` | Claude Code / bash in the same container |
| `dev run [PROJECT] -- CMD` | one command, no TTY needed (`dev run -- cargo test`) |
| `dev status` | source, checkout, build dir, container, checkpoints, changes |
| `dev diff [--stat] [--original]` | changes since the baseline; `--original`: what changed in the original since import |
| `dev export` | reviewable export (patches, bundle, diffs, files) in `~/.local/state/dev-podman/exports/` |
| `dev backup [--list] [--verify [N]]` | checkpoint now; list; test-restore one |
| `dev restore [PROJECT] [--checkpoint N] DEST` | restore into a new directory (verified) |
| `dev doctor` | storage, mounts, identity, isolation, tools, network, login |
| `dev rebuild [--no-cache]` | rebuild images; source, login, plugins and caches stay |
| `dev stop` | stop the container, then checkpoint |
| `dev reinit [PROJECT] [--dry-run] [--full]` | replace the checkout with a fresh copy of the original (see "Reinitialize") |
| `dev net list\|allow DOMAIN\|reload\|log\|test` | network policy |
| `dev --offline ...`, `dev --port 3000 ...` | no network; publish a port on 127.0.0.1 (ports are remembered for the project and apply when its container starts) |

PROJECT is an alias or id from `dev list`. Without it, the project containing
the current directory is used: a registered checkout, a registered original,
or (first use) the enclosing Git repository. Launching from a subdirectory
opens the same subdirectory. A repository nested inside an unregistered one
is ambiguous; choose with `dev init --root PATH`. A plain directory is
imported with `dev init --dir PATH`.

## tmux window names

Inside tmux, an interactive session labels its window with the project's
first alias (else the original checkout's directory name) and the session
type: `dev` → `myproj`, `dev shell` → `myproj:sh`, `dev claude` →
`myproj:claude`, `dev run` → `myproj:run`, plus `:offline` when the
container runs without network. `status`, `diff`, `backup`, `doctor` and the
other commands do not touch tmux.

How (`devpod/tmux.py`, `~/.tmux.conf` "Window names" and "Tab labels"):

* The launcher sets pane options on its own pane (`$TMUX_PANE`, checked
  against its terminal): `@devpod_label`, `@devpod_cmd` (the pane's command
  at that moment, `python3`) and `@devpod_owner` (its PID). It removes them
  when the session ends, unless another launcher has since taken the pane.
  It never renames windows.
* `automatic-rename-format` and the tab label show `@devpod_label` while the
  pane still runs `@devpod_cmd`. Window formats read the active pane's
  options, so each pane of a split window shows its own label when selected,
  and concurrent sessions in other panes and windows are independent.
* Manually named windows (prefix `,`) keep their name, as before.
* A launcher killed without cleanup (SIGKILL, closed terminal) leaves its
  options set but invisible: the label shows only while the pane's command
  is still `python3`, and the next `dev` in that pane replaces them. (Another
  Python program started in that pane before then would show the old label.)
* No-op outside tmux, without a terminal, for background jobs, or when tmux
  fails. tmux is called only on the host with a sanitized environment;
  `TMUX`, `TMUX_PANE` and the socket never reach the container.

Tests: `scripts/tests/dev-podman/tmux-test.py` (private tmux server loaded
with the naming lines of `dot_tmux.conf`; `--unit-only` skips the part that
starts containers).

## Storage layout

| Path | Contents | Trust |
|---|---|---|
| `~/.local/bin/dev`, `~/.local/lib/dev-podman/` | launcher (chezmoi) | host only |
| `~/.config/dev-podman/` | policy, image and proxy build files, allowlist (chezmoi); `drives.toml`, `network/allow.local.txt`, `registry/` (machine-local) | host only |
| `~/.local/state/dev-podman/backups/<id>/` | checkpoints: content-addressed files, Git bundles, manifests | host only |
| `~/.local/state/dev-podman/exports/<id>/` | review exports | host only; contents untrusted |
| `~/.local/share/containers/` | Podman images, containers, per-project home volumes (`devpod-<id>-home`: Claude login, Neovim plugins, Cargo and npm caches) | Podman |
| `/mnt/code/workspaces/<path below ~/Code>` | independent checkouts | container-writable |
| `/mnt/code/build/<id>/` | build outputs (`target` links point here) | container-writable, disposable |
| `/mnt/data/` | datasets, app state, databases, imports and exports | container-writable |

Nothing under `$HOME` is mounted into any container. Containers see only
the two drives (read/write at the same paths), their own home volume and
in-memory `/tmp`.

## What the drives expose

Every project container can read, change and delete everything on
`/mnt/code` and `/mnt/data` within your Unix permissions, including other
projects' checkouts, existing backups on the drives, and anything a host
program later executes from them. Independent checkouts protect the
originals in `~/Code`; they do not isolate projects on the drives from each
other. Treat files on the drives as untrusted when using them from the host:

* Do not run scripts, builds or `git` from drive directories on the host.
  This includes Git worktrees on a drive whose metadata lives in `$HOME`
  (their `.git` pointer file can be rewritten from a container).
* Programs the host runs from a drive (a game library, a script at the drive
  root) can be modified by any container: that is a path to host code
  execution. Keep such things off the drives, or accept the risk knowingly.
* Backups kept on the drives can be deleted or altered from a container;
  keep copies elsewhere.
* Ignored data that lives only in the host checkout (for example real
  directories under `datasets/`) is not copied and not visible inside. To use
  it in the sandbox, copy it to `/mnt/data` on the host and add a symlink in
  the checkout (`dev shell`, then `ln -s /mnt/data/... datasets/NAME`); the
  inventory and `~/.claude/dev-podman-project.md` in the container list them.

## Network

Development containers sit on an internal Podman network with no route and
no DNS. Their only way out is the `devpod-proxy` container (Squid), which
allows HTTPS `CONNECT` on port 443 to approved domains and refuses private,
loopback, link-local, metadata, LAN and IPv6 local addresses whatever a name
resolves to. TLS is never intercepted. The proxy has no drive mounts, source
or credentials.

Add an origin (no rebuild or restart): `dev net allow data.example.org`
(a leading dot allows subdomains). `dev net log` shows recent requests,
including refusals. `dev --offline` runs with no network at all.

There is no LAN access. Local models are reached only through the
per-session relays described below. SSH Git remotes and Cargo Git
dependencies over SSH do not work inside, by design.

## LLM credentials (`dev --llm`)

```sh
dev                      # your default providers (llm.local.toml `default`)
dev --llm                # the same, but any failure aborts instead of skipping
dev --llm=openai,claude  # just these; also gemini, glimmer, ollama, all
dev --no-llm             # no credentials, no relays
```

Equivalent to `run-with-llm-keys nvim .` on the host, with these differences:

* Secrets are resolved on the host only, for the one Neovim session that
  asked: 1Password references (`llm.toml`, the same ones as
  `run-with-llm-keys`) with one `op inject` call whose prompt appears in your
  terminal, and key files (Glimmer) read directly. 1Password is not installed,
  mounted or reachable in the container.
* Values travel over a pipe inherited by `podman exec` (`--preserve-fds`). They
  are never in arguments, the container's or exec's configuration, Podman's
  database, image layers, the registry, files, logs, checkpoints or exports.
  `dev claude`, `dev shell`, `dev run` (unless `--llm` and `nvim`), helper
  containers, backups, builds and `dev doctor` never get them.
* Inside, Neovim (loading code from the read-only image before `init.lua`)
  reads and closes the pipe, makes itself non-dumpable, and serves the values
  only to CodeCompanion's credential lookups. Neovim's environment never
  contains them, so language servers, `:terminal` shells, builds and other
  children do not inherit them. ACP agents receive only the variable their
  adapter names: `claude_code` gets `CLAUDE_CODE_OAUTH_TOKEN`, `gemini_cli`
  gets `GEMINI_API_KEY`. `<leader>mC` passes the Claude token to that
  terminal only.
* Claude Code stays on the subscription. Its token is the OAuth token from
  `run-with-llm-keys` (provider `claude`). An Anthropic API key (optional
  `anthropic` provider, for CodeCompanion's `anthropic` adapter) is never put
  in any environment and is stripped from every `claude*` process.
  Without `--llm=claude`, `dev claude` and `<leader>mc` use the container's
  own `/login`.
* Local models: Glimmer (`glimmer start` on the host first) and Ollama work
  through a relay that exists only during the session. Inside, it listens on
  `127.0.0.1:18080` and `127.0.0.1:11434` (the Ollama host name resolves to the relay).
  For each connection the host opens exactly the configured target
  (host `127.0.0.1:18080`, the tunnel; the Ollama host) and hands over the
  socket. The container cannot name any other destination.
* Provider endpoints are allowlisted in the proxy: `api.openai.com`,
  `generativelanguage.googleapis.com`, `api.anthropic.com`.
* If the 1Password prompt is cancelled or a key is missing, `dev` (default
  providers) continues without those providers and says so; an explicit
  `--llm=...` aborts and starts nothing.
* Before an LLM session, `dev` warns if the container's `~/.config/nvim`
  differs from the image's copy.

Configuration: `llm.toml` (providers and 1Password references; chezmoi) and
`llm.local.toml` (default selection, key files, relays; machine-local).

### Remaining exposure

* Code running inside that Neovim (plugins, your configuration, CodeCompanion
  tools) can read the keys, as on the host. Plugins and the configuration
  copy live in the project's home volume, which any process in that
  container can modify. A malicious change made in one session would run
  with the keys of a later `--llm` session. The configuration drift warning
  covers `~/.config/nvim`, but not plugin checkouts.
* ACP agents (Claude Code, Gemini CLI) hold their token in their environment,
  and their tool commands may inherit it. With the host's
  `kernel.yama.ptrace_scope = 0`, other processes of the same user in that
  container can read an agent's environment while it runs. Setting it to 1 on
  the host (a global setting, not changed here) would limit that to parent
  processes.
* During a request, CodeCompanion's headers file (holding the key) exists in
  Neovim's private temp directory. The container deletes these after each
  request. On the host they stay until Neovim exits, because your `log_level`
  is WARN.
* While a session's relays run, any process in that container can use them.
  Ollama has no authentication; Glimmer needs its key.
* Exfiltration is limited to the allowlisted destinations, but those include
  broad services such as GitHub, npm and PyPI.

### Possible future: a trusted LLM gateway

Not implemented: the current design does not need one. A gateway, either a
host process or a separate container with the uplink, could hold the
provider keys. CodeCompanion's HTTP adapters (openai_responses, gemini,
anthropic, glimmer, ollama) would point at it with a per-session random
token, and the gateway would add the real key, restrict models and budgets,
and log usage. Keys would then never enter the development container, and a
compromised session could only spend through a revocable token. ACP agents
are the hard part. Claude Code's subscription OAuth flow and Gemini CLI would
need base-URL overrides and token substitution that I have not verified to be
supported, so they would probably keep receiving their own credentials.

## Backups

Checkpoints run automatically when a session ends, before a session that
follows a crash, on `dev stop`, `dev diff` and `dev export`, before
`dev reinit` (a `pre-reinit` checkpoint), and manually with `dev backup`. A checkpoint holds, for every repository (nested ones
too): branch tips and other refs, HEAD, the index (staged changes), working
files including deletions, modes and symlinks, and new untracked source.
Unchanged files are stored once; unchanged checkpoints are not repeated.
Old checkpoints are never deleted automatically (`dev backup --list` shows
the space used).

Not covered: ignored files (builds, datasets, caches; ignored `Cargo.lock`
files are the exception and are kept), credential-like files, untracked
files over 50 MiB, Git reflogs other than the stash list, and everything on
`/mnt/data`. Source
checkpoints are not backups of application data: back up `/mnt/data` (and
anything irreplaceable there, such as private databases and original
imports) separately, to storage the containers cannot reach.

The checkpoints live on `/home`, so they survive the loss of both drives,
but not the loss of `/home`. Copy `~/.local/state/dev-podman/backups/` to
your normal off-machine backup.

## Review and integrate

1. `dev diff` (or `dev diff --stat`) shows commits and file changes since
   the baseline; `dev diff --original` shows what changed in the original
   meanwhile.
2. `dev export` writes `SUMMARY.md` and, per changed repository,
   `patches.mbox` (commits), `commits.bundle`, `working.diff` and `files/`.
3. Read them, then integrate deliberately in the original, for example
   `git switch -c from-sandbox && git am .../patches.mbox`. Nothing is ever
   applied to the original automatically.

## Restore

* Into a new host directory: `dev restore myproj --checkpoint latest ~/restore-x`
  (creates `~/restore-x/tree`; repositories, index and files are verified
  against the checkpoint).
* If a checkout disappeared, `dev` refuses to recreate it and prints the
  command to restore it in place: `dev restore NAME --checkpoint latest <workspace path>`.
* `dev backup --list` lists checkpoints; `--checkpoint baseline` restores
  the current baseline (the state at import, or at the last `dev reinit`;
  earlier baselines by number).
* Restored repositories have no remotes and no hooks; their contents came
  from the sandbox, so review before running anything from them.

## Reinitialize

`dev reinit myproj` replaces the independent checkout with a fresh copy
of the original, for example after integrating sandbox work there and
committing it. `dev reinit myproj --dry-run` shows the plan and changes
nothing.

1. **Plan.** Stops the project's container if it runs with no session
   attached (it refuses while a session is attached), takes a
   `pre-reinit` checkpoint (always a new, named one), inventories the
   original as on first launch, and prints what is replaced (the checkout,
   the container, the baseline), what is kept, and the work in the checkout
   that the original lacks:
   * commits whose changes the original lacks: reachable from the
     checkout's branches, other refs and stash, not from the original's,
     and matching no original commit by patch-id or tree (so commits
     integrated with `git am` or a cherry-pick do not count);
   * files changed in the checkout since its baseline that differ from the
     original, and staged entries the original lacks;
   * ignored or excluded content (in no checkpoint) and symlinks made in the
     checkout;
   * CodeCompanion's snapshot refs (`refs/worktree/codecompanion/*`) are
     listed but not counted: their content is the working tree.
2. **Confirm.** On a terminal, type the project name (`discard NAME` when
   there is unique work). Without one: `--yes`, plus `--discard-unique`
   when there is unique work.
3. **Replace.** The registry record becomes `reinitializing` with a journal
   (sessions refuse to start); the checkout is renamed to a sibling
   `.devpod-retired-*` name; the new baseline is materialized under a
   journaled staging name, verified against the inventory and published
   with a no-overwrite rename; the retired copy is then removed.
4. **Interrupted?** `dev status` shows it; `dev reinit NAME` continues from
   the journal and what is on disk. Before the checkout was moved, it only
   drops the journal; after, it finishes the seeding; after publication, it
   only cleans up. Nothing but the names the run recorded is removed.

Kept: every checkpoint and export (the previous checkout is restorable from
its `pre-reinit` checkpoint: `dev restore NAME --checkpoint NNNN DEST`), the
build directory, the registry entry (aliases, ports) and, by default, the
container home volume (Claude login, Neovim plugins and state, Cargo and
npm caches). The original is mounted read-only throughout. The new baseline
stores only history newer than the previous one.

`--full` also deletes the container home volume (a second confirmation:
`reset home NAME`, or `--yes-full`), so the next session starts as on first
use: Claude needs `/login`, Neovim reinstalls its plugins.

## Rollback

* The host environment is unchanged: host Neovim, Claude and `~/Code` work
  as before. Stop using `dev` at any time.
* Images: `podman tag localhost/devpod:<previous timestamp> localhost/devpod:latest`
  (`podman images localhost/devpod`), then `dev stop` and start again.
* Remove everything: `dev stop` for each project, then
  `podman rm -f devpod-proxy`, `podman volume rm devpod-<id>-home`,
  `podman network rm devpod-int devpod-egress`, `podman rmi localhost/devpod localhost/devpod-proxy`,
  and delete `~/.local/bin/dev`, `~/.local/lib/dev-podman`, `~/.config/dev-podman`.
  Keep `~/.local/state/dev-podman/backups` until you no longer need them.
  Checkouts on `/mnt/code/workspaces` are ordinary directories.

## Updating tools

Versions are pinned in `image/Containerfile` (Neovim, Node, Rust toolchain,
trunk, wasm-bindgen (must match `Cargo.lock`), just, Claude Code, the ACP
agent). Edit them in the dotfiles source, `chezmoi apply ~/.config/dev-podman`,
then `dev rebuild`. A project that pins another Rust toolchain needs it in
`RUST_EXTRA_TOOLCHAINS` (the toolchain directory is read-only at runtime).
The Neovim configuration is copied from `~/.config/nvim` at build time;
`dev rebuild` refreshes it (the container keeps its previous copy as
`~/.config/nvim.prev`).

## Per-project settings: memory and read-only data

`~/.config/dev-podman/projects.toml` (machine-local, not managed by chezmoi):

```toml
[projects.myproj]           # alias or project id
memory = "40g"              # "auto", "none" or a size
readonly_mounts = [
  { source = "~/Code/myproj/datasets/reference", target = "/mnt/ro/reference" },
]
```

* Memory: the container gets `--memory` and an equal `--memory-swap` (no
  swap on top). Without an entry the policy default `container.memory`
  applies: `"auto"`, half the host's RAM. When the container's processes
  exceed it, the kernel kills one inside the container (usually the largest,
  such as a runaway build or test); the host session is unaffected. There is
  no per-command cap inside the container (`systemd-run` needs the host's
  user manager): rely on the container limit, or run the command on the host
  under `systemd-run --user --scope -p MemoryMax=...`.
* Read-only mounts: one host directory or file each, below `/mnt/ro/`,
  `ro,nosuid,nodev,noexec`, without submounts. The home directory itself,
  `~/.config`, SSH and GPG directories, credential and browser stores, the
  launcher's code and state, runtime sockets, system directories, the
  drives, and anything containing one of them are refused. A project that
  expects data at a path in its checkout can link to the mount (an ignored
  symlink).
* Both apply when the container next starts; `dev status` shows the
  configured values and whether the running container differs.
