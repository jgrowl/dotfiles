# dev-podman architecture: profiles, descriptors, approvals

This describes how development environments are composed and selected,
where the trust boundaries are, and how to extend and operate the system.
Day-to-day commands are in `README.md`; the decisions behind the design are
in the dotfiles repository, `docs/dev-podman/decisions.md`.

## Trust boundaries

```
 host (trusted)                                        sandbox (untrusted)
 ┌─────────────────────────────────────────────┐       ┌──────────────────────────┐
 │ ~/.local/bin/dev, ~/.local/lib/dev-podman   │       │ project container        │
 │ ~/.config/dev-podman/  policy, catalog,     │ build │  image: env for the      │
 │   image/, builders/, network/, registry/,   │──────▶│  effective profiles      │
 │   projects.toml (host policy)               │       │  checkout (RW)           │
 │ ~/.local/state/dev-podman/ checkpoints,     │       │  build dir (RW)          │
 │   exports, build logs, locks                │       │  /mnt/data (if allowed)  │
 │ originals (~/Code, ~/.local/share/chezmoi)  │       │  home volume (RW)        │
 └───────────────▲─────────────────────────────┘       └────────────┬─────────────┘
                 │ reads .devpod.toml (bytes only, no symlinks, ≤16 KiB)  │
                 └────────────────────────────────────────────────────────┘
```

* Everything in a checkout, its home volume and the drives can be written by
  an agent. The host reads from there only through the isolated helper
  (Git and file trees) or, for the descriptor, as a size-limited byte string
  opened without following symlinks and parsed as data.
* Nothing under `$HOME` is mounted into a project container. The launcher,
  its configuration, the registry, approvals, checkpoints and the originals
  are invisible inside. The one exception is opt-in host policy: a live
  project (`workspace = "live"`, decision D14) mounts its own original
  directory, which is then as untrusted as a checkout.
* Image builds use only trusted files from `~/.config/dev-podman` and a
  filtered copy of the deployed `~/.config/nvim`; a project cannot add build
  steps, packages, URLs or files. Builds have ordinary network access (as
  `dev rebuild` always had); the runtime proxy is a separate boundary.
* Project containers' egress goes only through the allowlisting proxy. No
  profile, descriptor or approval changes mounts, network, credentials,
  capabilities or limits.
* The one host-state mount: each container sees its own launcher-written
  Git configuration read-only at `/run/devpod/git` (identity, owner list,
  URL rewrites; never a secret).
* GitHub credentials (optional, per project, host policy) are resolved on
  the host and handed to the running container's memory (Git's
  credential-cache). This is a deliberate exception to "no credentials
  inside" (decision D13): while loaded, anything running as the container
  user can use that token, so its fine-grained scope on GitHub is the
  boundary. README.md, "Git identity and GitHub".

## Three responsibilities

| | Owner | Where | Decides |
|---|---|---|---|
| Trusted environment | dotfiles (chezmoi) | `~/.local/{bin,lib}`, `~/.config/dev-podman/{policy.toml,profiles,builders,image,proxy,network/allow.txt}` | launcher, catalog, builds, editor/LLM integration, enforcement |
| Project requirements | the project | `.devpod.toml` in the checkout | which catalog profiles (and catalog-listed versions) it needs |
| Host policy | this machine | `~/.config/dev-podman/{projects.toml,drives.toml,network/allow.local.txt,llm.local.toml,registry/}` | approved projects, mounts, data access, network origins, credentials, memory, permitted profiles, approvals |

Precedence when a container starts:

1. `base` is always present.
2. Host defaults: `policy.toml [environment] implicit` (the editor), unless
   the project's `projects.toml` entry sets its own `implicit`.
3. Project profiles: `projects.toml profiles` if set (the descriptor is then
   ignored), otherwise the checkout's `.devpod.toml`.
4. Ceilings: `policy.toml [environment] permitted` and `projects.toml
   permitted`. A profile beyond them (directly or as a dependency) rejects
   the descriptor; an approval cannot exceed them.
5. A project with none of these and no recorded approval is a *legacy*
   project and keeps `container.image` (the monolithic image).

