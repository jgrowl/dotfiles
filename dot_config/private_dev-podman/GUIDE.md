# Everyday guide: developing the dotfiles in a sandbox

Short and practical. Design and security detail: `ARCHITECTURE.md`;
all commands: `README.md`.

## Which copy is authoritative

| Stage | Location | Who writes it | Trusted? |
|---|---|---|---|
| Sandbox checkout | `~/.local/share/dev-podman/protected/workspaces/_other/<id>` (inside: `$DEVPOD_WORKSPACE`) | you and agents, in the container | no: proposals |
| Checkpoints, exports | `~/.local/state/dev-podman/{backups,exports}/<id>/` | the launcher | the store is; contents are proposals |
| Review branch | `review/dotfiles-<stamp>` in `~/.local/share/chezmoi` | `dev review` | no, until you have read it |
| Original repository | `~/.local/share/chezmoi` (`main`) | you, on the host | **yes**: the source of truth |
| Deployed files | `~/.local/bin/dev`, `~/.local/lib/dev-podman`, `~/.config/dev-podman`, `~/.config/nvim`, ... | `chezmoi apply TARGET` | yes: what actually runs |

The sandbox never sees the original, the deployed launcher, its
configuration or `~/.config/nvim`; its Neovim uses the image's copy of the
*deployed* configuration. Nothing you edit in the sandbox runs on the host
until you adopt and apply it.

## Normal commands

| What | Command (on the host) |
|---|---|
| Neovim in the sandbox | `dev dotfiles` |
| Neovim with LLM keys (1Password prompt on the host) | `dev --llm dotfiles` (`--llm=claude,openai`: choose) |
| Claude Code in the sandbox | `dev claude dotfiles` |
| A shell | `dev shell dotfiles` |
| One command | `dev run dotfiles -- scripts/tests/sandbox-checks.sh` |
| Status (checkout, mounts, environment, checkpoints) | `dev status dotfiles` |
| Changes since import | `dev diff dotfiles` (`--stat` for a summary) |
| Checkpoint now | `dev backup dotfiles` |
| Stop the container (checkpoints first) | `dev stop dotfiles` |
| Health | `dev doctor dotfiles` |

Inside the sandbox everything is ordinary: edit, `git commit`, run
`scripts/tests/sandbox-checks.sh` (render every template into a temporary
home, syntax, ShellCheck, luacheck, JSON/TOML/YAML) and the Neovim suites
under `scripts/tests/`. Test a changed Neovim configuration with
`devpod-nvim-test dot_config/nvim` (temporary state, no credentials). Render
chezmoi only into temporary directories (`--source . --destination
$(mktemp -d) --config scripts/tests/sandbox-data.toml`). No approval is
needed for any of this.

## Adopting changes (host, explicit)

```sh
dev review dotfiles                # checkpoint, export, fetch into review/dotfiles-<stamp>
```

It prints the revisions, the incoming commits, the changed files, the
changes that deserve attention (Git hooks, chezmoi templates and scripts,
build/agent configuration, launcher and security sources, new executables
and symlinks), what was not transferred (uncommitted work, untracked files
left out at import) and whether the original has moved on. Then:

```sh
cd ~/.local/share/chezmoi
B=review/dotfiles-<stamp>                                  # as printed
git -c core.hooksPath=/dev/null log --stat main..$B        # what comes in
git -c core.hooksPath=/dev/null diff --no-ext-diff --no-textconv main $B
                                                           # read it all (nothing runs)
git -c core.hooksPath=/dev/null merge --ff-only $B         # adopt (or: git branch -D $B)
chezmoi diff --no-pager --recursive ~/.config/nvim         # rendered change (--recursive: chezmoi 2.75
                                                           # prints nothing for a directory without it)
chezmoi apply ~/.config/nvim                               # apply only what you reviewed
git branch -d $B
```

Rules: read the raw diff before anything from the branch runs; never
`git checkout` the review branch in the original (its hooks path is work-tree
relative); `chezmoi diff`/`apply` run templates, so only after the read;
apply explicit targets, never a blanket `chezmoi apply`. Host-side test
suites on a proposal: after reading it, in a throwaway work tree
(`git -c core.hooksPath=/dev/null worktree add --detach /tmp/review $B`).

