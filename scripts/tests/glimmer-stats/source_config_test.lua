-- Source-tree configuration verification for Glimmer statistics.
--
-- Loads the ACTUAL source-tree lua/plugins/codecompanion.lua spec
-- (from the chezmoi source tree, not the deployed copy) and runs its
-- production `init` and `config` functions against the installed
-- CodeCompanion. Transport is mocked at Curl.post only; synthetic
-- credentials only; no provider contact.
--
-- Verifies:
--   * :GlimmerStats / :GlimmerStatsClear are registered by the spec's
--     `init` and are executable (not recreated by this harness).
--   * The production `glimmer` adapter factory (from the spec's
--     `opts`) installs inst.request_handler on the resolved adapter.
--   * A synthetic request through the real Chat path produces
--     statistics visible through :GlimmerStats.
--   * :GlimmerStatsClear removes exactly that chat's statistics.
--   * Non-Glimmer (ollama) adapters remain unaffected.
--
-- Exits nonzero on any failure. Run by scripts/tests/glimmer-stats/run.sh.
-- Requires: the source-tree lua/plugins/codecompanion.lua and its
-- pre-existing dependencies (glimmer_navigation, glimmer_tools,
-- codecompanion_parser) present in the source tree.

local HOME = os.getenv('HOME') or '/home/jon'
-- This checkout (scripts/tests/glimmer-stats/<file> -> the repository root),
-- so the tests also run from a copy such as a dev-podman sandbox.
local REPO_ROOT = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h:h')
local REPO = REPO_ROOT
local LAZY = HOME .. '/.local/share/nvim/lazy'
local LUA_ROOT = REPO .. '/dot_config/nvim/lua'

vim.opt.runtimepath:prepend(REPO .. '/dot_config/nvim')
vim.opt.runtimepath:prepend(LAZY .. '/codecompanion.nvim')
vim.opt.runtimepath:prepend(LAZY .. '/plenary.nvim')
vim.opt.runtimepath:prepend(LAZY .. '/nvim-treesitter')
package.path = LUA_ROOT .. '/?.lua;' .. LUA_ROOT .. '/?/init.lua;' .. package.path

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

local transport = { calls = {}, scripts = {} }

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

-- Returns the last user prompt, the body's reasoning_effort field, and
-- whether any message carries reasoning (it must never be resent).
local function last_user_prompt(request_opts)
  local ok, lines = pcall(vim.fn.readfile, request_opts.body_file)
  if not ok then
    return nil
  end
  local ok2, decoded = pcall(vim.json.decode, table.concat(lines, '\n'))
  if not ok2 or type(decoded) ~= 'table' or type(decoded.messages) ~= 'table' then
    return nil
  end
  local resent = false
  for _, m in ipairs(decoded.messages) do
    resent = resent or m.reasoning ~= nil or m.reasoning_content ~= nil
  end
  for i = #decoded.messages, 1, -1 do
    local m = decoded.messages[i]
    if m.role == 'user' and type(m.content) == 'string' then
      return m.content, decoded.reasoning_effort, resent, decoded.messages, decoded
    end
  end
end

