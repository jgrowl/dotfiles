# Global instructions

The shared rules for every AI assistant live in the CodeCompanion prompt file so
that Neovim and Claude Code follow the same policy:

@~/.config/nvim/ai/codecompanion/global.md

Enforcement for Claude Code: `~/.claude/settings.json` denies file-tool access to
secret paths, and `~/.claude/hooks/block-secrets.sh` refuses shell commands that
reference them or run `op`. If either blocks an action, do not work around it;
explain what is needed and let me run it.
