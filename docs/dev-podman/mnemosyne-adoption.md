# Mnemosyne: decoupling inventory and adoption plan

The generic launcher no longer needs to know anything about Mnemosyne. This
lists what Mnemosyne-specific knowledge existed in the dotfiles, where each
item belongs, and how Mnemosyne can move to profiles when the user decides.
Nothing in the Mnemosyne checkout or its container was changed.

## Inventory

| Item (dotfiles location) | Class | Now / belongs |
|---|---|---|
| wasi-sdk 32 (`image/Containerfile`) | generic capability | profile `wasm` |
| wasm-bindgen 0.2.129-131 + dispatcher | generic capability | profile `wasm` (dispatcher stays in the overlay) |
| Trunk | generic capability | profile `web` |
| Playwright 1.66.1 browsers, `MOZ_ASSUME_USER_NS=0` | generic capability | profile `browsers` |
| python3-lxml | reusable dependency | profile `python-xml` |
| fonts-noto-core/-extra (SemiBold 600), explicit DejaVu | reusable typography capability | profile `fonts` |
| build-essential, cmake, clang, -dev libraries | reusable dependency | profile `native` |
| `dev doctor` checks for wasi-sdk, browsers, trunk, wasm-bindgen (`devpod/cli.py`) | application coupling | removed; doctor runs the checks of the profiles the container actually has |
| `dev doctor` check of `ssd.jpl.nasa.gov` | application coupling | removed; doctor probes the first machine-approved origin in `network/allow.local.txt`, if any |
| tool list in `image/dev-podman/claude/CONTAINER.md` | coupling | now describes tools per profile and points at `environment.json` |
| astronomy dataset origins in `network/allow.txt` | host policy (global) | unchanged, to avoid breaking the running project; candidate to move to `allow.local.txt` (user decision; there is no per-project network policy) |
| `~/.config/dev-podman/switch-checks/mnemosyne.sh` (machine-local) | application checks | already outside the repository; belongs in Mnemosyne as `just doctor`-style recipes |
| `scripts/tests/dev-podman/fontprobe.py` | integration evidence (generic tool) | stays (it probes any font stack) |
| `scripts/tests/dev-podman/project-switch.py` | generic procedure with evidence | stays; its project-specific checks are already external |
| `docs/mnemosyne-font-dependencies.md` | application documentation | should move to Mnemosyne's docs (copy there; history is not rewritten) |
| gallery screenshot baselines, Armillary tests | application | already in Mnemosyne |
| memory limit 31 GiB ("auto"), dataset paths, drive identities | machine policy | machine-local (`policy.toml` default, `projects.toml`, `drives.toml`) |

## To move into Mnemosyne later (suggested, not done)

1. `docs/mnemosyne-font-dependencies.md` (its font findings for M1e).
2. A `just doctor` recipe with the checks of `switch-checks/mnemosyne.sh`
   (UnoCSS pre-build hook via `sh -lc`, swisseph-sys for wasm32 with
   `/opt/wasi-sdk`) and a gallery run
   (`cd crates/web-ui/browser-tests && npx playwright test --update-snapshots=none`).
3. The descriptor below, at the repository root.

## Proposed descriptor

`dot_config/private_dev-podman/examples/mnemosyne.devpod.toml`:

```toml
version = 1

[environment]
profiles = ["rust", "wasm", "web", "browsers", "fonts", "python-xml", "native"]
```

With the implicit editor it resolves to `base, node, native, rust, wasm,
web, fonts, browsers, python-xml, editor`, the set equivalent to the legacy
image.

## Equivalence evidence (2026-12-31)

* Legacy image `0cc1896bd476` and profile environment
  `localhost/devpod-env:d8c77419e4c50f74` (the full set, built from the
  catalog): identical Debian package sets (624 packages, same versions);
  identical tool versions in `versions.txt` (rustc, cargo, rust-analyzer,
  wasm32 target, wasi-sdk, wasm-bindgen 0.2.129-131, Trunk, Node, npm,
  Neovim, Claude Code, ACP agent, Gemini CLI, Playwright revisions
  chromium-1260/firefox-1589/webkit-2413, just, watchexec, tree-sitter, lxml,
  Noto core/extra); sizes 6.11 GB and 6.12 GB.