## Profiles

A profile is `profiles/<name>/` with `profile.toml` and a `Containerfile`
fragment. `profiles/catalog.toml` pins the Debian base image, the supported
architecture and one global `order`.

| Profile | Requires | Contents |
|---|---|---|
| base | - | Debian 13 slim (pinned), shell tools, Git, Python 3, rg, fd, jq, just, watchexec, user `dev` |
| node | base | Node.js + npm (official build, checksum) |
| native | base | build-essential, pkg-config, CMake, clang/lld, gdb, common -dev libraries |
| rust | native | rustup toolchain (from the rust builder), rustfmt, Clippy, rust-analyzer, rust-src |
| wasm | rust | wasm32 target, wasi-sdk, wasm-bindgen CLIs + per-Cargo.lock dispatcher |
| web | node, wasm | Trunk |
| fonts | base | Noto core + extra weights, DejaVu kept as monospace default |
| browsers | node | Playwright Chromium/Firefox/WebKit + system libraries (version selectable from the catalog list) |
| python-xml | base | python3-lxml |
| dotfiles | base | chezmoi (same release as the host), shellcheck, zsh, luacheck |
| editor | node | Neovim, the deployed Neovim config, Claude Code, claude-agent-acp, Gemini CLI, tree-sitter CLI, gcc/make, lazygit |

`dev profiles`, `dev profiles show NAME` and `dev profiles check [NAME...]`
list, explain and test them.

Why these boundaries: the editor's agent CLIs are npm packages (so editor
needs node, and web reuses the same node layer); plugin builds need a C
compiler and make (editor installs just those, native adds the rest); Rust
crates routinely need the C toolchain (decision D9); Trunk is useless
without wasm; fonts and browsers are independent (Playwright installs its
own fallback fonts; desktop-equivalent rendering needs `fonts`).

### profile.toml

```toml
description = "One line: what it is for"       # required
requires = ["node"]                             # other profiles
conflicts = []                                  # profiles it cannot be combined with
builders = ["rust"]                             # builder images its fragment uses
components = ["human-readable list of what is installed"]

[versions]                 # name = shell command; recorded in /opt/dev-podman/versions.txt
node = "node --version"

[[checks]]                 # run by `dev profiles check` and `dev doctor PROJECT`
name = "node runs"
run = "node -e 'process.exit(0)'"

[variant]                  # optional: one selectable version
arg = "PLAYWRIGHT_VERSIONS"   # build argument of the fragment
default = "1.66.1"
allowed = ["1.66.1"]          # a descriptor may choose only from this list
```

Unknown keys, unknown dependencies, cycles, an `order` that lists a profile
before what it requires, and fragments whose last stage is not
`FROM ${DEVPOD_PARENT}` are rejected when the catalog loads.

### Containerfile fragments

```Dockerfile
ARG DEVPOD_PARENT                 # the previous layer (base: the pinned Debian image)
ARG DEVPOD_BUILDER_RUST           # only if builders = ["rust"]
FROM ${DEVPOD_BUILDER_RUST} AS build
RUN cargo install --locked --root /opt/tools trunk --version 0.21.14
FROM ${DEVPOD_PARENT}
COPY --from=build /opt/tools/bin/trunk /opt/tools/bin/trunk
```

Rules: pin every download by version and checksum; install as root (the
overlay switches to `dev`); remove apt lists; prefer apt packages, which
compose because apt skips what an earlier layer installed; add to
`/opt/...` paths already on the image `PATH` (set once in base); never put
credentials or machine details in a fragment. Builders
(`builders/<name>/Containerfile`) are build-only images: the rust builder
holds the pinned toolchain that both compiles tools and is shipped by the
`rust` profile.

### Adding a profile

1. Create `profiles/NAME/{profile.toml,Containerfile}` in the dotfiles
   source; insert NAME into `order` after everything it requires. Put it
   late if it changes often, early if it is large and stable.
2. `scripts/tests/dev-podman/profiles-unit.py` (catalog validation,
   resolution, identities).
