-- Config regression suite: checks the *deployed* Neovim config with the
-- installed CodeCompanion. Run by run.sh from the clean test workspace.
-- Makes no model requests: chats are created but never submitted.
-- Writes $GLIMMER_TEST_DIR/config.txt and exits non-zero on failure.

local dir = assert(os.getenv 'GLIMMER_TEST_DIR', 'GLIMMER_TEST_DIR not set')
local out, fails = {}, 0
local function expect(cond, fmt, ...)
  local msg = string.format(fmt, ...)
  table.insert(out, (cond and 'ok    ' or 'FAIL  ') .. msg)
  if not cond then
    fails = fails + 1
  end
end

local ok, err = pcall(function()
  require('lazy').load { plugins = { 'codecompanion.nvim' } }
  local config = require 'codecompanion.config'
  local tools_cfg = config.interactions.chat.tools
  local approvals = require 'codecompanion.interactions.chat.tools.approvals'

  -- Unchanged global behaviour for the other adapters.
  expect(tools_cfg.opts.approval_mode == 'auto', 'global approval_mode is auto (got %s)', tostring(tools_cfg.opts.approval_mode))
  expect(tools_cfg.delete_file.opts.protect == true, 'delete_file stays protected')
  expect(#(tools_cfg.run_command.opts.safe_commands or {}) == 9, 'run_command keeps its 9 safe_commands')
  expect(config.opts.log_level == 'WARN', 'log_level is WARN (got %s)', tostring(config.opts.log_level))
  expect(config.display.diff.enabled == true, 'diff review is enabled (edits are reviewed unless approved)')
  expect(tools_cfg.create_file.opts.require_approval_before == false, 'create_file approval setting untouched')

  -- Per-adapter decisions from the configured hooks.
  local cases = {
    -- tool, args, glimmer allowed?, original setting for other adapters
    { 'read_file', { filepath = 'src/main.rs' }, true, true },
    { 'read_file', { filepath = '../outside.txt' }, false, true },
    { 'grep_search', { query = 'main' }, true, true },
    { 'file_search', { query = '**/*.rs' }, true, false },
    { 'get_changed_files', {}, true, false },
    { 'get_diagnostics', { filepath = 'src/main.rs' }, true, false },
    { 'get_diagnostics', { filepath = '/etc/hosts' }, false, false },
    { 'run_command', { cmd = 'rg -n main src | head; git status --short 2>/dev/null' }, true, true },
    { 'run_command', { cmd = 'cat .env' }, false, true },
    { 'run_command', { cmd = 'cargo build' }, false, true },
  }
  for _, c in ipairs(cases) do
    local name, args, glimmer_allowed, original = c[1], c[2], c[3], c[4]
    local fn = tools_cfg[name].opts.require_approval_before
    expect(type(fn) == 'function', '%s has a per-call approval hook', name)
    if type(fn) == 'function' then
      local g = fn({ name = name, args = args }, { chat = { adapter = { name = 'glimmer' } } })
      expect((not g) == glimmer_allowed, 'glimmer %-17s %-45s -> %s', name, vim.inspect(args, { newline = ' ', indent = '' }):sub(1, 45), g and 'ask' or 'allow')
      for _, other in ipairs { 'openai_responses', 'ollama' } do
        local o = fn({ name = name, args = args }, { chat = { adapter = { name = other } } })
        expect(o == original, '%-7s %-17s keeps original setting (%s)', other:sub(1, 7), name, tostring(original))
      end
    end
  end

  -- System prompt addition is Glimmer-only.
  local sp = config.interactions.chat.opts.system_prompt
  local g = sp { default_system_prompt = 'BASE', adapter = { name = 'glimmer' } }
  local o = sp { default_system_prompt = 'BASE', adapter = { name = 'openai_responses' } }
  expect(#g > 4 and g:find('read_file', 1, true) ~= nil, 'glimmer system prompt includes glimmer.md')
  expect(o == 'BASE', 'other adapters get the unchanged system prompt')

  -- Approval mode follows the adapter, including switches (no requests are sent).
  local cc = require 'codecompanion'
  cc.chat { params = { adapter = 'ollama' } }
  local chat = cc.last_chat()
  expect(approvals:get_mode(chat.bufnr) == 'auto', 'new ollama chat uses the global mode (auto)')
  approvals:always(chat.bufnr, { tool_name = 'read_file' })
  chat:change_adapter { adapter = 'glimmer' }
  expect(chat.adapter.name == 'glimmer', 'chat switched to glimmer')
  expect(approvals:get_mode(chat.bufnr) == 'ask', 'switched-to-glimmer chat uses ask (got %s)', approvals:get_mode(chat.bufnr))
  expect(not approvals:is_approved(chat.bufnr, { tool_name = 'read_file' }), 'approvals granted under ollama are dropped')
  expect(not approvals:is_approved(chat.bufnr, { tool_name = 'create_file' }), 'create_file is not auto-approved after the switch')
  chat:change_adapter { adapter = 'ollama' }
  expect(approvals:get_mode(chat.bufnr) == 'auto', 'switching back restores the global mode (got %s)', approvals:get_mode(chat.bufnr))

  vim.cmd 'CodeCompanionChat adapter=glimmer'
  local chat2 = cc.last_chat()
  expect(chat2.adapter.name == 'glimmer' and approvals:get_mode(chat2.bufnr) == 'ask',
    ':CodeCompanionChat adapter=glimmer starts in ask (got %s)', approvals:get_mode(chat2.bufnr))

  vim.cmd 'wincmd p'
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<leader>mg', true, false, true), 'mx', false)
  local chat3 = cc.last_chat()
  expect(chat3.adapter.name == 'glimmer' and chat3.bufnr ~= chat2.bufnr and approvals:get_mode(chat3.bufnr) == 'ask',
    '<leader>mg opens a new glimmer chat in ask')
end)
if not ok then
  expect(false, 'error: %s', tostring(err))
end

table.insert(out, string.format('\n%d failures', fails))
local f = assert(io.open(dir .. '/config.txt', 'w'))
f:write(table.concat(out, '\n') .. '\n')
f:close()
vim.cmd(fails == 0 and 'qa!' or 'cq!')
