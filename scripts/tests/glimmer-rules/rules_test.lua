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

  -- Context budget: Glimmer gets a working budget for context
  -- management and the real limit for sending; other adapters keep theirs.
  local shared = require 'codecompanion.adapters.shared'
  local ctx_helpers = require 'codecompanion.interactions.chat.helpers.context'
  local gchat = open(REPO, 'glimmer')
  local ga = gchat.adapter
  check(shared.context_window(ga) == 80000 and shared.input_limit(ga) == 500000, 'Glimmer context window 80000 (budget), input limit 500000',
    tostring(shared.context_window(ga)) .. '/' .. tostring(shared.input_limit(ga)))
  check(ctx_helpers.trigger_context_management(ga, { operation = 'editing' }) == 52000
    and ctx_helpers.trigger_context_management(ga, { operation = 'compaction' }) == 68000, 'Glimmer clears old tool results from 52000 tokens and compacts from 68000')
  local ochat = open(REPO, 'openai_responses')
  check(shared.context_window(ochat.adapter) ~= 80000 and shared.input_limit(ochat.adapter) ~= 500000, 'other adapters keep their own context limits',
    tostring(shared.context_window(ochat.adapter)))

  -- Real context editing on a Glimmer chat between the two thresholds:
  -- a tool result from three user turns ago is cleared, a current one kept,
  -- and no compaction (which would contact the model) is started.
  local tokens = require 'codecompanion.utils.tokens'
  local base = tokens.get_tokens(gchat.messages)
  local unit = 'alpha beta gamma delta\n'
  local per_unit = tokens.calculate(unit)
  local filler = string.rep(unit, math.floor((58000 - base) / per_unit))
  local cycle = gchat.cycle + 3
  gchat.cycle = cycle
  local function tool_pair(id, at_cycle, content)
    table.insert(gchat.messages, { role = 'llm', content = '', tools = { calls = { { id = id, type = 'function', ['function'] = { name = 'read_numbered', arguments = '{}' } } } }, _meta = { cycle = at_cycle } })
    table.insert(gchat.messages, { role = 'tool', content = content, tools = { call_id = id }, _meta = { cycle = at_cycle } })
    return gchat.messages[#gchat.messages]
  end
  local old_result = tool_pair('old-call', cycle - 3, filler)
  local new_result = tool_pair('new-call', cycle, 'CURRENT RESULT')
  local total = tokens.get_tokens(gchat.messages)
  local compact = require 'codecompanion.interactions.chat.context_management.compaction'
  local real_compact, compacted = compact.compact, false
  compact.compact = function() compacted = true return false end
  local compacting = require('codecompanion.interactions.chat.context_management').apply(gchat)
  compact.compact = real_compact
  say(('context editing fixture: %d estimated tokens'):format(total))
  check(total > 52000 and total < 68000, 'fixture lies between the editing and compaction thresholds', total)
  check(not compacting and not compacted and old_result.content:find('Tool result cleared', 1, true) ~= nil and new_result.content == 'CURRENT RESULT',
    'context editing clears the old tool result, keeps the current one, and does not compact')

  -- :Glimmer command, aliases and the health check.
  check(table.concat(vim.fn.getcompletion('Glimmer ', 'cmdline'), ',') == 'stats,clear,reasoning,trust,nav,prompt,output,health'
    and table.concat(vim.fn.getcompletion('Glimmer st', 'cmdline'), ',') == 'stats'
    and table.concat(vim.fn.getcompletion('Glimmer trust ', 'cmdline'), ',') == 'list,add,remove', ':Glimmer completes its subcommands')
  check(table.concat(vim.fn.getcompletion('Glimmer reasoning ', 'cmdline'), ',') == 'low,medium,high,xhigh,default'
    and table.concat(vim.fn.getcompletion('Glimmer reasoning h', 'cmdline'), ',') == 'high', ':Glimmer reasoning completes the levels')
  do
    local said = {}
    local real = print
    print = function(...) said[#said + 1] = table.concat({ ... }, ' ') end
    vim.cmd 'Glimmer reasoning medium'
    local set_ok = vim.g.glimmer_reasoning_effort == 'medium' and said[#said]:find('medium', 1, true)
    vim.cmd 'Glimmer reasoning bogus'
    local bogus_ok = vim.g.glimmer_reasoning_effort == 'medium' and said[#said]:find('Usage', 1, true)
    vim.cmd 'Glimmer reasoning'
    local show_ok = said[#said]:find('medium', 1, true)
    vim.cmd 'Glimmer reasoning default'
    local reset_ok = vim.g.glimmer_reasoning_effort == nil and said[#said]:find('high (default)', 1, true)
    print = real
    check(set_ok and bogus_ok and show_ok and reset_ok, ':Glimmer reasoning sets, shows, rejects unknown levels and resets', vim.inspect(said))
  end
  local aliases_ok = true
  for _, name in ipairs { 'GlimmerStats', 'GlimmerStatsClear', 'GlimmerNavCheck', 'GlimmerPromptCheck', 'GlimmerOutputCheck' } do
    aliases_ok = aliases_ok and vim.fn.exists(':' .. name) == 2
  end
  check(aliases_ok, 'earlier Glimmer command names remain as aliases')
  local printed = {}
  local real_print = print
  print = function(...) printed[#printed + 1] = table.concat({ ... }, ' ') end
  vim.cmd 'Glimmer bogus'
  print = real_print
  check(table.concat(printed, '\n'):find('Usage: :Glimmer', 1, true) and table.concat(printed, '\n'):find('health', 1, true), ':Glimmer with an unknown subcommand prints usage')
  vim.api.nvim_set_current_buf(gchat.bufnr)
  vim.cmd 'Glimmer stats'
  local sbuf = vim.api.nvim_get_current_buf()
  local stext = table.concat(vim.api.nvim_buf_get_lines(sbuf, 0, -1, false), '\n')
  check(sbuf ~= gchat.bufnr and stext:find('No request statistics recorded', 1, true), ':Glimmer stats opens the statistics report', stext)
  vim.cmd 'close'
  vim.cmd 'checkhealth config.glimmer'
  local htext = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  say('--- :checkhealth config.glimmer ---\n' .. htext .. '\n---')
  check(htext:find('Navigation tools registered', 1, true) and htext:find('context budget 80000', 1, true)
    and htext:find('adapter-aware', 1, true) and htext:find('Glimmer instructions are included', 1, true)
    and htext:find('rg: grep_numbered', 1, true) and htext:find('glimmer.md', 1, true)
    and htext:find('Reasoning effort: high (default)', 1, true), ':checkhealth config.glimmer reports the integration')
  check(not htext:find('ERROR', 1, true), ':checkhealth config.glimmer reports no errors')
  vim.cmd 'tabclose'
  local health = require 'config.glimmer.health'
  local tested = health.TESTED_CODECOMPANION
  health.TESTED_CODECOMPANION = 'v0.0.0-not-installed'
  vim.cmd 'checkhealth config.glimmer'
  local mismatch = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
  vim.cmd 'tabclose'
  health.TESTED_CODECOMPANION = tested
  check(mismatch:find('differs from the tested v0.0.0-not-installed', 1, true) and mismatch:find('glimmer-policy/run.sh', 1, true),
    ':checkhealth warns when CodeCompanion differs from the tested revision and names the suite to run')

  -- Automatic continuation of turns that end without a completion
  -- marker, replayed through CodeCompanion's real callback dispatch.
  local glimmer = require 'config.glimmer'
  local LLM = cfg.constants.LLM_ROLE
  local cchat = open(REPO, 'glimmer')
  local submits = 0
  cchat.submit = function() submits = submits + 1 end
  local notes = {}
  local real_notify = vim.notify
  vim.notify = function(msg, ...) notes[#notes + 1] = tostring(msg) end
  local function turn(text, status, chat, no_tools)
    chat = chat or cchat
    if not no_tools then
      glimmer.note_tool_use(chat)
    end
    table.insert(chat.messages, { role = LLM, content = text, _meta = { cycle = chat.cycle } })
    chat.cycle = chat.cycle + 1
    local before = submits
    chat:dispatch('on_completed', { status = status or 'success' })
    vim.wait(400, function() return submits > before end, 20)
    return submits > before
  end
  local function buffer_has_prompt()
    return table.concat(vim.api.nvim_buf_get_lines(cchat.bufnr, 0, -1, false), '\n'):find('Your last response ended without', 1, true) ~= nil
  end
  check(glimmer.needs_continuation('I still need the handler.') and glimmer.needs_continuation('Next. [TASK_CONTINUE]')
    and not glimmer.needs_continuation('All done.\n\n[TASK_COMPLETE]') and not glimmer.needs_continuation('Need a decision. [TASK_BLOCKED]')
    and glimmer.needs_continuation(nil), 'needs_continuation reads the completion markers')
  check(turn('I have the store; still need the request handler.') and buffer_has_prompt(), 'an unmarked final response is continued with a visible follow-up message')
  cchat:dispatch_cancellable('on_before_submit', {})
  check(turn('Read more; still tracing cleanup.'), 'a second unmarked response is continued (2 of 2)')
  cchat:dispatch_cancellable('on_before_submit', {})
  notes = {}
  check(not turn('Still going.') and table.concat(notes, ' '):find('not continuing automatically', 1, true), 'continuation stops after two and says so')
  cchat:dispatch_cancellable('on_before_submit', {})
  check(turn('Next step pending. [TASK_CONTINUE]'), 'a user message resets the count; [TASK_CONTINUE] is continued')
  cchat:dispatch_cancellable('on_before_submit', {})
  check(not turn('Answer with evidence.\n\n[TASK_COMPLETE]'), '[TASK_COMPLETE] ends the turn')
  check(not turn('I need your decision on X.\n\n[TASK_BLOCKED]'), '[TASK_BLOCKED] ends the turn')
  check(not turn('Partial output', 'cancelling'), 'a stopped turn is not continued')
  cchat:dispatch_cancellable('on_before_submit', {})
  check(not turn('Just a conversational answer.', 'success', cchat, true), 'a turn without tool use (conversation) is not continued')
  vim.g.glimmer_auto_continue = false
  check(not turn('Unmarked again'), 'vim.g.glimmer_auto_continue = false disables continuation')
  vim.g.glimmer_auto_continue = nil
  local plain = open(REPO, 'openai_responses')
  plain.submit = function() submits = submits + 1 end
  check(not turn('No markers here', 'success', plain), 'other adapters are never continued')
  vim.notify = real_notify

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
