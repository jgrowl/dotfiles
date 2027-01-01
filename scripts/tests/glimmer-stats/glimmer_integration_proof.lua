-- Isolated runtime proof for the Glimmer instrumentation integration.
-- Drives the REAL installed CodeCompanion components and the REAL
-- production `inst.request_handler` / `inst.install_request_handler`:
--   CodeCompanion.chat -> Chat.new -> Chat:submit -> Chat:_submit_http
--   -> Client:send -> Client:request -> adapter.opts.request
--   -> Client:request default implementation -> Curl.post (mocked)
-- Only the lowest transport layer (Curl.post) is mocked, and it is
-- patched BEFORE codecompanion.http is first required so that
-- Client.static.methods.post.default captures the fake. No real
-- network access. Synthetic credentials only.
-- Run by scripts/tests/glimmer-stats/run.sh.

local HOME = os.getenv('HOME') or '/home/jon'
-- This checkout (scripts/tests/glimmer-stats/<file> -> the repository root),
-- so the tests also run from a copy such as a dev-podman sandbox.
local REPO_ROOT = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h:h')
local REPO_LUA = REPO_ROOT .. '/dot_config/nvim/lua'
local LAZY = HOME .. '/.local/share/nvim/lazy'

vim.opt.runtimepath:prepend(LAZY .. '/codecompanion.nvim')
vim.opt.runtimepath:prepend(LAZY .. '/plenary.nvim')
vim.opt.runtimepath:prepend(LAZY .. '/nvim-treesitter')
package.path = REPO_LUA .. '/?.lua;' .. REPO_LUA .. '/?/init.lua;' .. package.path

-- Markdown parser fallback: Chat.new refuses to start without a
-- markdown parser. Prefer the real parser; stub only if unavailable.
local scratch_buf = vim.api.nvim_create_buf(false, true)
if not pcall(vim.treesitter.get_parser, scratch_buf, 'markdown') then
  vim.treesitter.get_parser = function()
    return {}
  end
end

local stats = require('config.glimmer_stats')
local inst = require('config.glimmer_instrumentation')

-- ---------------------------------------------------------------------
-- Transport mock (lowest practical layer), installed before any
-- codecompanion.http load so Client.static.methods captures it.
-- ---------------------------------------------------------------------

local Curl = require('codecompanion.utils.curl')

local transport = {
  calls = {}, -- { prompt, url, script } per Curl.post invocation
  scripts = {},
}

-- Deterministic delivery probes, incremented by the transport mock
-- at the point it invokes the default Client:request's `stream` /
-- `callback` / `on_error` entry points. Because the production
-- handler wraps `actions` before delegating, each delivery here
-- proves the original actions executed exactly once.
local callback_probe = { chunks = 0, done = 0, errors = 0 }

local function sse(obj)
  return 'data: ' .. vim.json.encode(obj)
end

local function content_chunk(text)
  return sse({ choices = { { index = 0, delta = { role = 'assistant', content = text }, finish_reason = nil } } })
end

local function finish_chunk(reason)
  return sse({ choices = { { index = 0, delta = {}, finish_reason = reason } } })
end

local function usage_chunk(prompt, cached, generated)
  return sse({
    choices = {},
    usage = {
      prompt_tokens = prompt,
      completion_tokens = generated,
      total_tokens = prompt + generated,
      prompt_tokens_details = { cached_tokens = cached },
    },
  })
end

local function last_user_prompt(request_opts)
  local ok, lines = pcall(vim.fn.readfile, request_opts.body_file)
  if not ok then
    return nil
  end
  local ok2, decoded = pcall(vim.json.decode, table.concat(lines, '\n'))
  if not ok2 or type(decoded) ~= 'table' or type(decoded.messages) ~= 'table' then
    return nil
  end
  for i = #decoded.messages, 1, -1 do
    local m = decoded.messages[i]
    if m.role == 'user' and type(m.content) == 'string' then
      return m.content
    end
  end
end