* Gallery browser suite (copy of `crates/web-ui/browser-tests` and the built
  `design-gallery/dist`, offline disposable container of the profile
  environment, `--update-snapshots=none`, baselines unchanged and
  hash-checked before and after): **100 passed** (Firefox and Chromium),
  32.3 s (also 100/100 on an earlier build of the same set).
* Every profile check passes in both images (`profiles-e2e.py`).
* Not run: Mnemosyne's full Rust test suite, the Armillary tests, the
  swisseph-sys wasm32 build and the UnoCSS hook in the profile environment
  (they need the live checkout or its build directory; run them with the
  switch procedure below).

## What Mnemosyne uses on the drives (investigated 2027-01-01, read-only)

| Path | Evidence | Inside the container |
|---|---|---|
| its checkout `/mnt/code/workspaces/github/<owner>/mnemosyne_rs` | registry | read/write (unchanged) |
| its build dir `/mnt/code/build/mnemosyne_rs-f8e72d4e` (54 GiB) | `DEVPOD_BUILD_DIR`; `target` links | read/write (unchanged) |
| `/mnt/data/datasets` (64 GiB) | all 19 `datasets/*` symlinks, 560 source references | **read/write** (downloads, regeneration, updates) |
| `/mnt/data/staefcraeft-eval` | default output of `crates/staefcraeft/scripts/eval/m17.sh` (`STAEFCRAEFT_EVAL_OUT`) | only for that workflow: add it to `data_paths`, or set the variable to a folder under the build dir |
| `/mnt/data/soma-work` | scratch paths in two soma script docstrings | optional |
| `/mnt/data/build` (77 GiB) | `scripts/build-storage.toml`: the *host* build root, listed in `host_build_roots`, which container cleanup refuses | no |
| `/mnt/data/staefcraeft-heldout` (mode 700) | held-out evaluation data that "only the owner may read" | **no**: today it is readable from the container (same uid); narrowing fixes that |
| `sc_*`, `*_target`, `backups`, `resources`, consolidation backups | docs and handoffs only | no (historical) |
| `SteamLibrary`, `wikidata*`, `staefcraeft-run.sh`, `code`, `tmp*`, `scratch` | no references | no (unrelated) |

Network: the origins it needs are in the global `network/allow.txt`
(crates, npm, GitHub, JPL/NASA, USNO, ESA, CDS, MPC, IERS); nothing changes.
Toolchain: Rust 1.100.0 + wasm32, wasi-sdk 32, wasm-bindgen 0.2.129-131,
Trunk 0.21.14, Node 24.24.0 (UnoCSS via npm), Playwright 1.66.1, Noto
core + extra, python3-lxml: exactly the catalog's pins. Memory: the policy
default (half of RAM, 31 GiB here) unless set in `projects.toml`.

## Status: switched (2027-01-01)

Mnemosyne runs in the profile environment with `mounts = "project"` and
`data_paths = ["/mnt/data/datasets"]` (the entry in step 1 below, in the
machine-local `projects.toml`). Switched with the procedure below; results:

* `project-switch.py switch`, with the intended scope declared: project
  state unchanged (HEAD, every ref, index, uncommitted and untracked
  content, ignored paths, stash, recursive submodules, `target` link, build
  directory, dependency caches, Claude login present); every container
  setting except the declared mounts unchanged (memory and swap, pids,
  capabilities, read-only root, no-new-privileges, network, labels); mounts
  exactly the checkout, the build directory, `/mnt/data/datasets` and the
  home volume, all read/write. All validation checks passed, including the
  machine-local switch checks (UnoCSS hook via `sh -lc`, swisseph-sys for
  wasm32 with `/opt/wasi-sdk`), the three browser engines rendering Noto
  Sans, CodeCompanion and `dev doctor`.
* Images: the profile environment has the legacy image's Debian packages at
  the same versions, the same global npm packages, Rust toolchain, targets
  and environment variables; only the `versions.txt` layout and the
  `devpod-nvim-test` link differ.