3. Deploy the config (`chezmoi apply ~/.config/dev-podman`), then
   `dev image build --profiles NAME` and `dev profiles check NAME`.
4. Projects ask for it in `.devpod.toml`; each project's first use needs
   approval.

### Testing a changed profile

`dev image build --profiles A,B` builds any set without a project;
`dev profiles check A --image TAG` runs checks against any image. A changed
definition gets a new identity, so the old images stay until pruned and
running containers are unaffected. From the source tree without deploying:
install it into a scratch directory as `scripts/tests/dev-podman/srcenv.py`
does, and run that copy's `dev`.

## Images

```
debian (pinned) ─ base ─ node ─ native ─ rust ─ wasm ─ web ─ fonts ─ browsers ─ python-xml ─ editor ─ overlay = env
                       │              └─ rust ─────────────────────────────────────────────── editor ─ overlay
                       └─ dotfiles ─ editor ─ overlay
```

* Resolution is deterministic: requested names plus their dependencies,
  sorted by the catalog order. Each layer image is tagged
  `<repository>-layer:<id>`, id = hash of (format, architecture, parent id,
  profile name, digest of the profile directory, builder ids, selected
  version). The environment is `<repository>-env:<id>` over the last
  layer, the overlay files, the Neovim config digest (editor only) and the
  version script. Same requirements, same tag; sets with a common prefix
  share those layers as identical storage.
* The overlay (`image/overlay.Containerfile`) adds `/opt/dev-podman` (helper,
  entrypoint, session wrapper, Lua overlay, Claude settings), the Neovim
  config when the editor is present, `/opt/dev-podman/environment.json`
  and `versions.txt`, and sets `USER dev`.
* Builds run per identity under a lock (`state/locks/image-<id>.lock`) into a
  temporary tag `<repository>-build:<id>-…` that is renamed to the identity
  tag only after success. A concurrent request waits and then reuses the
  result; a failed or killed build publishes nothing and changes no existing
  image. Logs: `~/.local/state/dev-podman/builds/`.
* Only requested sets are built. A missing environment is built when a
  session starts (`environment.auto_build`), or with `dev image build`.
* The isolated helper uses `base` + overlay (decision D10): built on demand
  in seconds when the base layer exists; else the legacy image if present.

Inspect: `dev image [PROJECT]` (image, profiles, versions, whether a
rebuild is needed and why, which projects share it or its layers, whether
the running container uses it), `dev images` (all environment, layer and
builder images, users; `--usage` measures shared and unique storage),
`dev requirements [PROJECT]`.

## Project descriptor (`.devpod.toml`, schema 1)

```toml
version = 1

[environment]
profiles = ["rust", "browsers"]
versions = { browsers = "1.66.1" }    # optional; catalog-listed values only
```

That is the whole schema. The file must be a regular file at the checkout
root, at most 16 KiB, UTF-8; symlinks (the file or any directory on the
way), FIFOs and directories are refused. Unknown fields are errors, with a
specific explanation for host-policy fields (mounts, network, proxy, env,
build, image, packages, commands, hooks, include, credentials, memory,
capabilities, privileged, ports). Every problem is reported at once.
`dev requirements --file PATH` validates a file.

Examples: `examples/*.devpod.toml` (dotfiles, Rust, Rust/Leptos web,
browser testing, and proposals for Mnemosyne and Tesserae).

## Approval

* The registry record (host only) keeps the approved set, the approved
  versions and a short history. It is a ceiling: removing a profile needs
  no approval and re-adding it later needs none either.
* At each container start the launcher compares normalized effective
  requirements with it, never file bytes. Formatting, comments, order and
  removals start normally. Anything effective but not approved or trusted
  (a new profile, one implied by a new dependency, one introduced by a
  changed catalog, a different version) is *pending*: it is explained, and
  the container starts without it and without what needs it.
* Approval happens only at a host terminal: the prompt shown when a session
  starts interactively (default No), or `dev requirements approve PROJECT`
  (a terminal, or `--yes` typed by the user). `dev run` and other
  non-interactive starts never approve.