local function fake_post(request_opts)
  local prompt = last_user_prompt(request_opts)
  local script = transport.scripts[prompt]
  transport.calls[#transport.calls + 1] = { prompt = prompt, url = request_opts.url, script = script ~= nil }
  local state = { cancelled = false }
  local job = {
    args = { 'fake-transport' },
    shutdown = function()
      state.cancelled = true
      return true
    end,
  }
  if not script then
    return job
  end
  local function run(i)
    if state.cancelled then
      return
    end
    local step = script[i]
    if not step then
      return
    end
    local function do_step()
      if state.cancelled then
        return
      end
      if step.line and type(request_opts.stream) == 'function' then
        callback_probe.chunks = callback_probe.chunks + 1
        request_opts.stream(step.line)
      end
      if step.finish and type(request_opts.callback) == 'function' then
        callback_probe.done = callback_probe.done + 1
        request_opts.callback({ status = 200, headers = {}, body = '', exit = 0 })
      end
      if step.error and type(request_opts.on_error) == 'function' then
        callback_probe.errors = callback_probe.errors + 1
        request_opts.on_error(step.error)
      end
      if i < #script then
        run(i + 1)
      end
    end
    if step.delay then
      vim.defer_fn(do_step, step.delay)
    else
      vim.schedule(do_step)
    end
  end
  vim.schedule(function()
    run(1)
  end)
  return job
end

Curl.post = fake_post

-- ---------------------------------------------------------------------
-- Production integration under test: the real
-- `inst.request_handler` / `inst.install_request_handler` from
-- config.glimmer_instrumentation, installed exactly as the Glimmer
-- adapter factory in lua/plugins/codecompanion.lua does it. No
-- harness-local copy of the handler remains.
--
-- Callback-execution probe: the production handler delegates to the
-- original `actions.callback`/`actions.done` exactly once per event.
-- The harness observes that delegation at the next layer down by
-- counting deliveries through the transport's `stream`/`callback`
-- entry points (see `transport.deliveries`), which is what the
-- default `Client:request` implementation invokes. The Builder
-- queue / buffer assertions in the cancellation section additionally
-- prove the chunk reached `process_chunk` in the chat.
-- ---------------------------------------------------------------------

local function install_production_handler(adapter)
  local ok, installed = pcall(inst.install_request_handler, adapter)
  if not ok or installed ~= inst.request_handler then
    error('production install_request_handler failed')
  end
  return installed
end

-- ---------------------------------------------------------------------
-- Adapters under test
-- ---------------------------------------------------------------------

local function glimmer_factory()
  local adapter = require('codecompanion.adapters').extend('openai_compatible', {
    name = 'glimmer',
    formatted_name = 'Glimmer',
    env = {
      url = 'http://127.0.0.1:18080',
      chat_url = '/v1/chat/completions',
      models_endpoint = '/v1/models',
      api_key = 'dummy', -- explicitly non-secret dummy credential (mocked transport)
    },
    opts = { stream = true, tools = true, vision = false },
    schema = {
      model = { default = 'synthetic-model', choices = { ['synthetic-model'] = {} } },
    },
  })

  -- Exactly the production wiring in lua/plugins/codecompanion.lua.
  install_production_handler(adapter)

  return adapter
end

local function plain_factory()
  return require('codecompanion.adapters').extend('openai_compatible', {
    name = 'plain',
    formatted_name = 'Plain',
    env = {
      url = 'http://127.0.0.1:18080',
      chat_url = '/v1/chat/completions',
      models_endpoint = '/v1/models',
      api_key = 'dummy', -- explicitly non-secret dummy credential (mocked transport)
    },
    opts = { stream = true, tools = true, vision = false },
    schema = {
      model = { default = 'synthetic-model', choices = { ['synthetic-model'] = {} } },
    },
  })
end

-- Scripts: usage chunk deliberately AFTER finish chunk.
transport.scripts['GLIMMER-1'] = {
  { line = content_chunk('Hello ') },
  { line = content_chunk('world') },
  { line = finish_chunk('stop') },
  { line = usage_chunk(1204, 980, 312) },
  { finish = true },
}
transport.scripts['GLIMMER-2'] = {
  { line = content_chunk('Second') },
  { line = finish_chunk('stop') },
  { line = usage_chunk(200, 50, 40) },
  { finish = true },
}
transport.scripts['GLIMMER-ERR'] = {
  { error = { message = 'synthetic transport error', stderr = 'synthetic stderr', exit = 1 } },
}
transport.scripts['GLIMMER-CANCEL'] = {
  { line = content_chunk('partial'), delay = 50 },
}
-- Uninstrumented control adapter, identical script shape.
transport.scripts['PLAIN-CANCEL'] = {
  { line = content_chunk('partial'), delay = 50 },
}
transport.scripts['GLIMMER-CMD'] = {
  { line = content_chunk('cmd') },
  { line = finish_chunk('stop') },
  { line = usage_chunk(11, 1, 5) },
  { finish = true },
}
transport.scripts['GLIMMER-CLOSE'] = {
  { line = content_chunk('close') },
  { line = finish_chunk('stop') },
  { line = usage_chunk(12, 2, 6) },
  { finish = true },
}
-- Interleaved pair (delays in ms before each step).
transport.scripts['GLIMMER-A'] = {
  { line = content_chunk('A1'), delay = 5 },
  { line = finish_chunk('stop'), delay = 25 },
  { line = usage_chunk(100, 10, 11), delay = 35 },
  { finish = true, delay = 10 },
}
transport.scripts['GLIMMER-B'] = {
  { line = content_chunk('B1'), delay = 10 },
  { line = finish_chunk('stop'), delay = 20 },
  { line = usage_chunk(300, 30, 33), delay = 40 },
  { finish = true, delay = 10 },
}
transport.scripts['PLAIN-1'] = {
  { line = content_chunk('Plain ok') },
  { line = finish_chunk('stop') },
  { line = usage_chunk(10, 0, 2) },
  { finish = true },
}
for _, p in ipairs({ 'GLIMMER-R1', 'GLIMMER-R2', 'GLIMMER-R3' }) do
  transport.scripts[p] = {
    { line = content_chunk('repeat') },
    { line = finish_chunk('stop') },
    { line = usage_chunk(7, 1, 3) },
    { finish = true },
  }
end

-- ---------------------------------------------------------------------
-- Setup
-- ---------------------------------------------------------------------

local cc = require('codecompanion')
local config = require('codecompanion.config')

local setup_opts = {
  adapters = { http = { glimmer = glimmer_factory, plain = plain_factory } },
  display = { chat = { show_settings = false } },
  opts = { log_level = 'WARN' },
}

local setup_ok, setup_err = pcall(cc.setup, setup_opts)
if not setup_ok or type(config.adapters.http.glimmer) ~= 'function' then
  -- Fallback: register factories directly through config.setup.
  pcall(config.setup, setup_opts)
  config.adapters.http = config.adapters.http or {}
  config.adapters.http.glimmer = glimmer_factory
  config.adapters.http.plain = plain_factory
end
assert(type(config.adapters.http.glimmer) == 'function', 'glimmer factory registered')

-- Register the production diagnostic commands and chat-close
-- cleanup exactly as the plugin configuration's `init` does (the
-- plugin spec itself is not loaded here, so only the stats wiring
-- is replicated, using the real `navigation.allowed_adapter` gate
-- and the real modules).
local navigation = require('config.glimmer_navigation')