Bring the sandbox up to date after adopting (or after your own host
commits): `dev reinit dotfiles`. It keeps checkpoints, the container home
(plugins, Claude login) and caches, and refuses or asks when the sandbox has
work the original lacks.

## Updating the trusted environment

Launcher, profiles or the Neovim configuration changed and were adopted:

```sh
chezmoi diff --no-pager --recursive ~/.local/lib/dev-podman ~/.local/bin/dev ~/.config/dev-podman
chezmoi apply ~/.local/lib/dev-podman ~/.local/bin/dev ~/.config/dev-podman   # launcher + catalog
chezmoi apply ~/.config/nvim                                                  # editor config (host)
dev image build dotfiles          # rebuild what changed (or let the next start do it)
dev stop dotfiles                 # the running container keeps its image until then
```

A `.devpod.toml` change that adds a profile waits for you:
`dev requirements dotfiles` explains it, `dev requirements approve dotfiles`
approves it (the dotfiles host entry selects its profiles itself, so a
descriptor there is ignored).

## Credentials

* The sandbox has no host credentials, SSH or GPG agents, sockets or
  1Password. `dev --llm` resolves keys on the host (one `op` prompt in your
  terminal) and passes them to that Neovim only.
* Claude Code's own login lives in the project's container home:
  `dev claude dotfiles`, then `/login` once (browser on the host).
* Git in the sandbox commits with your name and e-mail; there are no
  remotes and no push. Publishing happens on the host.

## Recovery

| Problem | Do |
|---|---|
| Unwanted sandbox change | `git` in the sandbox, or `dev restore dotfiles --checkpoint N ~/restore-x` (`dev backup --list dotfiles`) |
| Sandbox checkout damaged | `dev reinit dotfiles` (fresh copy of the original; the old one stays in a checkpoint) |
| Adopted a bad change | `git -C ~/.local/share/chezmoi reset --hard ORIG_HEAD` (before other commits) or `git revert`, then `chezmoi apply` the same targets |
| Container home broken | `dev reinit dotfiles --full` (also resets plugins and Claude login) |
| New image misbehaves | `dev images` shows the previous one; restore the old definitions, `chezmoi apply ~/.config/dev-podman`, `dev stop dotfiles` |

## Common problems

* "requirement changes need approval": a descriptor asks for more; see
  `dev requirements PROJECT`.
* "the environment changed since this container started": `dev stop`, start.
* A tool is missing: it belongs to a profile the project does not have
  (`dev profiles`); add it in the project's host entry or descriptor.
* A site is refused (proxy 403): `dev net allow DOMAIN` on the host.
* Plugins reinstall or Mason downloads on first start: expected, through the
  proxy, once per container home.
* Glimmer's `code_nav` says "Lua auto-attach is restricted to trusted Lua
  trees": its trust list names the host path
  `~/.local/share/chezmoi/dot_config/nvim`, and the sandbox checkout lives
  elsewhere. Expected; `scripts/tests/glimmer-nav-live` fails S2/S3 there
  for this reason, and passes on the host.
* The firefox-devtools MCP server is not started in the sandbox (it needs the
  host browser); `scripts/tests/glimmer-rules` reports that one check
  ("config still has default MCP servers") there, and passes on the host.

## Other projects (examples)

A Rust project (`~/Code/github/me/toolkit`):

```sh
printf 'version = 1\n[environment]\nprofiles = ["rust"]\n' > ~/Code/github/me/toolkit/.devpod.toml
cat >> ~/.config/dev-podman/projects.toml <<'EOF'
[projects.toolkit]
mounts = "project"              # its checkout and build dir only
EOF
cd ~/Code/github/me/toolkit && dev --yes init --alias toolkit
dev requirements approve toolkit   # the descriptor's rust (+ native)
dev toolkit
```

A Rust/Leptos web app with browser tests (`~/Code/github/me/tiles`):

```toml
# ~/Code/github/me/tiles/.devpod.toml
version = 1

[environment]
profiles = ["web", "browsers", "fonts"]    # web implies rust, wasm, node
```

```sh
printf '[projects.tiles]\nmounts = "project"\n' >> ~/.config/dev-podman/projects.toml
cd ~/Code/github/me/tiles && dev --yes init --alias tiles && dev requirements approve tiles && dev tiles
```

Both reuse the layers they share with other projects; `dev image PROJECT`
shows what is shared.