* An invalid descriptor (forbidden field, schema change, unknown profile,
  symlink, beyond a ceiling) is rejected as a whole and the approved
  requirements are used; so is a deleted descriptor.
  `dev requirements reset PROJECT` forgets the approvals (back to legacy if
  nothing else selects profiles).
* First import: the descriptor in the original is what the checkout starts
  with; it is pending until approved like any other change. After import,
  the checkout's copy is read (the agent can propose changes there); the
  registry's approval is authoritative.
* A running container is never changed. `dev`, `dev status` and `dev image`
  say when the next start will differ.

## Mounts (host policy)

`projects.toml` per project: `mounts = "drives"` (default, unchanged: both
drives whole) or `mounts = "project"`: only the checkout and the build
directory (read/write, same paths), plus `/mnt/data` with
`data_drive = true`, or only chosen directories below it with
`data_paths = ["/mnt/data/datasets"]` (read/write, same paths). For project
mounts the launcher opens every path component below the storage root
without following symlinks before starting, and afterwards compares device
and inode of each mount inside the container with what it checked, removing
the container on any difference.

Projects in `drives` mode can still read and change a project-mounted
checkout on `/mnt/code`. `storage = "protected"` (decision D11) puts the
checkout and build directory under `[storage] protected_root`
(`~/.local/share/dev-podman/protected`, 0700, off the drives), which no
container mounts whole: isolation in both directions. It is fixed at init
(registry `storage_root`).

`workspace = "live"` (with `mounts = "project"`, fixed at init; decision
D14) mounts the original directory instead of a checkout, at its own path,
checked from `/` down without symlinks and by identity after start like the
other binds. With `live_git = "readonly"` (default) its top-level `.git` is
a read-only bind over it, verified read-only in the container's mountinfo
before any session runs. Live projects have no baseline or checkpoints;
`review`, `diff`, `export`, `backup`, `restore` and `reinit` refuse them.
The host treats a live directory like a checkout: the descriptor is read
beneath `/` as bytes without following symlinks, and the launcher parses
nothing else in it. README.md, "Live workspaces", lists what the host may
run from it.

## Developing the dotfiles safely

The chezmoi source is an ordinary project: `dev --yes init --root
~/.local/share/chezmoi --alias dotfiles`, with the host entry in
`examples/projects.toml.example` (profile `dotfiles`, project mounts,
protected storage, no untracked files). Everyday use: `GUIDE.md`. Its checkout is a copy; edits there change nothing on the
host: the launcher, its configuration, the image definitions, the guards in
`~/.claude`, the network policy, `~/.config/nvim` and the shell startup
files are the deployed ones, and the sandbox cannot see them. Its Neovim
runs with the image's copy of the *deployed* configuration.

Implicit execution paths, and how they are treated:

| Path | Inside the dotfiles sandbox | On the host |
|---|---|---|
| chezmoi templates (`output`, `.chezmoi.toml.tmpl` runs `scripts/detect-hardware.sh`) | render only into `mktemp -d` (`--source`, `--destination`, `--config`, `--cache`, `--persistent-state`) | never before the raw review |
| Git hooks (`core.hooksPath=.githooks`, work-tree relative) | seeded checkouts have no hooks config; a hook the agent enables runs only in the sandbox | `dev review` fetches with hooks disabled and never checks out; checking out the review branch in the original would arm its hooks |
| Neovim `exrc`, project `.nvim.lua` | off (Neovim default; the config does not enable it) | unchanged |
| Claude project settings (`.claude/settings.json`, `.mcp.json`, `CLAUDE.md`) | affect only the sandbox agent | take effect for host sessions only after merge |
| shell startup files (`dot_zshrc`, ...) | never sourced (chezmoi names); the image carries the host's deployed zsh configuration, copied into the home volume at start | only after `chezmoi apply` |
| language servers (lua_ls reads `.luarc.json`) | configuration only | - |
| testing a changed Neovim config | `devpod-nvim-test dot_config/nvim` (temporary state, no credentials) | - |

### Review and deployment

