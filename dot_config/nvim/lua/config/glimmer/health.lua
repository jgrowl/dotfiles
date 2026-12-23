-- ~/.config/nvim/lua/config/glimmer/health.lua
--
-- :checkhealth config.glimmer (also :Glimmer health). Reports what the
-- Glimmer integration depends on in this session. Makes no request to
-- the llama.cpp server or any model.

local M = {}

-- CodeCompanion revision the Glimmer patches and tripwires were last
-- verified against. After an upgrade, run
-- scripts/tests/glimmer-policy/run.sh and update this when it passes.
M.TESTED_CODECOMPANION = 'v20.6.0-3-g652e3584'

local function codecompanion_version()
  local ok, lazy_config = pcall(require, 'lazy.core.config')
  local plugin = ok and lazy_config.plugins and lazy_config.plugins['codecompanion.nvim']
  local dir = plugin and plugin.dir

  if not dir then
    return nil
  end

  local result = vim.system({ 'git', '-C', dir, 'describe', '--tags', '--always' }, { text = true }):wait(3000)

  return result.code == 0 and vim.trim(result.stdout or '') or nil
end

local function check_codecompanion()
  vim.health.start 'CodeCompanion'

  local version = codecompanion_version()

  if not version then
    vim.health.warn 'Could not determine the installed CodeCompanion revision.'
  elseif version == M.TESTED_CODECOMPANION then
    vim.health.ok('CodeCompanion ' .. version .. ' (tested revision)')
  else
    vim.health.warn('CodeCompanion ' .. version .. ' differs from the tested ' .. M.TESTED_CODECOMPANION, {
      'Run scripts/tests/glimmer-policy/run.sh in the chezmoi source; its upgrade tripwires check what the Glimmer patches rely on.',
      'If it passes, update TESTED_CODECOMPANION in lua/config/glimmer/health.lua.',
    })
  end
end

---Build a request body offline (no request is sent) with a temporary
---effort to prove the adapter hook still reaches the body; a changed
---CodeCompanion handler format would silently drop it.
local function check_reasoning_effort(glimmer, adapter)
  local setting = vim.g.glimmer_reasoning_effort
  local ok_http, http = pcall(require, 'codecompanion.http')
  local probe = glimmer.DEFAULT_REASONING_EFFORT == 'low' and 'medium' or 'low'

  vim.g.glimmer_reasoning_effort = probe

  local ok, body = pcall(function()
    return http.merge_body(adapter, { messages = {} })
  end)

  vim.g.glimmer_reasoning_effort = setting

  if not (ok_http and ok and type(body) == 'table' and body.reasoning_effort == probe) then
    vim.health.error('Glimmer requests do not carry reasoning_effort; :Glimmer reasoning has no effect.', {
      'The adapter parameter hook in config/glimmer/init.lua may need updating for this CodeCompanion version.',
    })
    return
  end

  local effort = glimmer.reasoning_effort()

  if setting ~= nil and setting ~= effort then
    vim.health.warn(
      'vim.g.glimmer_reasoning_effort = ' .. vim.inspect(setting) .. ' is not a supported level; using ' .. effort .. '.',
      { 'Use one of: ' .. table.concat(glimmer.REASONING_EFFORTS, ', ') }
    )
  else
    local note = effort == glimmer.DEFAULT_REASONING_EFFORT and ' (default)' or ''
    vim.health.ok('Reasoning effort: ' .. effort .. note .. '; change with :Glimmer reasoning')
  end

  if vim.g.glimmer_warm_cache == false then
    vim.health.info 'Prompt-cache warm-up is off (vim.g.glimmer_warm_cache = false).'
  else
    vim.health.ok 'Prompt-cache warm-up: <leader>mg sends the chat prefix ahead of the first message.'
  end

  local root = require('config.glimmer_tools').workspace_root()
  local trusted = root and require('config.glimmer.trust').trusted_commands(root) or {}

  if #trusted > 0 then
    vim.health.info(('Trusted commands in this project (run without a prompt until a chat takes in external content): %s'):format(table.concat(trusted, ', ')))
  else
    vim.health.ok 'No trusted commands in this project; every unlisted command asks (:Glimmer trust add COMMAND).'
  end
  vim.health.ok 'External content (web, MCP) makes a chat untrusted: its commands and web requests then always ask.'
end

