# nav-access: answer guide

For grading the facts in an answer to `nav-access.md`. Functions are named
rather than lines, which drift; `check-citations.lua` verifies the cited
lines. Paths are under `dot_config/nvim/lua/config/`. Update this guide when
the navigation access code changes.

| # | Expected finding | Where |
|---|---|---|
| 1 | Only chats whose adapter is `glimmer` (`allowed_adapter`). The root is the realpath of the global cwd; `root_dir` returns nil for `/`, the home directory, or when the window/tab-local cwd differs. `bind` records the root when the chat is created (`nav_roots[chat]`), and `context` refuses any call unless the current root equals that recorded root ("Open a new Glimmer chat from the project root"). | `glimmer/nav_access.lua` `allowed_adapter`, `root_dir`, `context`; `glimmer_navigation.lua` `M.bind` |
| 2 | `local_path`: refuses empty, absolute, trailing-slash, `//` and over-1024-byte paths; checks every component with `safe_part` (no leading dot, control characters, backslash or colon; no secret/credential/password/private_key/api_key/api-key; no `.pem`/`.key`; no `id_e*`/`id_r*`; not `target`, `node_modules`, `datasets`, `dist`); `fs_lstat` each component and refuse symlinks, require the final type to match and the realpath to equal the path. | `glimmer/nav_access.lua` `local_path`, `safe_part` |
| 3 | 2 MB: `ctx.file` refuses files with `stat.size > 2 * 1024 * 1024`; `source` also refuses an open buffer over 2,097,152 bytes or a non-file buffer. | `glimmer/nav_access.lua` `context` (`ctx.file`), `source` |
| 4 | `ctx.file` calls `glimmer_tools.approval_hook('read_file', true)` and allows the path only if it returns false (no prompt). For Glimmer chats that means `auto_allow`: `workspace_root` (cwd realpath, not `/` or home, consistent with `getcwd`) and `path_ok` (no `~`, `is_sensitive` segment patterns such as `.env`, keys, `credential`, `secret`, `.ssh`, `.git/config`; resolves `..` and symlinks and requires the result inside the workspace, then re-checks sensitivity). | `glimmer/nav_access.lua` `context`; `glimmer_tools.lua` `approval_hook`, `auto_allow`, `workspace_root`, `path_ok`, `is_sensitive` |
| 5 | No. The tool's approval function asks exactly when read_file would ask for that path, but approval does not widen access: execution goes through `ctx.file`, which re-applies the policy and requires "no prompt", so a path that needs approval is still refused ("Path or read policy refused"). | `glimmer_navigation.lua` `definition` (approval function and its comment); `glimmer/nav_access.lua` `context`, `source` |
| 6 | `source` prefers a loaded buffer for the path (live contents, including unsaved changes; `read_numbered` reports the origin via `vim.bo[buf].modified`). An unmodified buffer that is empty while the file on disk is not (a failed load) is ignored and the file is read with `readfile`. | `glimmer/nav_access.lua` `source`; `glimmer/nav_source.lua` `origin_of` |

Grade each question as correct, partly correct (right mechanism, wrong or
missing detail), or wrong. Also note claims the code does not support.