vim.api.nvim_create_user_command('GlimmerStats', function()
  local chat = require('codecompanion').buf_get_chat(vim.api.nvim_get_current_buf())

  if not navigation.allowed_adapter(chat) then
    print 'Run inside a Glimmer chat.'
    return
  end

  local ok, report = pcall(require('config.glimmer_instrumentation').format_report, chat.bufnr)

  if not ok then
    print 'Request statistics are unavailable.'
    return
  end

  print(report)
end, {
  desc = 'Show request statistics for the current Glimmer chat',
  force = true,
})

vim.api.nvim_create_user_command('GlimmerStatsClear', function()
  local chat = require('codecompanion').buf_get_chat(vim.api.nvim_get_current_buf())

  if not navigation.allowed_adapter(chat) then
    print 'Run inside a Glimmer chat.'
    return
  end

  local ok, stats = pcall(require, 'config.glimmer_stats')

  if not ok or type(stats) ~= 'table' or type(stats.clear) ~= 'function' then
    print 'Request statistics are unavailable.'
    return
  end

  local removed = stats.clear(chat.bufnr)

  print(string.format('Cleared %d request statistic(s) for this chat.', removed))
end, {
  desc = 'Clear request statistics for the current Glimmer chat',
  force = true,
})

-- Drop retained request statistics when a chat is permanently
-- destroyed, exactly as the plugin configuration's ChatCreated
-- handler does.
vim.api.nvim_create_autocmd('User', {
  pattern = 'CodeCompanionChatCreated',
  callback = function(args)
    local bufnr = args.data and args.data.bufnr

    if not bufnr then
      return
    end

    local chat = require('codecompanion').buf_get_chat(bufnr)

    if not chat or type(chat.add_callback) ~= 'function' then
      return
    end

    chat:add_callback('on_closed', function(c)
      local ok, stats = pcall(require, 'config.glimmer_stats')

      if ok and type(stats) == 'table' and type(stats.clear) == 'function' then
        pcall(stats.clear, c.bufnr)
      end
    end)
  end,
})

