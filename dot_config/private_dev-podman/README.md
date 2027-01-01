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
| `dev profiles [show NAME \| check NAME...]` | the profile catalog, one profile's contents, its checks |
| `dev requirements [approve\|reset] [PROJECT]` | a project's effective, approved and pending requirements; approve at the host |
| `dev image [build] [PROJECT \| --profiles A,B]` | which image a project uses, whether it needs a rebuild, who shares it; build it |
| `dev images [--usage] \| dev images prune [--dry-run]` | all environment images, their users and storage; remove unused ones |
| `dev review [PROJECT]` | proposed commits into a new `review/...` branch of the original (no checkout, no hooks) |
| `dev github status\|login\|logout [PROJECT]` | the project's Git identity and GitHub credential; load it from 1Password into the running container, or clear it |
| `dev github remotes [PROJECT] [--dry-run]` | add the missing `origin` remotes in the checkout (root from the original, submodules from `.gitmodules`) |
| `dev --offline ...`, `dev --port 3000 ...` | no network; publish a port on 127.0.0.1 (ports are remembered for the project and apply when its container starts) |

PROJECT is an alias or id from `dev list`. Without it, the project containing
the current directory is used: a registered checkout, a registered original,
or (first use) the enclosing Git repository. Launching from a subdirectory
opens the same subdirectory. A repository nested inside an unregistered one
is ambiguous; choose with `dev init --root PATH`. A plain directory is
imported with `dev init --dir PATH`.

## Profile environments

Projects no longer need the whole Mnemosyne-sized image. A project declares
the tooling it needs in a small `.devpod.toml` at its root, or the host
selects it in `projects.toml`; the launcher composes an image from reviewed
profiles (base, node, native, rust, wasm, web, fonts, browsers, python-xml,
dotfiles, editor), builds only the combinations actually used, and shares
identical requirements and common prefixes between projects.

```toml
# .devpod.toml (schema 1: nothing else is allowed)
version = 1

[environment]
profiles = ["rust"]
```

* A new profile from a descriptor needs your approval at a host terminal
  (`dev requirements approve PROJECT`, or the prompt when a session starts);
  until then the container starts without it. Formatting, order and
  removals need none. A project can never set mounts, network, credentials,
  limits, packages or build steps.
