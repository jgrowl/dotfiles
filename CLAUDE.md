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

## Rules for this repository

* Follow the protected-secret-store rules in `global.md` without exception.
* Never `chezmoi add` anything under secret paths (`~/.ssh`, `~/.gnupg`, 1Password, keyrings, browser profiles, history files, credential files).
* Secrets stay in 1Password and are referenced by `op://` URIs at runtime; never commit a resolved value.
* Do not add new LAN IP addresses, hostnames, serial numbers, or personal details. Prefer `$HOME`, `~`, or chezmoi templates (`{{ .chezmoi.homeDir }}`) over hard-coded home paths in new content.
* Do not run `chezmoi apply` without explicit target paths, and only when asked; it overwrites files in `$HOME`.
* Preview with `chezmoi diff <target>` before applying. After editing a deployed file directly, use `chezmoi re-add <target>` only when asked.
* Do not commit or push unless asked. Existing uncommitted changes are user work.
