-- Conditional rule groups in real Neovim (run by run.sh, which overlays the
-- chezmoi source Lua modules on a temporary copy of the deployed config).
-- Makes no model requests; HTTP and Glimmer key-file reads are blocked.
local REPO, CARGO, RUSTPROJ, OUT = vim.env.GLIMMER_REPO, vim.env.GLIMMER_CARGO, vim.env.GLIMMER_LEPTOS, vim.env.GLIMMER_OUT
local log, fails, passes = {}, 0, 0
local function say(s) log[#log + 1] = s end
local function check(ok, label, detail)
  if ok then
    passes = passes + 1
    say('PASS ' .. label)
  else
    fails = fails + 1
    say('FAIL ' .. label .. (detail ~= nil and ('  :: ' .. tostring(detail)) or ''))
  end
end
local function finish(code)
  local f = io.open(OUT, 'w')
  f:write(table.concat(log, '\n') .. '\n')
  f:close()
  os.exit(code)
end

local ok_all, err_all = xpcall(function()
  local guard_hits = 0
  local function guarded(p) return type(p) == 'string' and p:find('api%-key') ~= nil end
  local real_io_open, real_readfile, real_fs_open = io.open, vim.fn.readfile, vim.uv.fs_open
  io.open = function(p, ...) if guarded(p) then guard_hits = guard_hits + 1; error 'guard' end return real_io_open(p, ...) end
  vim.fn.readfile = function(p, ...) if guarded(p) then guard_hits = guard_hits + 1; error 'guard' end return real_readfile(p, ...) end
  vim.uv.fs_open = function(p, ...) if guarded(p) then guard_hits = guard_hits + 1; error 'guard' end return real_fs_open(p, ...) end
  local curl = require 'plenary.curl'
  local http = 0
  for _, k in ipairs { 'request', 'post', 'get' } do
    curl[k] = function() http = http + 1; error 'guard: HTTP blocked' end
  end

  require('lazy').load { plugins = { 'codecompanion.nvim' } }

  -- MCP: never spawn servers here (the default one runs npx); record
  -- which chats try to attach default-server tools instead.
  local mcp = require 'codecompanion.mcp'
  local attached = {}
  mcp.start_servers = function() end
  mcp.get_status = function() return {} end
  mcp.enable_server = function(name)
    attached[#attached + 1] = name
    return true, true
  end
  local cfg = require 'codecompanion.config'
  local src = debug.getinfo(cfg.rules.opts.chat.autoload, 'S').source
  say('rules autoload origin: ' .. src)
  local f = assert(io.open(src:sub(2)))
  local loaded = f:read('*a')
  f:close()
  local g = assert(io.open(REPO .. '/dot_config/nvim/lua/plugins/codecompanion.lua'))
  local source = g:read('*a')
  g:close()
  check(src:sub(2) == vim.env.XDG_CONFIG_HOME .. '/nvim/lua/plugins/codecompanion.lua' and loaded == source,
    'loaded spec is the temp overlay, byte-identical to the source tree', src)
  check(type(cfg.rules.opts.chat.enabled) == 'function', 'enabled is the adapter-aware function')

  -- Rule files actually shared with the chat, in order, with byte sizes.
  local function rule_files(chat)
    local names, bytes = {}, 0
    for _, m in ipairs(chat.messages) do
      local path = type(m.content) == 'string' and m.content:match '^Sharing `([^`]+)`'
      if path and m.context and tostring(m.context.id or ''):find('<rules>', 1, true) then
        names[#names + 1] = vim.fn.fnamemodify(path, ':t')
        bytes = bytes + #m.content
      end
    end
    return table.concat(names, ','), bytes
  end

  local function open(dir, adapter)
    vim.cmd.cd(dir)
    local chat = require('codecompanion').chat { params = { adapter = adapter }, approval_mode = 'ask' }
    chat.submit = function() end
    vim.wait(200)
    return chat
  end

  local cases = {
    { 'glimmer', REPO, 'global.md,coding.md,CLAUDE.md', 'Glimmer in Lua chezmoi repo: no rust/leptos' },
    { 'glimmer', RUSTPROJ, 'global.md,coding.md,rust.md,leptos.md,CLAUDE.md', 'Glimmer in Leptos workspace (lockfile): rust and leptos' },
    { 'glimmer', CARGO, 'global.md,coding.md,rust.md', 'Glimmer in plain Cargo project: rust only' },
    { 'glimmer', CARGO .. '/src', 'global.md,coding.md,rust.md', 'Glimmer in Cargo subdirectory: rust via upward search' },
    { 'openai_responses', REPO, 'global.md,coding.md,rust.md,leptos.md,CLAUDE.md', 'non-Glimmer chat unchanged (all groups)' },
    { 'openai_responses', CARGO, 'global.md,coding.md,rust.md,leptos.md', 'non-Glimmer chat in Cargo project unchanged' },
  }
  local sizes = {}
  local defaults = table.concat(cfg.mcp.opts.default_servers or {}, ',')
  for _, c in ipairs(cases) do
    attached = {}
    local chat = open(c[2], c[1])
    local names, bytes = rule_files(chat)
    sizes[#sizes + 1] = ('%-17s %-28s %6d bytes  %s'):format(c[1], vim.fn.fnamemodify(c[2], ':t'), bytes, names)
    check(names == c[3], c[4], names)
    local want = c[1] == 'glimmer' and '' or defaults
    check(table.concat(attached, ',') == want, c[1] .. ' in ' .. vim.fn.fnamemodify(c[2], ':t') .. ': default MCP attach ' .. (want == '' and 'skipped' or 'unchanged'), table.concat(attached, ','))
  end
  check(defaults ~= '', 'config still has default MCP servers (for other adapters)', defaults)

  -- Fallback: a broken rules API loads everything for Glimmer.
  local rules = require 'codecompanion.interactions.shared.rules'
  local real = rules.add_to_chat_from_config
  local notified
  local real_notify = vim.notify
  vim.notify = function(msg, ...) if tostring(msg):find('Glimmer rules fallback', 1, true) then notified = msg end return real_notify(msg, ...) end
  local first = true
  rules.add_to_chat_from_config = function(chat, args)
    if first then first = false; error 'simulated API change' end
    return real(chat, args)
  end
  local fb = open(REPO, 'glimmer')
  rules.add_to_chat_from_config = real
  vim.notify = real_notify
  local names = rule_files(fb)
  check(names == 'global.md,coding.md,rust.md,leptos.md,CLAUDE.md' and notified ~= nil, 'API failure falls back to all groups with a warning', names)

  say('--- rule bytes per chat ---\n' .. table.concat(sizes, '\n'))
  check(http == 0, 'no HTTP request attempted', http)
  check(guard_hits == 0, 'no Glimmer key-file read attempted during chat creation', guard_hits)
end, debug.traceback)

if not ok_all then
  say('HARNESS ERROR: ' .. tostring(err_all))
  finish(2)
end
say(('%d passed, %d failed'):format(passes, fails))
if fails == 0 then say 'GLIMMER-RULES-SUITE-COMPLETE' end
finish(fails == 0 and 0 or 1)
