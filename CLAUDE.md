# Dotfiles repository (chezmoi source)

This directory is a chezmoi source tree pushed to a public GitHub remote.
Treat everything committed here as published.

## Layout

* `dot_*`, `executable_*`, `private_*` names follow chezmoi source-state attributes; the target is `~/<name without prefixes>`.
* `.chezmoiignore` lists source entries that are never deployed (`README.md`, `CLAUDE.md`, `scripts`, `ansible/**`, ...). Patterns match target paths.
* `scripts/` and `ansible/` are run manually; they are not deployed by chezmoi.
* Entry points: `bootstrap.sh` (fresh machine, once) and `dotfiles-sync` (`dot_local/bin/`, any time: pull, `chezmoi init`, `chezmoi apply`, `ansible/run.sh`). Do not run them without being asked; they change `$HOME` and the system.
* `dot_config/nvim/ai/codecompanion/*.md` are the shared assistant rule files; `dot_claude/CLAUDE.md` imports `global.md` from its deployed location.
* `dot_claude/settings.json` and `dot_claude/hooks/` hold Claude Code's secret-access guards.
* `dot_config/private_dev-podman/` and `dot_local/lib/private_dev-podman/` are the rootless Podman `dev` launcher; read `dot_config/private_dev-podman/ARCHITECTURE.md` and `docs/dev-podman/decisions.md` before changing them. Tests: `scripts/tests/dev-podman/` (`profiles-unit.py` needs no containers; set `DEVPOD_TEST_SOURCE=1` to run the older suites against this source tree instead of the deployed launcher).

## Rules for the dev-podman launcher

* Keep the launcher generic. No project names, paths, dataset origins or application checks in its code, profiles or doctor; tooling goes in a reviewed catalog profile, application checks in the project (for example `just doctor`), machine specifics in machine-local host policy (`projects.toml`, `allow.local.txt`).
* Project descriptors (`.devpod.toml`) stay a closed selection from the catalog. Never add fields that carry commands, packages, URLs, images, paths, mounts, network, environment, credentials, limits or privileges; those are host policy.
* Anything read from a checkout, a home volume or the drives is untrusted. Do not parse it on the host except as size-limited bytes opened without following symlinks; do Git and tree work in the isolated helper.
* Do not change existing projects' behaviour silently (mounts, image, network): new behaviour is opt-in host policy. Never touch `localhost/devpod:recovery-*` images, the legacy `localhost/devpod` repository or running containers from tests.
* Tests use isolated config, state, drive directories, image repositories and proxies (`srcenv.py`, `testnet.py`); never the real registry, the shared `devpod-proxy` or a real project's container.
* Project Git identities and GitHub credentials are host policy (`projects.toml`, `devpod/gitcfg.py`). A credential reaches a container only as a 1Password-resolved value on a helper's stdin, into Git's in-memory credential cache; never put tokens in files, environment variables, arguments, images, labels or logs. Test with canary tokens (`github-e2e.py`), never real ones.
* In this repository, never check out, render (`chezmoi diff`/`apply`/`archive`) or run hooks or scripts from unreviewed sandbox commits on the host; review raw diffs first (`dev review`).

## Rules for this repository

* Follow the protected-secret-store rules in `global.md` without exception.
* Never `chezmoi add` anything under secret paths (`~/.ssh`, `~/.gnupg`, 1Password, keyrings, browser profiles, history files, credential files).
* Secrets stay in 1Password and are referenced by `op://` URIs at runtime; never commit a resolved value.
* Do not add new LAN IP addresses, hostnames, serial numbers, or personal details. Prefer `$HOME`, `~`, or chezmoi templates (`{{ .chezmoi.homeDir }}`) over hard-coded home paths in new content.
* Do not run `chezmoi apply` without explicit target paths, and only when asked; it overwrites files in `$HOME`.
* Preview with `chezmoi diff <target>` before applying. After editing a deployed file directly, use `chezmoi re-add <target>` only when asked.
* Do not commit or push unless asked. Existing uncommitted changes are user work.