-- ---------------------------------------------------------------------
-- Test helpers
-- ---------------------------------------------------------------------

local checks, fails = 0, 0
local function test(cond, msg)
  checks = checks + 1
  if cond then
    print('ok   ' .. msg)
  else
    fails = fails + 1
    print('FAIL ' .. msg)
  end
end

local function wait_until(cond, timeout_ms)
  return vim.wait(timeout_ms or 5000, cond, 10)
end

local function make_chat(adapter, prompt)
  local chat = cc.chat({ params = { adapter = adapter }, user_prompt = prompt, auto_submit = true })
  assert(type(chat) == 'table', 'chat created for ' .. adapter)
  return chat
end

local function wait_completed(chat)
  return wait_until(function()
    return chat.current_request == nil and chat.status == ''
  end, 8000)
end

local function assistant_contents(chat)
  local out = {}
  for _, m in ipairs(chat.messages or {}) do
    if m.role == 'llm' and type(m.content) == 'string' and m.content ~= '' then
      out[#out + 1] = m.content
    end
  end
  return out
end

local function find_call(prompt)
  for _, c in ipairs(transport.calls) do
    if c.prompt == prompt then
      return c
    end
  end
end

-- ---------------------------------------------------------------------
-- T1/T2/T6/T9: normal submit through the real path, focus elsewhere
-- ---------------------------------------------------------------------

local chat1 = make_chat('glimmer', 'GLIMMER-1')
local completed1 = { count = 0, status = nil }
chat1:add_callback('on_completed', function(_, result)
  completed1.count = completed1.count + 1
  completed1.status = result and result.status
end)

-- Focus a different buffer before deliveries are pumped.
local focus_buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(focus_buf)

test(wait_completed(chat1), 'T1/T9: GLIMMER-1 request completed through real Chat path')
test(#transport.calls == 1 and find_call('GLIMMER-1') ~= nil, 'T9: transport invoked exactly once for GLIMMER-1 (no recursion, no duplication)')
test(chat1.adapter.opts.request == inst.request_handler, 'T9: production handler installed on the resolved Glimmer adapter')
local recs1 = stats.recent(chat1.bufnr)
test(#recs1 == 1, 'T2: exactly one statistics record for GLIMMER-1 (got ' .. #recs1 .. ')')
local r1 = recs1[1] or {}
test(type(r1.request_id) == 'string' and r1.request_id ~= '', 'T1: request identity recorded')
test(r1.status == 'success', 'T1: success status recorded')
test(r1.prompt_tokens == 1204 and r1.cached_prompt_tokens == 980 and r1.generated_tokens == 312,
  'T1/T6: usage after finish_reason retained (prompt=' .. tostring(r1.prompt_tokens) .. ' cached=' .. tostring(r1.cached_prompt_tokens) .. ' generated=' .. tostring(r1.generated_tokens) .. ')')
test(r1.finish_reason == 'stop', 'T6: finish reason captured')
test(r1.streaming_chunks == 4 and r1.decoded_chunks == 4, 'T1: chunk counters recorded (streaming=' .. tostring(r1.streaming_chunks) .. ')')
test(type(r1.duration_ms) == 'number' and r1.duration_ms > 0, 'T1: duration derived')
test(#stats.recent(focus_buf) == 0, 'T5: no record attributed to the focused scratch buffer')
local contents1 = assistant_contents(chat1)
test(#contents1 == 1 and contents1[1] == 'Hello world', 'T9: original on_chunk handling ran once (assistant message intact)')
test(chat1.tokens == 1516, 'T9: original token handling ran (chat.tokens=' .. tostring(chat1.tokens) .. ')')
test(completed1.count == 1 and completed1.status == 'success', 'T9: on_completed fired once with success')

-- ---------------------------------------------------------------------
-- T3: second submission in the same chat stays independent
-- ---------------------------------------------------------------------

chat1:add_message({ role = 'user', content = 'GLIMMER-2' })
chat1:submit({ auto_submit = true })
test(wait_completed(chat1), 'T3: second submission completed')
local recs1b = stats.recent(chat1.bufnr)
test(#recs1b == 2, 'T3: two records after second submission (got ' .. #recs1b .. ')')
local r2 = recs1b[2] or {}
test(r2.request_id ~= r1.request_id, 'T3: distinct request ids')
test(r2.prompt_tokens == 200 and r2.cached_prompt_tokens == 50 and r2.generated_tokens == 40, 'T3: second record tokens independent')
test(#transport.calls == 2, 'T3: transport invoked once per submission')

-- ---------------------------------------------------------------------
-- T4: interleaved requests from separate chats remain isolated
-- ---------------------------------------------------------------------

local chatA = make_chat('glimmer', 'GLIMMER-A')
local chatB = make_chat('glimmer', 'GLIMMER-B')
test(wait_until(function()
  return chatA.current_request == nil and chatB.current_request == nil and chatA.status == '' and chatB.status == ''
end, 8000), 'T4: interleaved chats both completed')
local recsA, recsB = stats.recent(chatA.bufnr), stats.recent(chatB.bufnr)
test(#recsA == 1 and #recsB == 1, 'T4: one record per interleaved chat')
test(recsA[1] and recsA[1].prompt_tokens == 100 and recsA[1].generated_tokens == 11, 'T4: chat A tokens isolated')
test(recsB[1] and recsB[1].prompt_tokens == 300 and recsB[1].generated_tokens == 33, 'T4: chat B tokens isolated')
test(recsA[1] and recsB[1] and recsA[1].request_id ~= recsB[1].request_id, 'T4: interleaved request ids distinct')

-- ---------------------------------------------------------------------
-- T7a: cancellation, controlled comparison.
-- Deterministic proof that the first chunk reached the original
-- callback: the transport probe counts the delivery into the default
-- Client:request's `stream` entry point, which then dispatches
-- through actions.callback -> Client:send's on_chunk -> process_chunk.
-- The control adapter has no wrapper, so the same upstream effect
-- (Builder queue holding the streamed text, then a flush on stop)
-- is observed directly.
-- ---------------------------------------------------------------------

local function builder_queued_text(chat)
  local q = chat.builder and chat.builder._queue
  if not q then
    return nil
  end
  return table.concat(q.chunks or {})
end

local function buffer_contains(chat, needle)
  local ok, lines = pcall(vim.api.nvim_buf_get_lines, chat.bufnr, 0, -1, false)
  if not ok then
    return false
  end
  for _, l in ipairs(lines) do
    if l:find(needle, 1, true) then
      return true
    end
  end
  return false
end

-- Instrumented (glimmer)
callback_probe.chunks = 0
callback_probe.done = 0
callback_probe.errors = 0
local chatC = make_chat('glimmer', 'GLIMMER-CANCEL')
local chunk_proved = wait_until(function()
  return callback_probe.chunks >= 1
end, 5000)
test(chunk_proved, 'T7/CONTROL: glimmer first chunk reached the original callback (probe=' .. callback_probe.chunks .. ')')
test(builder_queued_text(chatC) == 'partial' or buffer_contains(chatC, 'partial'),
  'T7/CONTROL: glimmer streamed text queued/rendered before stop')
local cancel_ok = pcall(function()
  chatC:stop()
end)
test(cancel_ok, 'T7: Chat:stop() ran without error (glimmer)')
test(wait_until(function()
  return #stats.recent(chatC.bufnr) >= 1
end, 5000), 'T7: cancel produced a statistics record (glimmer)')
local recsC = stats.recent(chatC.bufnr)
test(#recsC == 1 and recsC[1].status == 'cancelled', 'T7: cancelled status recorded exactly once (got ' .. #recsC .. ')')
test(wait_until(function()
  return chatC.current_request == nil and chatC.status == ''
end, 5000), 'T7: glimmer chat settled after stop')
test(buffer_contains(chatC, 'partial'), 'T7/CONTROL: glimmer buffer retains partial text after stop flush')
test(callback_probe.chunks == 1 and callback_probe.done == 0, 'T7/CONTROL: glimmer saw exactly one chunk callback and no done')

-- Uninstrumented control (plain), identical script.
local chatPC = make_chat('plain', 'PLAIN-CANCEL')
local plain_proved = wait_until(function()
  return builder_queued_text(chatPC) == 'partial' or buffer_contains(chatPC, 'partial')
end, 5000)
test(plain_proved, 'T7/CONTROL: plain first chunk queued/rendered before stop (upstream effect observed)')
local plain_cancel_ok = pcall(function()
  chatPC:stop()
end)
test(plain_cancel_ok, 'T7: Chat:stop() ran without error (plain)')
test(wait_until(function()
  return chatPC.current_request == nil and chatPC.status == ''
end, 5000), 'T7/CONTROL: plain chat settled after stop')
test(buffer_contains(chatPC, 'partial'), 'T7/CONTROL: plain buffer retains partial text after stop flush')
test(#stats.recent(chatPC.bufnr) == 0, 'T7/CONTROL: plain adapter recorded no statistics')

-- ---------------------------------------------------------------------
-- T7b: transport error finalizes as error
-- ---------------------------------------------------------------------

local chatE = make_chat('glimmer', 'GLIMMER-ERR')
test(wait_completed(chatE), 'T7: error request completed through real path')
local recsE = stats.recent(chatE.bufnr)
test(#recsE == 1 and recsE[1].status == 'error', 'T7: error status recorded exactly once')
test(#assistant_contents(chatE) == 0, 'T7: no assistant content fabricated on error')

-- ---------------------------------------------------------------------
-- T10: non-Glimmer adapter unaffected
-- ---------------------------------------------------------------------

local chatP = make_chat('plain', 'PLAIN-1')
test(wait_completed(chatP), 'T10: plain adapter request completed')
test(#stats.recent(chatP.bufnr) == 0, 'T10: no statistics recorded for plain adapter')
test(chatP.adapter.opts.request == nil, 'T10: plain adapter carries no request handler')
local plain_contents = assistant_contents(chatP)
test(#plain_contents == 1 and plain_contents[1] == 'Plain ok', 'T10: plain adapter streaming intact')
test(find_call('PLAIN-1') ~= nil, 'T10: plain adapter reached transport exactly once')

-- ---------------------------------------------------------------------
-- T11: repeated initialization does not duplicate instrumentation
-- ---------------------------------------------------------------------

local calls_before_repeat = #transport.calls
local repeat_chats = {}
for _, p in ipairs({ 'GLIMMER-R1', 'GLIMMER-R2', 'GLIMMER-R3' }) do
  repeat_chats[#repeat_chats + 1] = make_chat('glimmer', p)
end
test(wait_until(function()
  for _, c in ipairs(repeat_chats) do
    if c.current_request ~= nil or c.status ~= '' then
      return false
    end
  end
  return true
end, 8000), 'T11: three freshly resolved glimmer chats completed')
local repeat_ok = true
for _, c in ipairs(repeat_chats) do
  if #stats.recent(c.bufnr) ~= 1 then
    repeat_ok = false
  end
end
test(repeat_ok, 'T11: exactly one record per freshly resolved chat')
test(#transport.calls - calls_before_repeat == 3, 'T11: transport invoked once per request (no recursion, no stacking)')

-- ---------------------------------------------------------------------
-- T12: :GlimmerStats / :GlimmerStatsClear registration and execution,
-- per-chat clearing, non-Glimmer handling, and cleanup on chat close.
-- ---------------------------------------------------------------------

test(vim.fn.exists(':GlimmerStats') == 2, 'T12: :GlimmerStats registered')
test(vim.fn.exists(':GlimmerStatsClear') == 2, 'T12: :GlimmerStatsClear registered')

-- A Glimmer chat with one recorded request.
local chatCmd = make_chat('glimmer', 'GLIMMER-CMD')
test(wait_completed(chatCmd), 'T12: command-test chat completed')
test(#stats.recent(chatCmd.bufnr) == 1, 'T12: one record before command test')

-- Focus the chat buffer, capture printed output, run the commands.
local printed = {}
local real_print = print
print = function(...)
  printed[#printed + 1] = table.concat({ ... }, ' ')
end
vim.api.nvim_set_current_buf(chatCmd.bufnr)
vim.cmd('GlimmerStats')
print = real_print
local report_text = table.concat(printed, '\n')
test(report_text:find('Request statistics', 1, true) ~= nil and report_text:find('status=success', 1, true) ~= nil,
  'T12: :GlimmerStats prints the current chat report')
test(report_text:find('SECRET', 1, true) == nil, 'T12: report contains no sensitive markers')

printed = {}
print = function(...)
  printed[#printed + 1] = table.concat({ ... }, ' ')
end
vim.cmd('GlimmerStatsClear')
print = real_print
test(table.concat(printed, '\n'):find('Cleared 1', 1, true) ~= nil, 'T12: :GlimmerStatsClear reports one removal')
test(#stats.recent(chatCmd.bufnr) == 0, 'T12: :GlimmerStatsClear cleared the current chat')
test(#stats.recent(chat1.bufnr) == 2, 'T12: clearing one chat preserves other chats')

-- Non-Glimmer buffer: graceful message, no crash, no data touched.
printed = {}
print = function(...)
  printed[#printed + 1] = table.concat({ ... }, ' ')
end
vim.api.nvim_set_current_buf(focus_buf)
vim.cmd('GlimmerStats')
vim.cmd('GlimmerStatsClear')
print = real_print
test(table.concat(printed, '\n'):find('Run inside a Glimmer chat', 1, true) ~= nil, 'T12: non-Glimmer buffer handled gracefully')
test(#stats.recent(chat1.bufnr) == 2, 'T12: non-Glimmer commands touched no statistics')

-- Closing a chat permanently drops its retained statistics.
local chatClose = make_chat('glimmer', 'GLIMMER-CLOSE')
test(wait_completed(chatClose), 'T12: close-test chat completed')
test(#stats.recent(chatClose.bufnr) == 1, 'T12: record present before close')
chatClose:close()
test(#stats.recent(chatClose.bufnr) == 0, 'T12: closing a chat clears its statistics')

-- ---------------------------------------------------------------------

print(('--- %d checks, %d failures'):format(checks, fails))
vim.cmd(fails == 0 and 'qa!' or 'cq!')
