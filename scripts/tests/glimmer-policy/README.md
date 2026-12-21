# Glimmer approval policy tests

Regression tests for the Glimmer-only CodeCompanion tool approval policy in
`dot_config/nvim/lua/config/glimmer_tools.lua` (wired up in
`dot_config/nvim/lua/plugins/codecompanion.lua`). This directory is under
`scripts/`, which `.chezmoiignore` excludes, so it is versioned but never
deployed.

## Run

    scripts/tests/glimmer-policy/run.sh          # from the chezmoi source dir
    scripts/tests/glimmer-policy/run.sh --keep   # keep workspaces and reports

No model requests are made and nothing outside a temporary directory changes.
The exit status is non-zero on any failure. With `--keep`, `policy.txt` and
`config.txt` in the printed directory list every check and the reason for
each "ask"; `navigation.txt` holds the navigation suite output.

## What it checks

1. **Upgrade tripwires.** The installed CodeCompanion source still has the
   behaviour the policy depends on: per-call `require_approval_before`
   functions receiving `(tool, tools)`, `run_command` executing through `sh -c`,
   `grep_search` returning only `path:line`, zero-based `read_file` ranges, the
   `ChatAdapter` event on adapter switches, per-chat approval reset, and the
   diff-review skip rule for edits.
2. **Policy suite** (`policy_test.lua`, the chezmoi *source* module under
   `nvim --clean`): the original 109 allow/ask checks plus content-exposure
   cases, in three throwaway git workspaces (secrets gitignored; a tracked,
   modified secrets file; a secret only in history).
3. **Navigation suite** (`glimmer-nav-regression.lua`, the *source*
   `dot_config/nvim/lua/plugins/codecompanion.lua` and
   `dot_config/nvim/lua/config/glimmer_navigation.lua` under mocked Neovim,
   LSP, Cargo, Tree-sitter, and the approval policy): path/symlink/sensitive-file
   refusal, `rust_structure`, `cargo_workspace` visibility filtering,
   `code_nav` location filtering and call-hierarchy handling, approval hooks,
   `GlimmerNavCheck` and `GlimmerOutputCheck`, and the extracted module's
   public interface. Runs under `nvim --clean` with the real `vim` global
   cleared first (it stubs `vim` itself), so no `lua5.4` is needed.
4. **Config suite** (`config_test.lua`, the *deployed* `~/.config/nvim`):
   Glimmer decisions versus unchanged OpenAI/Ollama settings, global settings
   (approval mode, safe commands, `log_level`, diff review), the Glimmer-only
   system prompt, and approval modes when chats are created or switched.
   It notes when the deployed files differ from the chezmoi source.

## After upgrading CodeCompanion

1. Update the plugin (for example `:Lazy update codecompanion.nvim`), then run
   `run.sh`.
2. **A tripwire fails:** the assumption it names may no longer hold. Read the
   upgraded source at the file named in the failure, update
   `glimmer_tools.lua` (and `glimmer.md` if tool behaviour changed), then
   update the tripwire's expected string in `run.sh`. Do not just change the
   string to make it pass.
3. **The config suite fails:** usually renamed options or tools. Check
   `lua/codecompanion/config.lua` for the defaults of `read_file`,
   `grep_search`, `file_search`, `get_changed_files`, `get_diagnostics` and
   `run_command`; the `original` values in `config_test.lua` and in the
   `glimmer_hook(...)` calls in `codecompanion.lua` must match them.
4. Also check whether the upgrade added new built-in tools to the `agent`
   group. New tools are not in the Glimmer allow list, so they keep their own
   default approval, which is safe, but consider whether they need a hook.
5. Apply only the changed targets, for example
   `chezmoi apply ~/.config/nvim/lua/config/glimmer_tools.lua`, and rerun.

## Not covered automatically

The create and edit approval flow (diff review, reject, filesystem
unchanged) needs a live model and the UI. It was verified by driving Neovim
in a private tmux server: `<leader>mg`, ask Glimmer to create a file and to
edit one, reject each with `g3`, then quit with `:qa` (which fails if a
buffer was modified) and compare a checksum snapshot of the workspace.
Repeat that by hand after upgrades that touch the edit tools.