local function fake_post(request_opts)
  local prompt, effort, resent, messages, body = last_user_prompt(request_opts)
  local script = transport.scripts[prompt]
  transport.calls[#transport.calls + 1] = { prompt = prompt, url = request_opts.url, effort = effort, resent = resent, messages = messages, body = body }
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
        request_opts.stream(step.line)
      end
      if step.finish and type(request_opts.callback) == 'function' then
        request_opts.callback({ status = 200, headers = {}, body = '', exit = 0 })
      end
      if i < #script then
        run(i + 1)
      end
    end
    vim.schedule(do_step)
  end
  vim.schedule(function()
    run(1)
  end)
  return job
end

Curl.post = fake_post

-- Synthetic scripts. The Glimmer factory in the source spec reads
-- `api_key` from `file:~/.config/codecompanion/glimmer-api-key`; the
-- harness overrides nothing in the factory, but the transport mock
-- never opens a socket, so no credential file is needed.
transport.scripts['SOURCE-GLIMMER-1'] = {
  { line = content_chunk('Hello ') },
  { line = content_chunk('world') },
  { line = finish_chunk('stop') },
  { line = usage_chunk(1204, 980, 312) },
  { finish = true },
}
transport.scripts['SOURCE-PLAIN-1'] = {
  { line = content_chunk('Plain ok') },
  { line = finish_chunk('stop') },
  { line = usage_chunk(10, 0, 2) },
  { finish = true },
}

-- ---------------------------------------------------------------------
-- Load and run the real source-tree spec.
-- ---------------------------------------------------------------------

local spec = dofile(REPO .. '/dot_config/nvim/lua/plugins/codecompanion.lua')
assert(type(spec) == 'table' and type(spec.init) == 'function' and type(spec.config) == 'function',
  'source spec shape')

-- The spec's `config` calls cc.setup(opts) and then the pre-existing
-- parser-compat wiring. Run it verbatim; failure here is a real
-- source-tree defect, not a harness concern.
local config_ok, config_err = pcall(spec.config, nil, spec.opts)
assert(config_ok, 'source spec config() raised: ' .. tostring(config_err))

-- The spec's `init` registers autocmds and the diagnostic commands,
-- including :GlimmerStats and :GlimmerStatsClear.
local init_ok, init_err = pcall(spec.init)
assert(init_ok, 'source spec init() raised: ' .. tostring(init_err))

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
  return vim.wait(timeout_ms or 8000, cond, 10)
end

local function wait_completed(chat)
  return wait_until(function()
    return chat.current_request == nil and chat.status == ''
  end, 8000)
end

-- ---------------------------------------------------------------------
-- Factory: production glimmer factory installs the handler.
-- ---------------------------------------------------------------------

local cc = require('codecompanion')
local config = require('codecompanion.config')

local resolved = require('codecompanion.adapters').resolve('glimmer')
test(resolved.name == 'glimmer', 'source factory resolves a glimmer adapter')
test(resolved.opts.request == inst.request_handler, 'source factory installs inst.request_handler')
test(inst.install_request_handler(resolved) == inst.request_handler, 'reinstall on resolved adapter is idempotent')
test(config.adapters.http.glimmer ~= nil, 'source factory registered in config.adapters.http')

-- ---------------------------------------------------------------------
-- Commands: registered by the spec's init (not recreated here).
-- ---------------------------------------------------------------------

test(vim.fn.exists(':GlimmerStats') == 2, 'source init registers :GlimmerStats')
test(vim.fn.exists(':GlimmerStatsClear') == 2, 'source init registers :GlimmerStatsClear')

-- ---------------------------------------------------------------------
-- End-to-end through the real Chat path.
-- ---------------------------------------------------------------------

-- Prompt-cache warm-up: <leader>mg (open_chat) sends the chat's prefix
-- once, silently, before the first message. Runs before any other chat
-- exists, as a used Glimmer chat blocks warming.
do
  local glimmer_mod = require('config.glimmer')
  local events = 0
  local au = vim.api.nvim_create_autocmd('User', { pattern = 'CodeCompanionRequest*', callback = function() events = events + 1 end })
  glimmer_mod.open_chat()
  local wchat = cc.buf_get_chat(vim.api.nvim_get_current_buf())
  wait_until(function() return #transport.calls >= 1 end, 3000)
  local warm = transport.calls[1] or {}
  test(#transport.calls == 1 and warm.prompt == '.' and warm.body and warm.body.max_tokens == 1 and warm.body.stream == nil,
    'opening a Glimmer chat sends one non-streaming one-token warm-up request', #transport.calls)
  test(events == 0 and #stats.recent(wchat.bufnr) == 0, 'the warm-up fires no request events and records no statistics', events)
  transport.scripts['SOURCE-WARM-1'] = transport.scripts['SOURCE-GLIMMER-1']
  local n = vim.api.nvim_buf_line_count(wchat.bufnr)
  vim.api.nvim_buf_set_lines(wchat.bufnr, n - 1, n, false, { vim.api.nvim_buf_get_lines(wchat.bufnr, n - 1, n, false)[1] .. 'SOURCE-WARM-1' })
  wchat:submit()
  wait_until(function() return #transport.calls >= 2 end, 3000)
  test(wait_completed(wchat), 'first request after the warm-up completed')
  local real = transport.calls[2] or {}
  local wm, rm = warm.messages or {}, real.messages or {}
  local same = #wm == #rm and #wm > 1 and vim.deep_equal(vim.list_slice(wm, 1, #wm - 1), vim.list_slice(rm, 1, #rm - 1))
  test(real.prompt == 'SOURCE-WARM-1' and same and vim.deep_equal(warm.body.tools, real.body.tools) and warm.body.reasoning_effort == real.body.reasoning_effort,
    'the warm-up matches the first request up to its last message, tools and order included', #wm .. '/' .. #rm)
  test(glimmer_mod.warm_cache(wchat) == false, 'a used chat is not warmed again')
  vim.api.nvim_del_autocmd(au)
  local before = #transport.calls
  glimmer_mod.open_chat()
  vim.wait(400)
  test(#transport.calls == before, 'no warm-up while another Glimmer chat is in use (it would evict that chat\'s cache)')
  local spare = cc.buf_get_chat(vim.api.nvim_get_current_buf())
  wchat:close()
  vim.g.glimmer_warm_cache = false
  local fresh = cc.chat({ params = { adapter = 'glimmer' } })
  test(glimmer_mod.warm_cache(fresh) == false and #transport.calls == before, 'vim.g.glimmer_warm_cache = false disables the warm-up')
  vim.g.glimmer_warm_cache = nil
  test(glimmer_mod.warm_cache(fresh) == true and #transport.calls == before + 1, 'with the used chat closed, a new chat is warmed again')
  fresh:close()
  spare:close()
  transport.calls = {}
end

local chat = cc.chat({ params = { adapter = 'glimmer' }, user_prompt = 'SOURCE-GLIMMER-1', auto_submit = true })
assert(type(chat) == 'table', 'glimmer chat created from source spec')
test(wait_completed(chat), 'source-factory request completed through real Chat path')
test(#transport.calls == 1 and transport.calls[1].prompt == 'SOURCE-GLIMMER-1', 'transport invoked exactly once')
local recs = stats.recent(chat.bufnr)
test(#recs == 1, 'exactly one statistics record (got ' .. #recs .. ')')
local r = recs[1] or {}
test(r.status == 'success' and r.prompt_tokens == 1204 and r.cached_prompt_tokens == 980 and r.generated_tokens == 312,
  'source-factory record has success + tokens')
test(r.finish_reason == 'stop', 'source-factory record has finish reason')
local default_effort = require('config.glimmer').DEFAULT_REASONING_EFFORT
test(default_effort == 'high' and transport.calls[1].effort == default_effort and r.reasoning_effort == default_effort,
  'unset reasoning effort sends and records the configured default')

-- :GlimmerStats, executed against the current (glimmer) buffer, opens
-- the report in a scratch buffer below (long reports overflow messages).
vim.api.nvim_set_current_buf(chat.bufnr)
local chat_win = vim.api.nvim_get_current_win()
local wins_before = #vim.api.nvim_list_wins()
vim.cmd('GlimmerStats')
local report_buf = vim.api.nvim_get_current_buf()
local report_text = table.concat(vim.api.nvim_buf_get_lines(report_buf, 0, -1, false), '\n')
test(report_buf ~= chat.bufnr and #vim.api.nvim_list_wins() == wins_before + 1, ':GlimmerStats opens a new window')
test(vim.bo[report_buf].buftype == 'nofile' and vim.bo[report_buf].bufhidden == 'wipe' and not vim.bo[report_buf].modifiable,
  ':GlimmerStats report is an unmodifiable scratch buffer')
test(vim.fn.maparg('q', 'n', false, true).buffer == 1, ':GlimmerStats report closes with q')
test(report_text:find('Request statistics', 1, true) ~= nil, ':GlimmerStats shows a report')
test(report_text:find('prompt=1204', 1, true) ~= nil and report_text:find('cached=980', 1, true) ~= nil, ':GlimmerStats shows tokens')
test(report_text:find('generated=312', 1, true) ~= nil and report_text:find('finish=stop', 1, true) ~= nil, ':GlimmerStats shows generated + finish')
test(report_text:find('SECRET', 1, true) == nil, ':GlimmerStats output contains no sensitive markers')
vim.cmd('close')
test(not vim.api.nvim_buf_is_valid(report_buf) and vim.api.nvim_get_current_win() == chat_win, 'closing the report wipes it and returns to the chat')

-- :GlimmerStatsClear, executed against the chat buffer.
local printed = {}
local real_print = print
print = function(...)
  printed[#printed + 1] = table.concat({ ... }, ' ')
end
vim.cmd('GlimmerStatsClear')
print = real_print
test(table.concat(printed, '\n'):find('Cleared 1', 1, true) ~= nil, ':GlimmerStatsClear reports one removal')
test(#stats.recent(chat.bufnr) == 0, ':GlimmerStatsClear removed the statistics')

-- Automatic continuation end to end: the first reply has no completion
-- marker, so the Glimmer setup adds its follow-up message and submits it
-- through the real Chat path (parser included); the reply to exactly that
-- message ends with [TASK_COMPLETE], after which nothing more is sent.
local glimmer = require('config.glimmer')
transport.scripts['SOURCE-CONTINUE-1'] = {
  { line = content_chunk('I have the store; still need the request handler.') },
  { line = finish_chunk('stop') },
  { finish = true },
}
transport.scripts[glimmer.CONTINUE_PROMPT] = {
  { line = content_chunk('Traced everything.\n\n[TASK_COMPLETE]') },
  { line = finish_chunk('stop') },
  { finish = true },
}
local before_calls = #transport.calls
local cont = cc.chat({ params = { adapter = 'glimmer' }, user_prompt = 'SOURCE-CONTINUE-1', auto_submit = true })
assert(type(cont) == 'table', 'continuation chat created')
-- Continuation applies to tool-using tasks; mark this turn as one (the
-- mocked transport returns text only). Tool use itself is covered by the
-- rules and live navigation suites.
glimmer.note_tool_use(cont)
local function cont_calls()
  local prompts = {}
  for i = before_calls + 1, #transport.calls do
    prompts[#prompts + 1] = transport.calls[i].prompt
  end
  return prompts
end
vim.wait(8000, function()
  local p = cont_calls()
  return #p >= 2 and cont.current_request == nil
end, 20)
vim.wait(600)
local prompts = cont_calls()
test(#prompts == 2 and prompts[1] == 'SOURCE-CONTINUE-1' and prompts[2] == glimmer.CONTINUE_PROMPT,
  'unmarked reply triggers one follow-up whose text reaches the model intact; [TASK_COMPLETE] stops it (requests: ' .. #prompts .. ')')
local cont_text = table.concat(vim.api.nvim_buf_get_lines(cont.bufnr, 0, -1, false), '\n')
test(cont_text:find('Your last response ended without', 1, true) ~= nil and cont_text:find('[TASK_COMPLETE]', 1, true) ~= nil,
  'the follow-up and the final reply are visible in the chat buffer')
test(#transport.calls == before_calls + 2, 'earlier tool-free chats in this file were not continued')

-- Reasoning effort: set at runtime, read when each request body is built.
transport.scripts['SOURCE-EFFORT-1'] = transport.scripts['SOURCE-GLIMMER-1']
vim.g.glimmer_reasoning_effort = 'low'
local effort_chat = cc.chat({ params = { adapter = 'glimmer' }, user_prompt = 'SOURCE-EFFORT-1', auto_submit = true })
test(wait_completed(effort_chat), 'reasoning-effort request completed')
local effort_call = transport.calls[#transport.calls]
local effort_rec = stats.recent(effort_chat.bufnr)[1] or {}
test(effort_call.prompt == 'SOURCE-EFFORT-1' and effort_call.effort == 'low', 'the request body carries reasoning_effort = low')
test(effort_rec.reasoning_effort == 'low', 'the statistics record the effort the request was sent with')
vim.api.nvim_set_current_buf(effort_chat.bufnr)
vim.cmd 'Glimmer stats'
local effort_report = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '\n')
vim.cmd 'close'
test(effort_report:find('effort=low', 1, true) ~= nil, ':Glimmer stats shows the effort per request')
vim.g.glimmer_reasoning_effort = 'max'
local invalid_body = require('codecompanion.http').merge_body(effort_chat.adapter, { messages = {} })
test(invalid_body.reasoning_effort == default_effort, 'an unsupported level is replaced by the default (the server would reject it)')
vim.g.glimmer_reasoning_effort = 'low'

-- Reasoning: llama.cpp streams `reasoning_content`; it is shown in the
-- chat buffer but never sent back in later requests.
local function reasoning_chunk(text)
  return sse({ choices = { { index = 0, delta = { role = 'assistant', reasoning_content = text }, finish_reason = nil } } })
end
transport.scripts['SOURCE-REASON-1'] = {
  { line = reasoning_chunk('Weighing the store ') },
  { line = reasoning_chunk('against the handler.') },
  { line = content_chunk('First answer.') },
  { line = finish_chunk('stop') },
  { line = usage_chunk(900, 0, 40) },
  { finish = true },
}
transport.scripts['SOURCE-REASON-2'] = transport.scripts['SOURCE-PLAIN-1']
local rchat = cc.chat({ params = { adapter = 'glimmer' }, user_prompt = 'SOURCE-REASON-1', auto_submit = true })
test(wait_completed(rchat), 'reasoning request completed')
local rtext = table.concat(vim.api.nvim_buf_get_lines(rchat.bufnr, 0, -1, false), '\n')
test(rtext:find('Weighing the store against the handler.', 1, true) ~= nil and rtext:find('First answer.', 1, true) ~= nil,
  'streamed reasoning and the answer are both shown in the chat buffer')
local stored
for _, m in ipairs(rchat.messages) do
  if m.role == config.constants.LLM_ROLE and m.content == 'First answer.' then
    stored = m
  end
end
test(stored ~= nil and stored.reasoning ~= nil and tostring(type(stored.reasoning) == 'table' and stored.reasoning.content or stored.reasoning):find('Weighing', 1, true) ~= nil,
  'CodeCompanion stores the reasoning with the answer', vim.inspect(stored and stored.reasoning))
rchat:add_buf_message({ role = config.constants.USER_ROLE, content = 'SOURCE-REASON-2' })
local calls_before = #transport.calls
rchat:submit()
test(wait_until(function() return #transport.calls > calls_before end, 4000) and wait_completed(rchat), 'follow-up request completed')
local follow = transport.calls[#transport.calls]
local has_answer = false
for _, m in ipairs(follow.messages or {}) do
  has_answer = has_answer or m.content == 'First answer.'
end
test(follow.prompt == 'SOURCE-REASON-2' and has_answer and follow.resent == false,
  'the follow-up request resends the earlier answer but not its reasoning')

-- Non-Glimmer adapter (ollama from the source spec): no handler, no records.
local plain = cc.chat({ params = { adapter = 'ollama' }, user_prompt = 'SOURCE-PLAIN-1', auto_submit = true })
assert(type(plain) == 'table', 'ollama chat created from source spec')
test(wait_completed(plain), 'ollama request completed')
test(plain.adapter.opts.request == nil, 'ollama adapter carries no request handler')
test(#stats.recent(plain.bufnr) == 0, 'no statistics recorded for ollama')
test(transport.calls[#transport.calls].prompt == 'SOURCE-PLAIN-1' and transport.calls[#transport.calls].effort == nil,
  'other adapters never send the Glimmer reasoning effort')
vim.g.glimmer_reasoning_effort = nil

-- ---------------------------------------------------------------------

print(('--- %d checks, %d failures'):format(checks, fails))
vim.cmd(fails == 0 and 'qa!' or 'cq!')
