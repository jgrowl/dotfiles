-- dev-podman: container-only Neovim additions, loaded from the read-only
-- image (never from the writable home volume) by
--   nvim --cmd "lua dofile('/opt/dev-podman/lua/devpod.lua').setup{...}"
-- before init.lua runs.
--
-- LLM credentials (only in sessions started with `dev --llm`) arrive on an
-- inherited pipe, never through the environment or the command line. They
-- are kept in this module and served only to CodeCompanion's credential
-- lookups (os.getenv and `file:` values inside this Neovim). Neovim's process
-- environment never contains them, so language servers, shells, builds and
-- other child processes do not inherit them. ACP agents receive only the
-- variables their adapter names (CodeCompanion passes those explicitly).

local M = {}

local secrets = {} -- env name -> value
local secret_files = {} -- absolute path -> value
local providers = {}

local function set_nondumpable()
  -- PR_SET_DUMPABLE = 4. Other processes of the same user (the container
  -- runs everything as one user) can then neither ptrace this Neovim nor read
  -- its /proc/<pid>/mem or environ. Reset automatically for exec'd children.
  return pcall(function()
    local ffi = require 'ffi'
    pcall(ffi.cdef, 'int prctl(int option, unsigned long a2, unsigned long a3, unsigned long a4, unsigned long a5);')
    return ffi.C.prctl(4, 0, 0, 0, 0)
  end)
end

