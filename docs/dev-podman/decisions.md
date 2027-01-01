# dev-podman architectural decisions

Short records of decisions that shape the launcher. Newest last. Each states
the decision, the reason, and what it rules out. The user guide is
`dot_config/private_dev-podman/README.md`; the architecture is
`dot_config/private_dev-podman/ARCHITECTURE.md`.

## D1. Three configuration responsibilities (2026-12-31)

**Decision.** Configuration has three owners, and nothing crosses between
them:

1. *Trusted development environment* (dotfiles, installed on the host): the
   launcher, image build definitions, the profile catalog, the editor and
   LLM integration, dependency resolution, image caching, checkpoints,
   diagnostics and all enforcement.
2. *Project requirements* (the project's `.devpod.toml`): which catalog
   profiles it needs, optional versions from the catalog's allowed list,
   and the descriptor schema version. Nothing else.
3. *Host policy* (machine-local, `~/.config/dev-podman/`): approved
   projects and sources, permitted profiles, mounts, network origins,
   credentials, memory, image build permission, storage, checkpoints.

**Reason.** An agent can edit its checkout, so anything read from a
checkout is untrusted input. Keeping requirements to a selection from a
reviewed catalog means a project can ask for tools but can never change
how it is sandboxed.

**Rules out.** Project-provided commands, packages, URLs, mounts, network
rules, environment variables, resource limits, capabilities or hooks.

**Precedence.** `base` is always present. Host defaults
(`policy.toml [environment] implicit`, normally `editor`) are added unless
the project's host entry sets `implicit`. The project's profiles come from
the host entry (`projects.toml profiles`) if it sets them, otherwise from
the descriptor. Host `permitted` lists are a ceiling nothing can exceed.
Host-side selections are trusted and need no approval; descriptor
selections need approval before they take effect.

## D2. Profiles are an ordered chain of trusted Containerfile fragments (2026-12-31)

**Decision.** A profile is a directory in the catalog with `profile.toml`
(purpose, dependencies, components, version probes, checks) and a
`Containerfile` fragment whose final stage is `FROM ${DEVPOD_PARENT}`. The
catalog defines one global order consistent with the dependencies. A
resolved profile set is built as a chain in that order, one image per
step, each tagged by a content identity; a final overlay step adds the
launcher's in-image files and (with `editor`) the Neovim configuration.

**Reason.** apt, rustup and npm installs on top of a fixed parent are
reproducible, and the global order means any two sets share their common
prefix as identical image layers, so identical requirements reuse one
image and related ones share most of it. Only requested sets are built.
Arbitrary fragment ordering is never attempted. Big, stable content
(Debian base, Node, C toolchain, Rust) comes first; the editor, whose agent
CLIs change most often, comes last, so updating Claude Code rebuilds only
the editor layer of each environment, not the multi-GB layers below it.
This avoids the duplicated toolchain layers measured in the baseline.

**Identity.** `layer id = sha256(format, architecture, parent id, profile
name, digest of the profile directory, builder ids, selected version)`;
`env id = sha256(last layer id, overlay digest, Neovim config digest when
the editor is present)`. Rust-built tools come from a separate builder
image (toolchain only) so that a tool version change affects only the
profile that ships it.

**Rules out.** A generic package manager, per-project Containerfiles, and
prebuilding every combination.

## D3. Descriptor schema 1 is a closed, validated selection (2026-12-31)

**Decision.** `.devpod.toml` at the checkout root, at most 16 KiB, UTF-8
TOML, regular file, opened without following symlinks at any path
component. Allowed keys: `version = 1`, `[environment] profiles = [...]`,
`[environment] versions = { profile = "value" }` where the value must be in
that profile's catalog list. Any other key is an error. The descriptor is
parsed by the host launcher (pure-Python TOML, no code execution); its
strings only ever select catalog entries.

**Reason.** Reject rather than ignore, so a descriptor that asks for more
than the schema allows is visible instead of silently half-applied.

## D4. Approval is a per-project ceiling of approved profiles in the host registry (2026-12-31)

**Decision.** The registry record (host only, never mounted) holds the set
of profiles and versions the user approved for the project. At container
start the launcher resolves the effective requirements and compares
normalized sets, not file bytes: formatting, comments, order and removals
need no approval; any effective profile or version not in the approved set
(whether requested directly, implied by a dependency, or introduced by a
changed catalog) needs explicit approval at a host terminal (`dev
requirements approve`, or the prompt when a session starts on a terminal).
Without approval the container starts with the approved subset and a
warning. An invalid or missing descriptor never changes what is approved;
the launcher uses the approved set and reports the problem. A running
container is never changed; new requirements apply at the next start.

**Reason.** Fewer prompts for harmless edits, no silent expansion, and
nothing an agent can write that grants approval.

## D5. Existing projects keep the legacy image until switched (2026-12-31)

**Decision.** A project with no descriptor, no host profile selection and no
approved environment uses `container.image` (the monolithic
`localhost/devpod:latest`) exactly as before. `dev rebuild` still builds
that image from `image/Containerfile`. A test checks that the legacy
Containerfile and the profile catalog pin the same versions. The legacy
path is removed only when the user has switched every project.

**Reason.** Mnemosyne must stay operational and unchanged during this
work.

## D6. Narrow mounts are host policy; the default stays both drives (2026-12-31)

**Decision.** `projects.toml` may set `mounts = "project"`: the container
gets only its checkout and build directory (read/write, same paths), plus
`/mnt/data` only with `data_drive = true`. Before the container starts,
both paths must be directories reached without symlinks below the verified
drive; after it starts, the launcher compares the device and inode of each
mount inside the container with the directory it checked, and removes the
container on a mismatch, before any session runs. The default (`mounts =
"drives"`) is unchanged.

**Reason.** Another project's container can modify `/mnt/code`, including
replacing path components with symlinks between the check and the mount;
the post-start identity check closes that race. Projects in the default
mode can still read and modify a narrowly mounted project's checkout on
`/mnt/code`; that is reported, not changed.

## D7. Dotfiles are an ordinary registered project; review happens on refs, raw first (2026-12-31)

**Decision.** The chezmoi source is registered with `dev init --root
~/.local/share/chezmoi`. Its host entry selects the `dotfiles` profile,
project-only mounts and `import_untracked = false`. Proposed commits come
back with `dev review`, which fetches the checkout's branch from a fresh
export bundle into a new `review/<name>-<stamp>` branch of the original
with hooks, fsmonitor and auto-maintenance disabled and object checking on,
never checking it out. Raw `git diff` review precedes any step that runs
repository code on the host (tests, `chezmoi diff`, `chezmoi apply`).

**Reason.** The repository's hooks path is work-tree relative and its
templates execute commands, so checkout or rendering of unreviewed content
is host code execution.

## D8. Image lifecycle prunes only what the launcher owns and nothing uses (2026-12-31)

**Decision.** `dev images prune` considers only the launcher's own
repositories (`<prefix>-env`, `-layer`, `-builder`, `-build`). It keeps
images used by any container, the current and previous image of every
registered project, the layers and builders those depend on, and anything
tagged `recovery-*`; it never touches the legacy repository, the proxy, or
untagged build cache, and never runs a system-wide prune. Temporary build
tags are removed when their build fails or was interrupted.

## D9. `rust` requires `native` (2026-12-31)

**Decision.** The Rust profile depends on the C toolchain profile.

**Reason.** Linking needs `cc`; common crates need `pkg-config` and OpenSSL
headers (`openssl-sys`), CMake and a C compiler (`aws-lc-rs`, the default
rustls provider), or libclang (`bindgen`). A Rust environment without them
fails on ordinary dependency trees.

## D10. The isolated helper runs from the base environment image (2026-12-31)

**Decision.** Helper containers (seeding, checkpoints, restore) use the
smallest environment, `base` plus the overlay. If only its overlay step is
missing it is built (seconds). If its base layer is missing, the legacy image
is used when present, so a session's exit checkpoint never waits for an
image build; imports that depend on this launcher's helper features (an
import policy such as `import_untracked = false`) build the base environment
instead, and the host rejects an inventory that breaks the policy in any
case.