1. Edit the checkout (`dev dotfiles`, `dev claude dotfiles`).
2. Run the sandbox checks there (`scripts/tests/sandbox-checks.sh`).
3. Commit there.
4. `dev review dotfiles`: checkpoint, export, and fetch the checkout's branch
   into the original as a new `review/dotfiles-<stamp>` branch (no checkout,
   hooks/fsmonitor/maintenance disabled, objects checked). It lists the
   commits and changed files, and flags hooks, templates, scripts, launcher
   and guard sources, executables and symlinks first.
5. Raw review: `git -C ~/.local/share/chezmoi -c core.hooksPath=/dev/null
   diff --no-ext-diff main...review/dotfiles-<stamp>`.
6. Host integration tests, only after 5, from a throwaway work tree:
   `git -C ~/.local/share/chezmoi -c core.hooksPath=/dev/null worktree add
   --detach /tmp/review-dotfiles review/dotfiles-<stamp>`, then the suites
   under `/tmp/review-dotfiles/scripts/tests/`.
7. Rendered changes: `chezmoi --source /tmp/review-dotfiles diff --recursive TARGET...`
   (executes templates; hence after 5; chezmoi 2.75 shows nothing for a
   directory target without `--recursive`).
8. Apply: `git -C ~/.local/share/chezmoi merge --ff-only review/dotfiles-<stamp>`,
   then `chezmoi apply TARGET...` for the reviewed targets. Launcher or
   image changes need `dev image build`/`dev rebuild` afterwards; running
   containers keep their image until stopped.
9. Commit/push as separately decided. Remove the work tree
   (`git worktree remove /tmp/review-dotfiles`) and the branch.

Rollback: before merging, `git branch -D review/...` discards the proposal
(nothing else changed). After merging, `git -C ~/.local/share/chezmoi reset
--hard ORIG_HEAD` (or revert the commits) and `chezmoi apply` the same
targets; images built from the change can be left to `dev images prune`;
a container started on them switches back after `dev stop`.

## Host and sandbox operations

Host only: `dev` itself, `chezmoi apply`, image builds, approvals, network
and host policy, `dev review`, merges, pushes, 1Password. Sandbox: editing,
building, testing, committing in the checkout, rendering chezmoi into
temporary directories, `devpod-nvim-test`.

## Storage and lifecycle

* `dev images --usage` measures per-image shared and unique storage
  (`podman system df -v`). Checkpoints: `dev backup --list`. Build
  directories: `du -sh /mnt/code/build/*`.
* `dev images prune [--dry-run]` removes only launcher-owned environment,
  layer, builder and temporary images that no container uses, that are not
  the current or previous image of a registered project or the helper, not
  a layer or builder of those, and not tagged `recovery-*`, together with
  their own untagged build-cache steps. It never touches the legacy
  `localhost/devpod` repository, the proxy, other images or other build
  cache, and never runs a system-wide prune.
* Every project records its current and previous environment
  (`images` in the registry record), so one rollback step always survives a
  prune.

## Recovering an earlier environment

* Legacy image: `podman tag localhost/devpod:<stamp> localhost/devpod:latest`
  (recovery tags: `localhost/devpod:recovery-*`), `dev stop`, start.
* Profile environment: the previous image stays until pruned. To pin a
  project back, restore the earlier definitions (Git) and `chezmoi apply
  ~/.config/dev-podman`; the same inputs give the same identity, so the old
  image is reused without building. `dev stop` and start.
* Back to the legacy image for one project: remove its descriptor and
  host selection and `dev requirements reset PROJECT`.

## Adopting profiles in an existing project

1. Write the descriptor from `examples/`, or a `projects.toml` `profiles`
   entry (host-side, no approval). Keep the project's own checks (for
   example `just doctor`) in the project; `dev doctor PROJECT` runs only the
   profiles' checks.
2. `dev requirements PROJECT` shows what it resolves to; `dev image build
   PROJECT` builds it while the old container keeps running.
3. Close the sessions, `dev stop PROJECT`, start: approve when asked.
4. If anything is missing, `dev requirements reset PROJECT` and remove the
   descriptor to return to the legacy image.
