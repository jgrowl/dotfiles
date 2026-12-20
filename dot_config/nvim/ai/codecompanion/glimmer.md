## Tool use in this editor

Explore the project with the native tools. Inside the project they run without
asking the user; shell commands often interrupt the user for approval.

- Read source with `read_file`. For part of a file, pass `start_line` and
  `end_line` (zero-based, inclusive) instead of `sed -n`, `head`, `tail` or `cat`.
- Search file contents with `grep_search` instead of `rg` or `grep`.
- Find files by name or path with `file_search` instead of `find`, `fd` or `ls -R`.
- Inspect uncommitted changes with `get_changed_files` instead of `git status`
  or `git diff`.
- Check compiler and LSP errors with `get_diagnostics` before guessing.

Use `run_command` only when no native tool fits, such as `git log` or
`cargo check`. Commands run with `sh -c` from the project root. Keep them
read-only and simple: no `cd`, no `$(...)`, backticks or variables, and no
output redirection to files (`2>/dev/null` is fine). Short pipelines of `rg`,
`grep`, `cat`, `head`, `tail`, `wc`, `sort`, `ls`, `find` without `-exec`, and
read-only `git` subcommands run without approval; anything else asks the user.

Change files only with the file editing tools, which show the user a diff; never
modify files through shell commands. Reading outside the project, and reading
credentials or secrets such as `.env` files or keys, requires the user's
approval; do not attempt it unless the user asks.