local function read_fd(fd)
  local chunks = {}
  for _ = 1, 64 do
    local data = vim.uv.fs_read(fd, 65536, -1)
    if not data or data == '' then
      break
    end
    chunks[#chunks + 1] = data
  end
  vim.uv.fs_close(fd)
  return table.concat(chunks)
end

local function load_secrets(fd)
  local ok_dump = set_nondumpable()
  local ok, obj = pcall(vim.json.decode, read_fd(fd))
  if not ok or type(obj) ~= 'table' then
    vim.schedule(function()
      vim.notify('dev-podman: LLM credentials could not be read', vim.log.levels.ERROR)
    end)
    return
  end
  for k, v in pairs(obj.env or {}) do
    if type(k) == 'string' and k:match '^[A-Z][A-Z0-9_]*$' and type(v) == 'string' and v ~= '' then
      secrets[k] = v
    end
  end
  for path, v in pairs(obj.files or {}) do
    if type(path) == 'string' and type(v) == 'string' and v ~= '' then
      secret_files[vim.fs.normalize(path)] = v
    end
  end
  for _, p in ipairs(obj.providers or {}) do
    if type(p) == 'string' then
      providers[#providers + 1] = p
    end
  end
  if not ok_dump then
    vim.schedule(function()
      vim.notify('dev-podman: could not make Neovim non-dumpable', vim.log.levels.WARN)
    end)
  end
  -- CodeCompanion resolves adapter `env` values with os.getenv. Serve the
  -- injected names from here; the real environment is never modified.
  local getenv = os.getenv
  os.getenv = function(name)
    local v = secrets[name]
    if v ~= nil then
      return v
    end
    return getenv(name)
  end
end

function M.secret(name)
  return secrets[name]
end

function M.providers()
  return vim.deepcopy(providers)
end

-- CodeCompanion integration. lazy.nvim announces loads only after the
-- triggering mapping has run (LazyLoad is scheduled), so patch each module
-- synchronously the first time it is required.
local hooks = {}

-- `file:` adapter values (Glimmer's API key file) for injected paths.
hooks['codecompanion.utils.files'] = function(files)
  if not next(secret_files) then
    return
  end
  local exists, read = files.exists, files.read
  files.exists = function(path, ...)
    if type(path) == 'string' and secret_files[vim.fs.normalize(path)] then
      return true
    end
    return exists(path, ...)
  end
  files.read = function(path, ...)
    local v = type(path) == 'string' and secret_files[vim.fs.normalize(path)]
    if v then
      return v
    end
    return read(path, ...)
  end
end

-- Upstream claude_code auth copies the token into Neovim's own process
-- environment (vim.env), so every later child would inherit it. The token
-- already reaches the agent through the adapter's env (CodeCompanion passes
-- env_replaced when it spawns the agent), so report success without that.
hooks['codecompanion.adapters.acp.claude_code'] = function(cc)
  if cc.handlers and cc.handlers.lifecycle then
    cc.handlers.lifecycle.auth = function(self)
      local token = self.env_replaced and self.env_replaced.CLAUDE_CODE_OAUTH_TOKEN
      return type(token) == 'string' and token ~= ''
    end
  end
end

-- The firefox-devtools MCP server needs the host browser; it cannot work in
-- the sandbox, so do not auto-start it with every chat (after setup merges
-- the user's options).
hooks['codecompanion'] = function(cc)
  local setup = cc.setup
  cc.setup = function(...)
    local r = setup(...)
    local ok, config = pcall(require, 'codecompanion.config')
    if ok and config.mcp and config.mcp.opts then
      config.mcp.opts.default_servers = {}
    end
    return r
  end
end

local function install_require_hooks()
  local orig = require
  local done = {}
  for name, hook in pairs(hooks) do
    if type(package.loaded[name]) == 'table' then
      done[name] = true
      pcall(hook, package.loaded[name])
    end
  end
  _G.require = function(name, ...)
    local mod = orig(name, ...)
    local hook = hooks[name]
    if hook and not done[name] and type(mod) == 'table' then
      done[name] = true
      local ok, err = pcall(hook, mod)
      if not ok then
        vim.schedule(function()
          vim.notify('dev-podman: patch for ' .. name .. ' failed: ' .. tostring(err), vim.log.levels.WARN)
        end)
      end
    end
    return mod
  end
end

-- With log_level WARN, CodeCompanion keeps each request's headers file
-- (which contains the API key) in Neovim's temp dir until Neovim exits.
-- Remove them as soon as a request finishes.
local function remove_header_files()
  local dir = vim.fn.fnamemodify(vim.fn.tempname(), ':h')
  for name, kind in vim.fs.dir(dir) do
    if kind == 'file' and name:match '%.headers$' then
      os.remove(dir .. '/' .. name)
    end
  end
end

local function apply_now(project)
  local osc52 = require 'vim.ui.clipboard.osc52'
  local function no_paste()
    return { vim.split(vim.fn.getreg '"', '\n'), vim.fn.getregtype '"' }
  end
  vim.g.clipboard = {
    name = 'OSC 52 (dev-podman)',
    copy = { ['+'] = osc52.copy '+', ['*'] = osc52.copy '*' },
    paste = { ['+'] = no_paste, ['*'] = no_paste },
  }
  vim.o.title = true
  M.set_title = function()
    local prefix = 'devpod:' .. project .. (#providers > 0 and ' [llm]' or '') .. ' '
    local cur = vim.o.titlestring
    if cur == '' then
      cur = '%t'
    end
    if cur:sub(1, #prefix) ~= prefix then
      vim.o.titlestring = prefix .. cur
    end
  end
  M.set_title()

  local function claude_terminal()
    vim.cmd 'botright vsplit'
    local env = { ANTHROPIC_API_KEY = '', ANTHROPIC_AUTH_TOKEN = '' }
    if secrets.CLAUDE_CODE_OAUTH_TOKEN then
      env.CLAUDE_CODE_OAUTH_TOKEN = secrets.CLAUDE_CODE_OAUTH_TOKEN
    end
    vim.fn.jobstart({ 'claude' }, { term = true, env = env })
    vim.cmd.startinsert()
  end
  vim.api.nvim_create_user_command('DevpodClaude', claude_terminal, { desc = 'Claude Code terminal (container)' })
  M.map_keys = function()
    if not M.mapped then
      M.mapped = true
      vim.keymap.set('n', '<leader>mC', claude_terminal, { desc = 'Claude Code terminal (container)' })
    end
  end
  vim.api.nvim_create_user_command('DevpodInfo', function()
    vim.notify(table.concat({
      'dev-podman project: ' .. project,
      'workspace: ' .. (vim.env.DEVPOD_WORKSPACE or '?'),
      'build dir: ' .. (vim.env.DEVPOD_BUILD_DIR or '?'),
      'network: ' .. (vim.env.DEVPOD_NETWORK or '?'),
      'LLM providers this session: ' .. (#providers > 0 and table.concat(providers, ', ') or 'none'),
    }, '\n'), vim.log.levels.INFO)
  end, { desc = 'Show dev-podman sandbox information' })
end

-- Never let an Anthropic API key reach Claude Code (it would switch Claude
-- Code from the subscription to API billing). CodeCompanion captures
-- vim.system when its ACP module loads, so wrap it before anything loads.
local function guard_claude_env()
  local system = vim.system
  vim.system = function(cmd, opts, ...)
    if type(cmd) == 'table' and type(cmd[1]) == 'string' and vim.fs.basename(cmd[1]):match '^claude'
      and type(opts) == 'table' and type(opts.env) == 'table' then
      opts.env.ANTHROPIC_API_KEY = nil
      opts.env.ANTHROPIC_AUTH_TOKEN = nil
    end
    return system(cmd, opts, ...)
  end
end

function M.setup(opts)
  opts = opts or {}
  if vim.g.devpod_overlay then
    return M
  end
  vim.g.devpod_overlay = true
  package.loaded['devpod'] = M
  if opts.secrets_fd then
    load_secrets(opts.secrets_fd)
  end
  guard_claude_env()
  install_require_hooks()
  local project = vim.env.DEVPOD_PROJECT or '?'
  local group = vim.api.nvim_create_augroup('dev-podman', { clear = true })
  apply_now(project)
  if opts.early then
    -- Loaded with --cmd: <leader> is defined by init.lua, so map after it.
    vim.api.nvim_create_autocmd('SourcePost', { group = group, pattern = '*/init.lua', once = true,
      callback = function() M.map_keys(); M.set_title() end })
    vim.api.nvim_create_autocmd('VimEnter', { group = group, once = true,
      callback = function() M.map_keys(); M.set_title() end })
  else
    M.map_keys()
  end
  vim.api.nvim_create_autocmd('User', { group = group, pattern = 'CodeCompanionRequestFinished',
    callback = remove_header_files })
  vim.api.nvim_create_autocmd('VimLeavePre', { group = group, callback = remove_header_files })
  return M
end

return M
