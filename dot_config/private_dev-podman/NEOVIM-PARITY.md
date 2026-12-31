# Neovim in dev-podman compared with host Neovim

Audit of `~/.config/nvim` (26 plugins in lazy-lock.json, the custom
modules under `lua/config/`, mappings and user commands) for the container
started by `dev`. "Verified" means checked by `scripts/tests/dev-podman/`
(e2e.py, llm-e2e.py) with synthetic credentials and no paid requests.

## Fully working (verified)

| Feature | Notes |
|---|---|
| lazy.nvim, all 26 plugins at lazy-lock.json commits | installed through the proxy on first start |
| nvim-treesitter (main) parsers | built in the container with tree-sitter CLI and cc |
| Mason: clangd, lua-language-server, rust-analyzer, stylua | downloaded through the proxy |
| rust-analyzer LSP attaching to Rust buffers | also rustup's rust-analyzer in the image |
| telescope-fzf-native build (`make`) | |
| CodeCompanion load and adapter credentials | openai_responses, gemini, gemini_cli, claude_code, glimmer (`file:` key), anthropic |
| claude_code agent command `claude-agent-acp` | in the image, on PATH |
| gemini_cli agent command `gemini` | in the image (0.74.1, as on the host) |
| Glimmer and Ollama transport | per-session relays to the configured targets |
| Clipboard copy (`unnamedplus`) | OSC 52 to the host terminal |
| Terminal title, `:DevpodInfo`, `<leader>mC`, `:DevpodClaude` | container additions |
| Theme (`~/.local/state/theme/mode`) | refreshed from the host at each session start |

## Implemented, awaiting interactive verification

| Feature | What to check |
|---|---|
| Chats with openai_responses (`<leader>mN`, inline `<leader>mi`, cmd) | needs your real key (`dev --llm=openai`) |
| Gemini HTTP (`<leader>mG`) and Gemini CLI ACP (`<leader>mA`) | real key |
| Claude Code ACP (`<leader>mc`) | with `--llm=claude` (subscription token) or after `/login` in `dev claude` |
| Glimmer chat (`<leader>mg`), `:Glimmer` subcommands and stats | run `glimmer start` on the host first |
| Ollama chat (`<leader>mo`) | the Ollama host reachable from the host |
| 1Password prompt during `dev` | first real use |
| CodeCompanion error window, `:CodeCompanionLastError`, parser compatibility check | |
| lazygit (`<leader>gg`), telescope pickers, mini.files (`<leader>e`), mini.surround/ai, statusline | binaries and plugins present; UI not exercised headless |
| blink.cmp completion, conform (stylua), gitsigns, trouble, todo-comments, render-markdown, which-key, fidget, lazydev, vim-sleuth | |
| persistence.nvim sessions | stored per project in the container volume |

## Changed behavior

| Feature | Host | Container |
|---|---|---|
| LLM keys | `run-with-llm-keys` exports them to Neovim and every child | served only to CodeCompanion; agents get their own token only; `:terminal` shells get none |
| Claude Code auth | token from the wrapper | `--llm=claude` token, or a per-project `/login` |
| Clipboard paste | system clipboard | terminal paste key (OSC 52 reads are not supported by foot) |
| Theme switching | live (`theme-toggle` reaches running Neovims) | taken at session start |
| Configuration | `~/.config/nvim` | a copy, refreshed by `dev rebuild` (old copy kept as `~/.config/nvim.prev`) |
| CodeCompanion request header files | kept until Neovim exits (log_level WARN) | deleted after each request |
| Neovim process | dumpable | non-dumpable (no ptrace or `/proc/<pid>/mem` by other processes) |

## Missing functionality

| Feature | Reason |
|---|---|
| firefox-devtools MCP server (CodeCompanion default server) | needs the host browser (Marionette on host loopback); not auto-started |
| vim-tmux-navigator across panes | the host tmux is not reachable (no tmux socket) |
| `glimmer start/stop/status` | host command (SSH to the GPU host); run it on the host |
| CodeCompanion `fetch_webpage` and `web_search` tools | their services (r.jina.ai, search APIs) are not allowlisted; `dev net allow` if wanted |
| Remote control from the host (`nvr`, `theme-toggle` RPC) | no host sockets |
| Playwright browsers, codex and toad CLIs | not in the image (unused by the Neovim configuration) |

## Intentional security restrictions

| Restriction | Effect |
|---|---|
| No LAN access | only the two configured relays, only during `--llm` sessions |
| Allowlisting proxy | provider endpoints: api.openai.com, generativelanguage.googleapis.com, api.anthropic.com |
| No host home, SSH, GPG, 1Password, desktop or editor sockets | |
| Anthropic API key never reaches `claude*` processes | Claude Code cannot switch to API billing |
| Credentials only in `--llm` Neovim sessions | never in other sessions, helpers, backups or diagnostics |