* The editor (Neovim, CodeCompanion's agents) is added to every project by
  host policy (`policy.toml [environment] implicit`), not by projects.
* Projects without a descriptor or host selection keep the legacy image
  (`localhost/devpod:latest`, built by `dev rebuild`) exactly as before.
* `mounts = "project"` in `projects.toml` gives a project only its own
  checkout and build directory (and `/mnt/data` with `data_drive = true`).

* `storage = "protected"` also moves its checkout off the drives, out of
  reach of projects that mount both drives whole; `data_paths` mounts only
  chosen directories of `/mnt/data`.

Everyday dotfiles workflow: `GUIDE.md`. Details: `ARCHITECTURE.md` (trust boundaries, profile definitions, image
identity and reuse, the descriptor schema, approvals, mounts, developing the
dotfiles safely, storage, recovery, adoption). Examples: `examples/`.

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
| `~/.local/state/dev-podman/builds/` | environment image build logs | host only |
| `~/.local/share/containers/` | Podman images (legacy `localhost/devpod`, profile `localhost/devpod-{env,layer,builder}`), containers, per-project home volumes (`devpod-<id>-home`: Claude login, Neovim plugins, Cargo and npm caches) | Podman |
| `/mnt/code/workspaces/<path below ~/Code>` | independent checkouts | container-writable |
| `/mnt/code/build/<id>/` | build outputs (`target` links point here) | container-writable, disposable |
| `/mnt/data/` | datasets, app state, databases, imports and exports | container-writable |

Nothing under `$HOME` is mounted into any container, except a live
project's own directory (below). Containers see only the two drives
(read/write at the same paths), or with `mounts = "project"` only their
checkout and build directory, plus their own home volume and in-memory
`/tmp`.

## Live workspaces

By default a project gets an independent checkout: a copy, checkpointed,
reviewed with `dev diff`/`dev review`, and the original is never touched.
A live project instead works in the original directory itself, so there is
one set of files:

```toml
[projects.myproj]
mounts = "project"       # required
workspace = "live"       # default "copy"; fixed when the project is registered
live_git = "readonly"    # default; "readwrite" also lets the container commit
```

Add the entry first, then register with its alias: `dev --yes init --root
~/Code/myproj --alias myproj` (or `dev init --alias myproj` in the
directory). The mode is fixed at registration, like `storage`: an existing
copy project cannot be switched in place.

* The directory is mounted read/write at its own path; the build directory
  (`/mnt/code/build/<id>`, or protected storage) stays separate, so host and
  container builds do not share `target`. Image, profiles, network, home
  volume, Git identity and GitHub credential work as for any project.
* `live_git = "readonly"` (default) mounts the repository's top-level `.git`
  read-only over it: the container can read history, diff and blame, but
  cannot commit, stage, fetch, switch branches, or change config and hooks.
  Commit on the host. `"readwrite"` lets the container (and Claude in it)
  commit; a change of `live_git` applies after `dev stop`.
* There are no checkpoints, and `dev review`, `diff`, `export`, `backup`,
  `restore` and `reinit` refuse: the original's Git history is the record.
  A deletion inside is a deletion in your working tree.
* Every file in the directory is visible inside, untracked ones included
  (`import_untracked` does not apply). Refused: `$HOME` or a directory
  containing it, anything overlapping `~/.config`, `~/.ssh` and the other
  protected locations, the launcher's files, the drives, and repositories
  whose `.git` is a file (linked work trees).

What it gives up: the copy exists so that nothing the container writes runs
on the host before you look at it. In a live directory it does: build
scripts and `build.rs`, `justfile`, `.envrc`, tests, a nested repository
planted in a subdirectory (your prompt runs `git status` there), and hooks
when the repository's `core.hooksPath` points into the work tree. With
`live_git = "readwrite"`, also `.git/config` (`core.fsmonitor` runs on every
`git status`) and `.git/hooks`. Use live projects for work you drive or
supervise; keep copy projects for unattended agents and for anything whose
files the host runs with privileges (the dotfiles repository).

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
per-session relays described below. There is no SSH inside; GitHub works
over HTTPS for projects with a GitHub credential (next section), which
needs only `github.com` (already allowed). Git LFS is not used by any
project; it would also need `github-cloud.githubusercontent.com` and
`media.githubusercontent.com`.

## Git identity and GitHub

Optional, per project, in the machine-local `projects.toml` (host policy; a
`.devpod.toml` can set none of it). Example:
`examples/projects.toml.example`.

```toml
[git.identities.work]
name = "Work Name"
email = "work@example.com"

[github.credentials.work]
reference = "op://Vault/github-work-devpod/token"  # 1Password reference, never a token
owners = ["work-account"]          # offered only for github.com/work-account/* (or "account/repo")
ssh_aliases = ["github-work"]      # host SSH aliases to rewrite (github.com forms always are)
lifetime = "12h"                   # 5m .. 7d
auto_login = true                  # load at the start of an interactive session

[projects.myproj]
git_identity = "work"
github_credential = "work"
```

Identity and credential are independent: a project may have either, both or
neither. Both apply after `dev stop` and a fresh start the first time (they
add a mount and environment to the container); later identity changes apply
at the next session.

### Identity

Git's global configuration in every container is the launcher-written,
read-only `/run/devpod/git/config` (`GIT_CONFIG_GLOBAL`). It includes the
home volume's own `~/.gitconfig` and `~/.config/git/config` first (your
container settings stay there and stay editable), then sets
`user.useConfigOnly = true` and the project identity. Precedence, highest
first:

1. `GIT_AUTHOR_*` / `GIT_COMMITTER_*` in a command's environment (the
   launcher never sets them);