* In the container: `just datasets-check`, `datasets-status` (all 19 links
  valid, the mapped identities included), `datasets-verify`,
  `datasets-verify-full` (recorded SHA-256s match; datasets without a
  record are skipped by the tool), `build-space`, and the cheap checks
  `build-storage-check`, `fmt-check`, `check`, `web-ui-check`, `check-web`,
  `ephem-check` pass. A temporary probe directory below
  `/mnt/data/datasets` was written and removed. The dataset origins answer
  through the proxy; other sites and direct connections are refused.
* No longer visible inside: the rest of `/mnt/code` and `/mnt/data`
  (including `/mnt/data/build`, `backups`, `staefcraeft-heldout`,
  `staefcraeft-eval`, `soma-work`), other projects, the host home, the
  launcher and its configuration, sockets and agents.

Features affected by the narrower mounts (application code unchanged):

* `crates/staefcraeft/scripts/eval/m17.sh` writes to
  `/mnt/data/staefcraeft-eval` by default. In the container, set
  `STAEFCRAEFT_EVAL_OUT` to a directory below `$DEVPOD_BUILD_DIR` (managed,
  writable), or add the path to `data_paths` if results must live there.
* Two soma script docstrings suggest `/mnt/data/soma-work` as scratch; any
  directory under `$DEVPOD_BUILD_DIR/tmp` serves.
* The `/mnt/data/build` mentions are host-side fallbacks (used only when
  `DEVPOD_BUILD_DIR` is unset) and the host build root that container
  cleanup refuses; nothing inside needs them.
* Historical symlinks in some dataset test fixtures point into the host
  home; they were already dangling inside the container before the switch.

## Switching Mnemosyne (procedure, as used)

No checkout, build directory, home volume or dataset moves: the registry
record keeps its paths (drive storage), only the image and the mounts change.

1. Host policy, `~/.config/dev-podman/projects.toml`:

   ```toml
   [projects.mnemosyne]
   profiles = ["rust", "wasm", "web", "browsers", "fonts", "python-xml", "native"]
   mounts = "project"                      # its checkout and build dir, no longer all of /mnt/code
   data_paths = ["/mnt/data/datasets"]     # add "/mnt/data/staefcraeft-eval" if m17 runs need it
   ```

   (Or, instead of `profiles`, commit `examples/mnemosyne.devpod.toml` as
   `.devpod.toml` in Mnemosyne and approve it.) Without `mounts = "project"`
   it keeps both drives; that step can come later and separately.
2. Check before touching anything: `dev requirements mnemosyne` (profiles),
   `dev status mnemosyne` (mounts line), `dev image build mnemosyne`
   (reuses `localhost/devpod-env` layers; minutes at most).
3. With a session open:
   `scripts/tests/dev-podman/project-switch.py mnemosyne snapshot FILE`;
   close every session; then
   `DEVPOD_SWITCH_EXPECT_IMAGE=<tag from dev image mnemosyne> DEVPOD_SWITCH_EXPECT_SCOPE=project DEVPOD_SWITCH_EXPECT_DATA=/mnt/data/datasets scripts/tests/dev-podman/project-switch.py mnemosyne switch FILE`.
   The declared scope makes the new mounts an exact expectation (checkout,
   build dir, data paths, home volume) instead of a difference.
4. In the container: `just verify`-style checks, the gallery
   (`just web-ui-browser-tests`), a dataset update that writes below
   `/mnt/data/datasets`, and the machine-local switch checks.

Rollback (checked: the recovery tag and `localhost/devpod:latest` are still
`0cc1896bd476`; the checkout, build directory and home volume are shared by
both images and were not changed): remove the `[projects.mnemosyne]` entry (and a descriptor, if
added), `dev requirements reset mnemosyne`, close the sessions,
`dev stop mnemosyne`; the next start uses `localhost/devpod:latest` and both
drives again. If that tag ever moves:
`podman tag localhost/devpod:recovery-mnemosyne-0cc1896bd476 localhost/devpod:latest`.