local function check_integration()
  vim.health.start 'Glimmer integration (this session)'

  local loaded, config = pcall(require, 'codecompanion.config')

  if not loaded or type(config.interactions) ~= 'table' then
    vim.health.info 'CodeCompanion is not loaded yet; open a chat (<leader>mg) and run this again for session checks.'
    return
  end

  local glimmer = require 'config.glimmer'
  local tools = config.interactions.chat.tools or {}
  local navigate = tools.groups and tools.groups.navigate and tools.groups.navigate.tools or {}

  if vim.tbl_contains(navigate, 'read_numbered') and vim.tbl_contains(navigate, 'grep_numbered') then
    vim.health.ok('Navigation tools registered: ' .. table.concat(navigate, ', '))
  else
    vim.health.error 'The navigate tool group is missing or incomplete.'
  end

  local factory = config.adapters and config.adapters.http and config.adapters.http.glimmer

  if type(factory) == 'function' then
    local ok, adapter = pcall(factory)
    local meta = ok and adapter and adapter.schema and adapter.schema.model and adapter.schema.model.choices
    meta = type(meta) == 'table' and meta[adapter.schema.model.default] and meta[adapter.schema.model.default].meta

    if meta and meta.context_window == glimmer.WORKING_CONTEXT then
      vim.health.ok(string.format('Glimmer adapter: context budget %d tokens, send limit %d', meta.context_window, meta.max_prompt_tokens or 0))
    else
      vim.health.error 'The Glimmer adapter has no context budget; context management will not run.'
    end

    if ok and adapter then
      check_reasoning_effort(glimmer, adapter)
    end
  else
    vim.health.error 'No Glimmer adapter is configured.'
  end

  local rules = config.rules and config.rules.opts and config.rules.opts.chat

  if rules and type(rules.enabled) == 'function' then
    vim.health.ok 'Rules loading is adapter-aware (Glimmer loads only relevant language rules).'
  else
    vim.health.warn 'Rules loading is not adapter-aware; Glimmer chats load every rule group.'
  end

  local agent = tools.groups and tools.groups.agent

  if agent and agent.opts and agent.opts.ignore_system_prompt and type(agent.system_prompt) == 'function' then
    local ctx = {
      adapter = { name = glimmer.ADAPTER },
      language = 'English',
      cwd = vim.fn.getcwd(),
      date = os.date '%Y-%m-%d',
      nvim_version = tostring(vim.version()),
      os = 'Linux',
    }
    local ok, prompt = pcall(agent.system_prompt, agent, ctx)

    if ok and type(prompt) == 'string' and prompt:find('use project_map for layout', 1, true) then
      vim.health.ok 'Glimmer instructions are included in the agent system prompt.'
    else
      vim.health.error 'The agent system prompt for Glimmer lacks the Glimmer instructions.'
    end
  end

  local default_servers = config.mcp and config.mcp.opts and config.mcp.opts.default_servers or {}

  if #default_servers > 0 then
    vim.health.info('Default MCP servers (' .. table.concat(default_servers, ', ') .. ') are not attached to Glimmer chats; opt in with @{mcp:<server>}.')
  end
end

local function check_executables()
  vim.health.start 'External tools'

  local list = {
    { 'rg', 'grep_numbered search', true },
    { 'git', 'revision check here and the get_changed_files tool', true },
    { 'lua-language-server', 'Lua semantic navigation (code_nav)', false },
    { 'rust-analyzer', 'Rust semantic navigation (code_nav)', false },
    { 'cargo', 'cargo_workspace and Rust commands', false },
  }

  for _, item in ipairs(list) do
    local name, purpose, required = item[1], item[2], item[3]

    if vim.fn.executable(name) == 1 then
      vim.health.ok(name .. ': ' .. purpose)
    elseif required then
      vim.health.error(name .. ' not found: needed for ' .. purpose)
    else
      vim.health.warn(name .. ' not found: needed for ' .. purpose)
    end
  end
end

local function check_files()
  vim.health.start 'Instructions and trusted projects'

  local dir = vim.fn.expand '~/.config/nvim/ai/codecompanion/'

  for _, name in ipairs { 'glimmer.md', 'global.md', 'coding.md', 'rust.md', 'leptos.md' } do
    local stat = vim.uv.fs_stat(dir .. name)

    if stat and stat.type == 'file' then
      vim.health.ok(string.format('%s (%d bytes)', name, stat.size))
    else
      vim.health.error(name .. ' is missing from ' .. dir)
    end
  end

  local roots = require('config.glimmer_navigation').trusted_roots()

  for _, lang in ipairs { 'rust', 'lua' } do
    if #roots[lang] == 0 then
      vim.health.warn('No trusted ' .. lang .. ' project found; ' .. lang .. ' language servers will not start automatically.')
    end

    for _, root in ipairs(roots[lang]) do
      local label = vim.fn.fnamemodify(root, ':~')

      if vim.uv.fs_realpath(root) then
        vim.health.ok('Trusted ' .. lang .. ' project present: ' .. label)
      else
        vim.health.warn('Trusted ' .. lang .. ' project not found: ' .. label)
      end
    end
  end
end

local function check_cwd()
  vim.health.start 'Current directory'

  local root = require('config.glimmer_navigation').root()

  if root then
    vim.health.ok('Navigation will bind new Glimmer chats to ' .. vim.fn.fnamemodify(root, ':~'))
  else
    vim.health.warn('Navigation is unavailable from ' .. vim.fn.fnamemodify(vim.fn.getcwd(), ':~'), {
      'Open Glimmer from a project root: not / or your home directory, and with no window- or tab-local directory (:cd, not :lcd/:tcd).',
    })
  end

  vim.health.info 'Not checked: the llama.cpp server and model (no request is made).'
end

function M.check()
  check_codecompanion()
  check_integration()
  check_executables()
  check_files()
  check_cwd()
end

return M