**Reason.** The helper needs only Python and Git; it should not depend on
a 6 GB image that not every machine will keep.

## D11. Protected storage for projects that must be unreachable from whole-drive containers (2027-01-01)

**Decision.** `projects.toml` may set `storage = "protected"` (with
`mounts = "project"`): the project's checkout and build directory are
created under `policy.toml [storage] protected_root`
(`~/.local/share/dev-podman/protected`, mode 0700, on `/home`, off both
drives) instead of `/mnt/code`. The root is recorded in the registry at
init (`storage_root`) and is fixed for the project's life. Only the helper
mounts the root itself; the project's container gets its two directories.
The launcher refuses a root that is reached through a symlink, is
accessible by other users, lies on a drive, or overlaps its configuration,
state or Podman's storage, and refuses imports from inside it.

**Reason.** Existing projects mount both drives whole (Mnemosyne does), so
any checkout on a drive is readable and writable from them. Narrow mounts
alone protect other projects *from* the narrowly mounted one, not the other
way round. Moving the checkout off the drives gives isolation in both
directions without changing any existing project.

**Rules out.** Relocating existing projects automatically; changing the
storage of a registered project in place (use a new registration).

## D12. Narrow data mounts (2027-01-01)

**Decision.** `projects.toml data_paths = ["/mnt/data/..."]` (with
`mounts = "project"`, instead of `data_drive`) mounts just those
directories read/write at their own paths, with the same symlink check
before and identity check after start as the checkout.