2. a repository-local `user.name`/`user.email` (an explicit override);
3. the project identity (host policy), which also covers nested
   repositories, submodules, new and temporary repositories;
4. nothing: commits are refused ("Author identity unknown") instead of
   guessing or inheriting the host identity.

The host identity is no longer passed into containers. Homes seeded by
earlier launchers may still contain it in `~/.config/git/config`; the project
identity overrides it (a project without one still uses it, as before).
`git config --global` cannot write (read-only); edit
`~/.config/git/config` instead. Inside, `devpod-git status` lists every
repository's effective identity and where it comes from; on the host,
`dev github status` and `dev doctor` show it.

### GitHub credentials

* `dev github login PROJECT` (or the start of an interactive session when
  `auto_login` is on) resolves the reference on the host with the 1Password
  CLI (one prompt in your terminal; the same resolver as `dev --llm`) and
  writes the token to the stdin of `git-credential-devpod` in the running
  container, which stores it in Git's own `git credential-cache` daemon:
  memory only, socket on `/tmp`, for `lifetime`.
* Git reaches it through `git-credential-devpod`, configured at Git's
  command scope (`GIT_CONFIG_COUNT`, container environment), after resetting
  the helper list: repository configuration cannot add another helper. It
  answers only for `https` + `github.com` exactly (no other host, port,
  scheme or user name) + a repository path under `owners`. With
  `useHttpPath`, anything without a path gets nothing (fail closed).
* `url.https://github.com/.insteadOf` rewrites `git@github.com:`,
  `ssh://git@github.com/` and each `ssh_aliases` form
  (`git@github-work:`, `ssh://git@github-work/`) to HTTPS. Other hosts are
  not rewritten. Remotes, `.gitmodules`, `Cargo.toml` and `Cargo.lock` keep
  their canonical SSH URLs, so the host keeps using SSH.
* `CARGO_NET_GIT_FETCH_WITH_CLI=true` makes Cargo use Git (and so the
  rewriting and the helper) for Git dependencies; `GIT_TERMINAL_PROMPT=0`
  turns a missing credential into an error instead of a prompt.
* `dev github logout PROJECT` clears it at once. Stopping the container
  (the last session ending) clears it too.

Lifecycle:

| Event | Effect |
|---|---|
| container start | nothing loaded; an interactive session with `auto_login` loads it (one 1Password prompt) |
| more sessions | share the container's one cache; a logout affects all |
| lifetime ends | the daemon forgets it; Git fails with "credential not loaded"; `dev github login` |
| container stops or is recreated | gone (memory only) |
| launcher crash | the container keeps running and keeps it until its lifetime or a stop |
| token rotated in 1Password | `dev github logout`, then `dev github login` (or restart) |
| token revoked on GitHub | GitHub refuses it at once; `dev github logout` to drop the stale copy |
| authentication fails (401/403) | Git reports it; the cached value is kept (Git's erase requests are ignored); fix the token, then logout/login |
| 1Password prompt cancelled or failing | a warning; the session starts normally without GitHub |
| offline (`dev --offline`) | no automatic login; local work unaffected |

Local editing, tests and commits never depend on the credential.

Adding the remotes a seeded checkout lacks (the import does not carry
remotes): `dev github remotes PROJECT` (inside a running container) adds
`origin` to the root from the original checkout's `remote.origin.url` and to
each submodule from its `.gitmodules` URL. Existing remotes are never
changed. `dev reinit` starts a new checkout without remotes again.

### Creating a credential

1. Sign in to GitHub as the account that owns the repositories (a
   fine-grained token can only reach repositories of its resource owner: that
   user, or an organisation it belongs to). Settings -> Developer settings ->
   Personal access tokens -> Fine-grained tokens -> Generate new token
   (`https://github.com/settings/personal-access-tokens/new`).
2. Name it after the machine and project set (`devpod-<machine>-<set>`), set
   an expiration (90 days is a reasonable default), resource owner = that
   account, Repository access = "Only select repositories" (every
   repository the project fetches or pushes: the main one, each private
   submodule at any depth, each private Cargo Git dependency) or "All
   repositories" of that owner if the set changes often.
3. Repository permissions: Contents: Read and write (clone, fetch, push,
   submodules, Cargo). Metadata: Read-only is added automatically. Add
   Workflows: Read and write only if you push changes to
   `.github/workflows/`. Nothing else (no Administration, Secrets, Actions,
   Pull requests, account permissions) for Git work.
4. Save it in 1Password without it passing through a terminal or chat: in
   the 1Password app, New Item -> API Credential (or Password), title without
   spaces (for example `github-work-devpod`), paste the token into the
   credential field, and note the field name. Copy the reference
   (right-click the field -> Copy Secret Reference), for example
   `op://Private/github-work-devpod/credential`.
5. Put the reference in `projects.toml` (`[github.credentials.NAME]`), then
   `dev github status PROJECT` and, in a session, `dev github login PROJECT`
   and a read-only check inside: `git ls-remote origin`.

Which repositories does a project need? Every URL under `github.com` (in any
form) in the root's remote, all `.gitmodules` files (recursively) and all
`Cargo.toml` Git dependencies:
`git submodule foreach --quiet --recursive 'git remote get-url origin'` plus
`grep -rho 'git = "[^"]*"' --include=Cargo.toml .`; a new submodule or
dependency from another repository means adding it to the token (GitHub:
edit the token's repository list). Errors:

* `403` "Write access to repository not granted", even on `ls-remote` or
  `fetch`: the token works but lacks Contents permission for that
  repository (fine-grained tokens default to "No access"; only Metadata is
  added automatically). Edit the token: Contents: Read and write. Editing
  does not change the token's value; retry at once.
* "Repository not found": the repository is not in the token's list, or
  the token's resource owner is another account.
* `401` / "Authentication failed": no valid token was sent (expired,
  revoked, or the 1Password field holds something else).

Rotation: create the new token (same permissions), replace the value in the
same 1Password item, revoke the old one on GitHub, then
`dev github logout PROJECT && dev github login PROJECT`. GitHub mails a
reminder before expiry; an expired token fails with "Authentication failed".

### Trust boundary

* The token is never in arguments, environment variables, files, image
  layers or build arguments, labels, `podman inspect`, launcher output,
  checkpoints or the home volume; the 1Password socket and vault are never
  exposed (`github-e2e.py` checks these with canary tokens).
* Anything running as the container user while the credential is loaded can
  use it, or read it from the cache (the helper and the owner filter only
  decide what Git offers to which URL). The fine-grained token's repository
  selection and permissions are the real boundary: give it only the
  repositories the project needs, Contents read/write and nothing else.
* Being able to push does not authorise an agent to push; the container's
  Claude instructions say so (`image/dev-podman/claude/CONTAINER.md`), but
  they are instructions, not enforcement.
* `github.com` was already allowed by the proxy, which only tunnels TLS
  (`CONNECT github.com:443`); it never sees headers, and its log holds host
  names only.

Emergency: revoke the token on GitHub (Settings -> Developer settings ->
Fine-grained tokens), `dev github logout PROJECT`, and remove
`github_credential` from `projects.toml` (applies at the next start).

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

Profile environments: versions are pinned in `profiles/*/Containerfile` and
`builders/rust/Containerfile`; edit them in the dotfiles source,
`chezmoi apply ~/.config/dev-podman`, then `dev image build PROJECT` (or let
the next session build it). Only the changed profile's layer and the ones
after it are rebuilt, in the environments that contain it.

Legacy image: versions are pinned in `image/Containerfile` (Neovim, Node,
Rust toolchain, Trunk, wasm-bindgen versions, just, wasi-sdk, Playwright,
Claude Code, the ACP agent, Gemini CLI); `dev rebuild` builds it. While
both exist, change a version in both places:
`scripts/tests/dev-podman/profiles-unit.py` fails when they differ. A project that
pins another Rust toolchain needs it in `RUST_EXTRA_TOOLCHAINS` (the
toolchain directory is read-only at runtime). The Neovim configuration is
copied from `~/.config/nvim` at build time; `dev rebuild` refreshes it (the
container keeps its previous copy as `~/.config/nvim.prev`).
`/opt/dev-podman/versions.txt` in the container lists what an image holds.
Image builds have ordinary network access; the runtime proxy policy is
separate and unchanged by them.

Running containers keep their image until the next start. Switching a
project with work in progress: `dev status` (sessions attached, last
checkpoint), close the sessions, `dev backup` (a fresh checkpoint), then
`dev stop` and start again. The checkout, its Git metadata, the build
directory and the home volume are not part of the image and carry over
unchanged. If the new image misbehaves, roll back (see "Rollback") and the
same checkout opens with the previous image.

The dotfiles source has a verified version of this procedure,
`scripts/tests/dev-podman/project-switch.py` (not deployed; run it from the
source tree):

```sh
# while a session is still open: records the running container's mounts,
# limits and isolation settings as the reference for the new container
scripts/tests/dev-podman/project-switch.py myproj snapshot /tmp/myproj-pre.json
# close every session (`dev status myproj`: sessions attached: 0), then
scripts/tests/dev-podman/project-switch.py myproj switch /tmp/myproj-pre.json
```

`switch` refuses while sessions are attached. It records the project's
state (HEAD, refs, index, uncommitted, untracked and ignored paths, stash,
submodules, build directory size, home-volume caches, Claude login
present), checkpoints, stops, starts on the current image, and fails if any
of that changed or if the new container's mounts, memory limit, capabilities,
network or labels differ from the snapshot. It then validates the
environment inside (login shell, toolchains, lxml, fonts, the three browser
engines, CodeCompanion, `dev doctor`). Extra per-project checks go in the
machine-local `~/.config/dev-podman/switch-checks/<alias>.sh`.

Switching to a profile environment: set `DEVPOD_SWITCH_EXPECT_IMAGE` to the
tag `dev image myproj` names. Switching from both drives to
`mounts = "project"` at the same time is an intended mount change; declare
it, and the new mounts must then be *exactly* the home volume, the checkout,
the build directory and the declared data paths, all read/write (every other
container setting is still compared):

```sh
DEVPOD_SWITCH_EXPECT_IMAGE=localhost/devpod-env:<id> DEVPOD_SWITCH_EXPECT_SCOPE=project \
DEVPOD_SWITCH_EXPECT_DATA=/mnt/data/datasets \
  scripts/tests/dev-podman/project-switch.py myproj switch /tmp/myproj-pre.json
```

### Login shells

`/etc/profile.d/zz-dev-podman.sh` (`image/dev-podman/profile.sh`) is POSIX
and only sets `CARGO_HOME` and `PATH`; it is what `sh -lc` (dash; Trunk
hooks run this way) reads. Debian's `/etc/profile` replaces `PATH`, so this
file restores the image's tool directories (Node, Cargo, Trunk,
wasm-bindgen; the build writes the image's `PATH` into it) after
`~/.cargo/bin` and `~/.local/bin`. The prompt, aliases and Bash completion
are in `/opt/dev-podman/bashrc`, read from `/etc/bash.bashrc` by interactive
Bash only; the prompt marker reaches Debian's `~/.bashrc` through
`debian_chroot` (`(devpod:myproj)`). The `DEVPOD_*` variables are container
environment variables, so every process sees them, whatever the shell.

### Browsers (Playwright)

The image carries the Chromium, Firefox and WebKit builds of each version in
`PLAYWRIGHT_VERSIONS` in `/opt/ms-playwright` (read-only, shared by all
projects), installed at image build together with the system libraries from
Playwright's own table for this Debian release (`install --with-deps`).
`PLAYWRIGHT_BROWSERS_PATH=/opt/ms-playwright` is set for every process, so
recipes that use a per-project download directory only when the variable is
unset get the image's browsers. A project's `@playwright/test` and other
packages stay in its own `package.json` and lockfile (`npm ci` works through
the proxy); the runtime proxy does not allow Playwright's download host.
Firefox runs with `MOZ_ASSUME_USER_NS=0`: in a rootless container its
sandbox can create a user namespace but not chroot inside it, which crashes
its content processes; with the variable it keeps its seccomp sandbox
without the namespace layer. Chromium runs without its own sandbox
(Playwright's default); the container is the boundary.

Upgrade: add the new version to `PLAYWRIGHT_VERSIONS` (browser directories
are named by revision, so versions coexist), `dev rebuild`, update the
project's lockfile, and drop the old version at a later rebuild. A project
whose Playwright version is not in the list fails with "Executable doesn't
exist" naming the missing revision.

### Fonts and Python modules

Browsers and other fontconfig users see the fonts in the image only (the
host's fonts are not mounted). Besides what Playwright's dependency table
installs (Liberation, Noto Color Emoji, ...), the image has
`fonts-noto-core`, so "Noto Sans" and the other core Noto families resolve
as on a desktop host; without it fontconfig substitutes DejaVu Sans and
screenshot comparisons made on the host fail. DejaVu (`fonts-dejavu-core`,
`fonts-dejavu-mono`) is installed explicitly: Noto alone satisfies
fontconfig's dependency, and without DejaVu the default monospace font would
change. The generic families then resolve as on a Debian desktop with both
installed: `sans-serif` Noto Sans, `serif` Noto Serif, `monospace` DejaVu
Sans Mono. Check with `fc-match 'Noto Sans'` and `fc-match monospace`.

`fonts-noto-extra` adds the intermediate weights (Thin to Black, plus the
condensed widths). `fonts-noto-core` has only Regular and Bold, and the CSS
font-matching rules draw weight 600 with Bold and 500 with Regular, so text
set at `font-weight: 500` or `600` in `system-ui`/`sans-serif` looks
heavier or lighter than on a desktop that has the full family. Small
differences pass a screenshot tolerance; narrow elements do not. It adds
about 350 MB to the image.

Fonts a page needs for identical rendering everywhere are better shipped by
the project as web fonts; the image's set only makes the container match a
typical Debian desktop. To see which installed faces a page actually uses,
Chromium's DevTools protocol reports them per element
(`CSS.getPlatformFontsForNode`).

Python tools run with the system interpreter (`/usr/bin/python3`, often as
`python3 -I`, which ignores user site-packages), so their modules come from
Debian packages in the image: `python3-lxml` for SVG processing. Add others
to the same `apt-get install` line; a project that needs many should use
its own virtual environment (`python3-venv` is installed).

### wasm-bindgen

The CLI must equal the `wasm-bindgen` crate in a workspace's `Cargo.lock`,
and workspaces differ, so no version is installed globally.
`wasm-bindgen`, `wasm-bindgen-test-runner` and `wasm2es6js` run the version
the nearest `Cargo.lock` above the current directory requires
(`DEVPOD_WASM_BINDGEN_VERSION` overrides). The image keeps the versions in
`WASM_BINDGEN_VERSIONS` side by side under `/opt/wasm-bindgen/`; another one
is built reproducibly into the project's home volume with
`devpod-wasm-bindgen install [VERSION]` (`cargo install --locked` from
crates.io through the proxy). `devpod-wasm-bindgen list` shows what is
installed and what the current directory needs. A missing version exits
with status 127, and Trunk then downloads its own copy.

### wasi-sdk

wasi-sdk (`WASI_SDK_VERSION`) is unpacked into `/opt/wasi-sdk` from the
WebAssembly/wasi-sdk GitHub release and verified against `WASI_SDK_SHA256`.
The release publishes no checksum file or signed attestation; the pinned
value was checked against GitHub's own asset digest and an independent
download. `WASI_SDK_PATH=/opt/wasi-sdk` and
`WASI_SYSROOT=/opt/wasi-sdk/share/wasi-sysroot` are set for every process.
To upgrade, change the version, tag and checksum together: take the
checksum from the release's asset digest (GitHub API or `gh release view`)
and confirm it against a download.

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