**Reason.** A project that needs its datasets read/write does not need the
rest of the data drive (other projects' data, private evaluation data,
programs the host runs).

## D13. Project Git identities and GitHub credentials inside containers (2027-01-01)

**Decision.** The owner changed the earlier policy (no authenticated GitHub
access in containers). Host policy in `projects.toml` now assigns each
project an optional Git identity and an optional GitHub credential:

* Identity: a launcher-written, read-only file is Git's global
  configuration in the container (`GIT_CONFIG_GLOBAL`); it includes the
  home's own Git files, then sets the identity and `user.useConfigOnly`.
  The host identity is no longer copied into containers.
* Credential: a 1Password reference to a fine-grained personal access
  token, resolved on the host with the existing resolver and written to the
  stdin of a small helper that stores it in Git's `credential-cache` daemon
  in the container (memory, lifetime-limited, gone at stop). Git reaches it
  only through that helper, configured at Git's command scope, which answers
  only for `https://github.com/` and the credential's owners. SSH URLs
  (`github.com` and configured host aliases) are rewritten to HTTPS with
  `insteadOf`; Cargo uses the Git CLI.

**Alternatives.** A dedicated SSH key with an agent socket per container
(needs direct SSH egress or an SSH-over-proxy path, a new socket exposure,
and keys are not repository-scoped like fine-grained tokens); a
`credential-store` file (plaintext on the home volume and in checkpoints);
the token in an environment variable (visible to every process and in
`podman inspect`/exec metadata); a launcher-side credential server (more
code and a host service for no gain over Git's own cache).

**Consequences.** Ordinary `fetch`/`pull`/`push`, recursive submodules and
Cargo Git dependencies work inside. A loaded token is usable by anything
running as the container user; the token's repository selection and
permissions limit the damage, and pushing remains an owner decision for
agents (CONTAINER.md), not something the launcher can enforce. `dev review`
stays for unpublished and sensitive changes.

## D14. Live workspaces (2027-01-01)

**Decision.** `projects.toml` may set `workspace = "live"` (with
`mounts = "project"`): the project's registered workspace is its original
directory, mounted read/write at the same path, instead of an independent
checkout. It is fixed at init (registry `live`), like `storage`.
`live_git = "readonly"` (default) binds the top-level `.git` read-only over
it, verified in the container before any session; `"readwrite"` leaves it
writable. Nothing is copied, checkpointed or reviewed: `review`, `diff`,
`export`, `backup`, `restore` and `reinit` refuse live projects. The build
directory stays separate. Sources that are or contain `$HOME` or a protected
home location, overlap the launcher's files or lie on a drive, and
repositories whose `.git` is not a directory, are refused.

**Reason.** The owner wants to work on some projects without maintaining a
second copy, while keeping the copy model for locked-down work (Mnemosyne,
the dotfiles).

**Consequences.** The container's writes reach the host unreviewed; the
host runs them when it builds, tests, opens a shell in or commits the
directory. A read-only `.git` removes the silent paths through Git's own
configuration and hooks (`core.fsmonitor` runs on every prompt's `git
status`), but not work-tree-relative hooks paths, nested repositories a
container creates, build scripts or `.envrc`. Live mode is for work the
owner drives or supervises; copy mode stays the default, and the only mode
that keeps unattended agents' changes away from the host until reviewed.

**Rules out.** Switching a registered project between modes in place
(register anew); per-session live/copy selection (each mode needs its own
container and mounts); live sources on the drives (whole-drive containers
could change them).

