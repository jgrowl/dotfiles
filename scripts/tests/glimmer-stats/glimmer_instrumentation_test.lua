-- Synthetic tests for config.glimmer_instrumentation.
-- Simulated transport only; no model provider contact.
-- Run by scripts/tests/glimmer-stats/run.sh (or directly with
-- `timeout 60 nvim --headless --clean -l`).
local HOME = os.getenv('HOME') or '/home/jon'
-- This checkout (scripts/tests/glimmer-stats/<file> -> the repository root),
-- so the tests also run from a copy such as a dev-podman sandbox.
local REPO_ROOT = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h:h')
local LUA_ROOT = REPO_ROOT .. '/dot_config/nvim/lua'
package.path = LUA_ROOT .. '/?.lua;' .. LUA_ROOT .. '/?/init.lua;' .. package.path

local stats = require('config.glimmer_stats')
local inst = require('config.glimmer_instrumentation')

local fails, checks = 0, 0
local function test(cond, msg)
  checks = checks + 1
  if cond then
    print(('ok   %s'):format(msg))
  else
    fails = fails + 1
    print(('FAIL %s'):format(msg))
  end
end

local now_value = 1000.0
local function clock() return now_value end
local function decode(s) return vim.json.decode(s, { luanil = { object = true } }) end

-- Fake transport: captures callbacks, returns a handle.
local function fake_send(calls)
  return function(payload, opts)
    local call = { payload = payload, opts = opts, cancel_calls = 0 }
    calls[#calls + 1] = call
    local handle = {
      id = opts.id or 'req-fake',
      job = { fake = true },
      cancel = function()
        call.cancel_calls = call.cancel_calls + 1
        return 'cancel-return'
      end,
      status = function() return 'pending' end,
    }
    return handle
  end
end

local function chunk(obj)
  return 'data: ' .. vim.json.encode(obj)
end

local function sse_content(text)
  return chunk({ choices = { { delta = { content = text } } } })
end

local function sse_finish(reason)
  return chunk({ choices = { { delta = {}, finish_reason = reason } } })
end

local function sse_usage(prompt, cached, generated)
  return chunk({
    choices = {},
    usage = {
      prompt_tokens = prompt,
      completion_tokens = generated,
      prompt_tokens_details = { cached_tokens = cached },
    },
  })
end

-- 1. Normal streaming completion, usage chunk after finish_reason.
do
  stats.clear(101)
  now_value = 1000.0
  local calls = {}
  local wrapped = inst.wrap_send(fake_send(calls), { stats = stats, now = clock, decode = decode })
  local payload = { messages = { { role = 'user', content = 'SECRET PROMPT' } } }
  local handle = wrapped(payload, { bufnr = 101, id = 'req-1' })
  local o = calls[1].opts
  test(calls[1].payload == payload, 'payload passed through unchanged')
  test(o.bufnr == 101, 'opts fields preserved')
  test(handle.id == 'req-1' and handle.job.fake, 'handle id/job preserved')

  local r1 = o.on_chunk(sse_content('Hello SECRET RESPONSE'), { id = 'req-1' })
  test(r1 == nil, 'chunk handler returns nil when no original')
  o.on_chunk(sse_finish('stop'), { id = 'req-1' })
  now_value = 1002.0
  o.on_chunk(sse_usage(1204, 980, 312), { id = 'req-1' })
  now_value = 1003.5
  local done_ret = o.on_done(nil, { id = 'req-1' })
  test(done_ret == nil, 'done handler returns nil when no original')

  local recs = stats.recent(101)
  test(#recs == 1, 'one merged record for request (got ' .. #recs .. ')')
  local r = recs[1]
  test(r.request_id == 'req-1' and r.status == 'success', 'id and success status')
  test(r.prompt_tokens == 1204 and r.cached_prompt_tokens == 980 and r.generated_tokens == 312, 'token counts')
  test(r.finish_reason == 'stop', 'finish reason')
  test(r.streaming_chunks == 3 and r.decoded_chunks == 3, 'chunk counters')
  test(r.duration_ms == 3500, 'duration from clock (got ' .. tostring(r.duration_ms) .. ')')
  test(r.tokens_per_second and math.abs(r.tokens_per_second - 312 / 3.5) < 1e-9, 'tokens/sec derived')
  test(r.tool_call_deltas == nil, 'no tool deltas flagged')
  local blob = vim.json.encode(r)
  test(not blob:find('SECRET', 1, true) and not blob:find('Hello', 1, true), 'no prompt/response text retained')
end

-- 2. Tool calls: deltas only flagged, arguments discarded; original callback return preserved.
do
  stats.clear(102)
  now_value = 2000.0
  local calls = {}
  local wrapped = inst.wrap_send(fake_send(calls), { stats = stats, now = clock, decode = decode })
  wrapped({}, {
    bufnr = 102,
    on_chunk = function(data, meta) return 'chunk-ret' end,
    on_done = function(data, meta) return 'done-ret' end,
  })
  local o = calls[1].opts
  local tc = chunk({
    choices = {
      {
        delta = {
          tool_calls = {
            { index = 0, id = 'call_1', ['function'] = { name = 'read_file', arguments = '{"filepath":"SECRET_ARGS"}' } },
          },
        },
        finish_reason = 'tool_calls',
      },
    },
  })
  test(o.on_chunk(tc, { id = 'tc-1' }) == 'chunk-ret', 'original on_chunk return preserved')
  o.on_chunk(sse_usage(50, 0, 12), { id = 'tc-1' })
  now_value = 2001.0
  test(o.on_done(nil, { id = 'tc-1' }) == 'done-ret', 'original on_done return preserved')
  local r = stats.recent(102)[1]
  test(r and r.tool_call_deltas == true, 'tool_call_deltas flagged')
  test(r and r.finish_reason == 'tool_calls' and r.status == 'success', 'tool finish + success')
  local blob = vim.json.encode(r)
  test(not blob:find('SECRET_ARGS', 1, true) and not blob:find('read_file', 1, true), 'no tool name/arguments retained')
end

-- 3. Cancellation via handle; late on_done ignored.
do
  stats.clear(103)
  now_value = 3000.0
  local calls = {}
  local wrapped = inst.wrap_send(fake_send(calls), { stats = stats, now = clock, decode = decode })
  local handle = wrapped({}, { bufnr = 103, on_done = function() return 'late' end })
  local o = calls[1].opts
  o.on_chunk(sse_content('partial'), { id = 'c-1' })
  now_value = 3000.25
  local cret = handle.cancel()
  test(cret == 'cancel-return' and calls[1].cancel_calls == 1, 'cancel delegates and returns original result')
  o.on_done(nil, { id = 'c-1' }) -- late, must not rewrite status
  local r = stats.recent(103)[1]
  test(r and r.status == 'cancelled', 'cancelled status wins over late on_done')
  test(r and r.duration_ms == 250, 'cancel duration (got ' .. tostring(r and r.duration_ms) .. ')')
end

-- 4. Malformed / wrong-typed metadata: no crash, original handlers still run, success kept.
do
  stats.clear(104)
  now_value = 4000.0
  local calls = {}
  local wrapped = inst.wrap_send(fake_send(calls), { stats = stats, now = clock, decode = decode })
  local seen = {}
  wrapped({}, {
    bufnr = 104,
    on_chunk = function(data, meta) seen[#seen + 1] = data; return 'ok' end,
    on_error = function(err, meta) return 'err-ret' end,
  })
  local o = calls[1].opts
  test(o.on_chunk('data: {not json', { id = 'm-1' }) == 'ok', 'malformed chunk still reaches original')
  o.on_chunk(chunk({ choices = { { delta = {}, finish_reason = 42 } }, usage = { prompt_tokens = 'lots', completion_tokens = -5 } }), { id = 'm-1' })
  o.on_chunk(chunk({ usage = { prompt_tokens = 10.9, completion_tokens = 3 } }), { id = 'm-1' })
  o.on_chunk(12345, { id = 'm-1' }) -- non-string chunk
  o.on_done(nil, { id = 'm-1' })
  local r = stats.recent(104)[1]
  test(r and r.status == 'success', 'malformed metadata does not break success')
  test(r and r.prompt_tokens == 10 and r.generated_tokens == 3, 'valid counts kept, bad types dropped (got prompt=' .. tostring(r and r.prompt_tokens) .. ')')
  test(r and r.finish_reason == nil, 'non-string finish_reason dropped')
  test(r and r.streaming_chunks == 3, 'only string chunks counted (got ' .. tostring(r and r.streaming_chunks) .. ')')
  test(r and r.decoded_chunks == 2, 'only decodable chunks counted (got ' .. tostring(r and r.decoded_chunks) .. ')')
  test(#seen == 4, 'original handler saw every chunk')
end

-- 5. on_error: error status, original return preserved, late on_done ignored.
do
  stats.clear(105)
  local calls = {}
  local wrapped = inst.wrap_send(fake_send(calls), { stats = stats, now = clock, decode = decode })
  wrapped({}, {
    bufnr = 105,
    on_error = function(err, meta) return 'handled:' .. err.message end,
    on_done = function() return 'should-not-record' end,
  })
  local o = calls[1].opts
  o.on_chunk(sse_content('x'), { id = 'e-1' })
  test(o.on_error({ message = 'boom SECRET', stderr = 'SECRET' }, { id = 'e-1' }) == 'handled:boom SECRET', 'original on_error return preserved')
  o.on_done(nil, { id = 'e-1' })
  local r = stats.recent(105)[1]
  test(r and r.status == 'error', 'error status, late on_done ignored')
  test(r and not vim.json.encode(r):find('SECRET', 1, true), 'error body not retained')
end

-- 6. HTTP >= 400 delivered via on_done (defensive classification).
do
  stats.clear(106)
  local calls = {}
  local wrapped = inst.wrap_send(fake_send(calls), { stats = stats, now = clock, decode = decode })
  wrapped({}, { bufnr = 106 })
  local o = calls[1].opts
  o.on_done({ status = 429, body = vim.json.encode({ choices = { { message = { content = 'x' }, finish_reason = 'stop' } }, usage = { prompt_tokens = 5, completion_tokens = 1 } }) }, { id = 'h-1' })
  local r = stats.recent(106)[1]
  test(r and r.status == 'error', 'HTTP 429 via on_done recorded as error')
  test(r and r.prompt_tokens == 5 and r.finish_reason == 'stop', 'response-table metadata still extracted')
end

-- 7. Non-streaming on_done response table.
do
  stats.clear(107)
  now_value = 5000.0
  local calls = {}
  local wrapped = inst.wrap_send(fake_send(calls), { stats = stats, now = clock, decode = decode })
  wrapped({}, { bufnr = 107 })
  local o = calls[1].opts
  now_value = 5000.5
  o.on_done({
    status = 200,
    body = vim.json.encode({
      choices = { { message = { content = 'done' }, finish_reason = 'length' } },
      usage = { prompt_tokens = 100, completion_tokens = 40, prompt_tokens_details = { cached_tokens = 25 } },
    }),
  }, { id = 'ns-1' })
  local r = stats.recent(107)[1]
  test(r and r.status == 'success' and r.finish_reason == 'length', 'non-streaming success + finish')
  test(r and r.prompt_tokens == 100 and r.cached_prompt_tokens == 25 and r.generated_tokens == 40, 'non-streaming usage')
  test(r and r.streaming_chunks == nil, 'non-streaming response not counted as chunks')
end

-- 8. Concurrent requests: interleaved chunks stay isolated by request id.
do
  stats.clear(108)
  now_value = 6000.0
  local calls = {}
  local wrapped = inst.wrap_send(fake_send(calls), { stats = stats, now = clock, decode = decode })
  local h1 = wrapped({}, { bufnr = 108, id = 'A' })
  local h2 = wrapped({}, { bufnr = 108, id = 'B' })
  local o1, o2 = calls[1].opts, calls[2].opts
  o1.on_chunk(sse_content('a1'), { id = 'A' })
  o2.on_chunk(sse_content('b1'), { id = 'B' })
  o1.on_chunk(sse_usage(10, 0, 1), { id = 'A' })
  o2.on_chunk(sse_usage(20, 5, 2), { id = 'B' })
  o1.on_chunk(sse_finish('stop'), { id = 'A' })
  o2.on_chunk(sse_finish('stop'), { id = 'B' })
  now_value = 6001.0
  o1.on_done(nil, { id = 'A' })
  now_value = 6002.0
  o2.on_done(nil, { id = 'B' })
  local recs = stats.recent(108)
  test(#recs == 2, 'two concurrent records (got ' .. #recs .. ')')
  local by_id = {}
  for _, r in ipairs(recs) do by_id[r.request_id] = r end
  test(by_id.A and by_id.A.prompt_tokens == 10 and by_id.A.streaming_chunks == 3, 'request A isolated')
  test(by_id.B and by_id.B.prompt_tokens == 20 and by_id.B.cached_prompt_tokens == 5 and by_id.B.streaming_chunks == 3, 'request B isolated')
end

-- 9. Stats failures never interrupt requests.
do
  local broken = { record = function() error('stats down') end, now = clock }
  local calls = {}
  local wrapped = inst.wrap_send(fake_send(calls), { stats = broken, now = clock, decode = decode })
  local ok, handle = pcall(wrapped, {}, { bufnr = 109, on_chunk = function() return 'c' end })
  test(ok and handle ~= nil, 'send succeeds with broken stats')
  local ok2, ret = pcall(calls[1].opts.on_chunk, sse_content('x'), { id = 'x' })
  test(ok2 and ret == 'c', 'chunk handler runs with broken stats')
  local ok3 = pcall(calls[1].opts.on_done, nil, { id = 'x' })
  test(ok3, 'done handler runs with broken stats')
end

-- 10. wrap_client: send instrumented, send_sync delegated unchanged, original untouched.
do
  stats.clear(110)
  local sync_calls = 0
  local client = {
    send = function(self, payload, opts)
      local h = { id = 'cc-1', job = {}, cancel = function() return true end, status = function() return 'success' end }
      local orig_chunk = opts.on_chunk
      opts.on_chunk = function(data, meta) return orig_chunk and orig_chunk(data, meta) end
      return h
    end,
    send_sync = function(self, payload, opts) sync_calls = sync_calls + 1; return { status = 200 }, nil end,
  }
  local wrapped = inst.wrap_client(client, { stats = stats, now = clock, decode = decode })
  local handle = wrapped:send({}, { bufnr = 110 })
  test(handle.id == 'cc-1' and handle:status() == 'success', 'wrap_client handle delegates id/status')
  local resp, err = wrapped:send_sync({}, {})
  test(sync_calls == 1 and resp.status == 200 and err == nil, 'send_sync delegated unchanged')
  test(type(client.send) == 'function' and client.send ~= wrapped.send, 'original client not mutated')
  test(inst.wrap_client(nil) == nil, 'nil client passes through')
end

-- 11. extract_usage / extract_finish_reason helpers, incl. malformed input.
do
  test(inst.extract_usage(sse_usage(7, 2, 3), decode).prompt_tokens == 7, 'extract_usage from SSE chunk')
  test(inst.extract_finish_reason(sse_finish('stop'), decode) == 'stop', 'extract_finish_reason from SSE chunk')
  test(inst.extract_usage('{bad', decode) == nil, 'extract_usage malformed -> nil')
  test(inst.extract_usage({ status = 200, body = vim.json.encode({ usage = { prompt_tokens = 9, completion_tokens = 1 } }) }, decode).generated_tokens == 1, 'extract_usage from response table')
  test(inst.extract_finish_reason(nil, decode) == nil, 'extract_finish_reason nil input -> nil')
end

-- 12. request_handler: exception-safe delegation, no recursion, no
-- duplication, stats failures cannot interrupt the request.
do
  -- Fake client whose `request` method stands in for the default
  -- Client:request: it captures actions and returns a job.
  local function make_client(captured)
    local client = { adapter = { opts = { stream = true } } }
    function client:request(payload, actions, opts)
      captured[#captured + 1] = { payload = payload, actions = actions, opts = opts }
      return {
        id = 'job-1',
        shutdown_calls = 0,
        shutdown = function(self)
          self.shutdown_calls = self.shutdown_calls + 1
          return 'shutdown-ret'
        end,
      }
    end
    return client
  end

  stats.clear(201)
  now_value = 7000.0
  local captured = {}
  local client = make_client(captured)
  inst.install_request_handler(client.adapter)
  test(client.adapter.opts.request == inst.request_handler, 'install_request_handler installs the production handler')
  test(inst.install_request_handler(client.adapter) == inst.request_handler, 'duplicate install is idempotent')
  test(client.adapter.opts.request == inst.request_handler, 'handler not stacked on duplicate install')

  local seen = {}
  local job = inst.request_handler(client, { messages = {} }, {
    callback = function(err, data)
      seen[#seen + 1] = data
      return 'orig-ret'
    end,
    done = function()
      seen[#seen + 1] = 'DONE'
    end,
  }, { id = 'rh-1', bufnr = 201 })
  test(#captured == 1, 'default request implementation invoked exactly once')
  test(client.adapter.opts.request == inst.request_handler, 'handler restored after delegation')
  test(job.shutdown_calls == 0, 'job returned to caller')

  -- Original callback return values are preserved through the wrap.
  local ret = captured[1].actions.callback(nil, sse_content('Hi'))
  test(ret == 'orig-ret' and seen[1] == sse_content('Hi'), 'original callback return preserved')
  captured[1].actions.callback(nil, sse_finish('stop'))
  captured[1].actions.callback(nil, sse_usage(1204, 980, 312))
  captured[1].actions.done()
  vim.schedule(function()
    local r = stats.recent(201)[1]
    test(r and r.request_id == 'rh-1' and r.status == 'success', 'request_handler records success')
    test(r and r.prompt_tokens == 1204 and r.cached_prompt_tokens == 980 and r.generated_tokens == 312, 'request_handler extracts usage')
    test(r and r.finish_reason == 'stop' and r.streaming_chunks == 3, 'request_handler finish + chunk counters')
    -- The deferred success finalization has already run by this
    -- point (the wait at the end of section 12), so this job is
    -- terminal-success; shutdown must delegate but not rewrite it.
    test(job.shutdown(job) == 'shutdown-ret' and job.shutdown_calls == 1, 'shutdown delegates and returns original result')
    test(stats.recent(201)[1] and stats.recent(201)[1].status == 'success', 'shutdown does not rewrite a terminal success (first terminal event wins)')

    -- Cancellation before completion: a fresh request whose shutdown
    -- runs before any `done` finalization must record 'cancelled'.
    local cancel_captured = {}
    local cancel_client = make_client(cancel_captured)
    inst.install_request_handler(cancel_client.adapter)
    local cancel_job = inst.request_handler(cancel_client, {}, { callback = function() end }, { id = 'rh-cancel', bufnr = 204 })
    cancel_captured[1].callback(nil, sse_content('partial'))
    test(cancel_job.shutdown(cancel_job) == 'shutdown-ret', 'cancel shutdown delegates')
    test(stats.recent(204)[1] and stats.recent(204)[1].status == 'cancelled', 'pre-completion shutdown finalizes as cancelled')

    -- Exception-safe restoration: delegation raises, handler restored.
    local raising = make_client({})
    function raising:request()
      error('upstream boom')
    end
    inst.install_request_handler(raising.adapter)
    local ok, err = pcall(inst.request_handler, raising, {}, { callback = function() end }, { id = 'rh-2', bufnr = 201 })
    test(not ok and tostring(err):find('upstream boom', 1, true) ~= nil, 'delegation error propagates unchanged')
    test(raising.adapter.opts.request == inst.request_handler, 'handler restored even when delegation raises')

    -- Foreign handlers are preserved.
    local foreign = { adapter = { opts = { request = function() return 'foreign' end } } }
    test(inst.install_request_handler(foreign.adapter) == nil, 'foreign request handler not replaced')
    test(foreign.adapter.opts.request() == 'foreign', 'foreign handler still installed')
    test(inst.install_request_handler(nil) == nil and inst.install_request_handler({}) == nil, 'invalid adapters rejected')
  end)
end

-- 13. format_report: measured zero vs unavailable, all fields.
do
  stats.clear(202)
  stats.record(202, { request_id = 'fr-1', status = 'success', prompt_tokens = 1000, cached_prompt_tokens = 250,
    generated_tokens = 42, finish_reason = 'stop', streaming_chunks = 4, decoded_chunks = 4,
    tool_call_deltas = false, started_at = 10, ended_at = 11 })
  stats.record(202, { request_id = 'fr-2', status = 'cancelled', prompt_tokens = 0, cached_prompt_tokens = 0,
    generated_tokens = 0, finish_reason = 'length', streaming_chunks = 1, decoded_chunks = 0 })
  local report = inst.format_report(202)
  test(report:find('id=fr-1', 1, true) ~= nil and report:find('status=success', 1, true) ~= nil, 'report shows id and status')
  test(report:find('prompt=1000', 1, true) ~= nil and report:find('cached=250', 1, true) ~= nil, 'report shows prompt and cached tokens')
  test(report:find('(25%)', 1, true) ~= nil, 'report shows cached percent')
  test(report:find('uncached=750', 1, true) ~= nil, 'report shows uncached')
  test(report:find('generated=42', 1, true) ~= nil and report:find('duration=1000.0', 1, true) ~= nil, 'report shows generated and duration')
  test(report:find('end_to_end_tok/s=42', 1, true) ~= nil, 'report shows end-to-end tokens/sec')
  test(report:find('prompt_processing=-ms (- tok/s) generation=-ms (- tok/s)', 1, true) ~= nil, 'report shows unmeasured phase split as -')
  test(report:find('finish=stop', 1, true) ~= nil and report:find('chunks=4/4', 1, true) ~= nil, 'report shows finish and chunks')
  test(report:find('tool_call_deltas=no', 1, true) ~= nil, 'report shows tool_call_deltas')
  test(report:find('prompt=0', 1, true) ~= nil and report:find('cached=0', 1, true) ~= nil and report:find('generated=0', 1, true) ~= nil, 'report distinguishes measured zero')
  -- prompt_tokens = 0 makes cached_percent undefined, so it shows '-';
  -- the zero cached count still yields a defined uncached value of 0.
  test(report:find('(-%)', 1, true) ~= nil and report:find('uncached=0', 1, true) ~= nil, 'report shows undefined percent as - and uncached=0')
  local zero_cached = inst.format_report(202)
  test(zero_cached:find('uncached=0', 1, true) ~= nil, 'report keeps uncached for measured-zero rows')
  test(report:find('duration=-', 1, true) ~= nil, 'report shows unavailable duration as -')
  test(inst.format_report(99999):find('No request statistics recorded', 1, true) ~= nil, 'empty report handled')
  -- Totals: sums of measured values only, partial sums marked, growth first->last.
  test(report:find('Totals: requests=2 tool_call_requests=0 generated_total=42 reasoning_tokens_total≈- uncached_total=750 duration_total_ms=1000 (1/2) prompt_processing_total_ms=- generation_total_ms=- prompt_growth=1000->0', 1, true) ~= nil,
    'report totals generated, uncached, partial duration and prompt growth')
  test(not report:find('older dropped', 1, true), 'no eviction note while all records are retained')
  stats.clear(203)
  for i = 1, stats.MAX_PER_CHAT + 3 do
    stats.record(203, { request_id = 'ev-' .. i, prompt_tokens = 100 + i, cached_prompt_tokens = 100, generated_tokens = 1,
      tool_call_deltas = i % 2 == 0, duration_ms = 10 })
  end
  local evicted = inst.format_report(203)
  local n = stats.MAX_PER_CHAT
  local even = 0
  for i = 4, n + 3 do
    if i % 2 == 0 then even = even + 1 end
  end
  test(evicted:find(string.format('Totals: requests=%d (plus 3 older dropped; totals cover retained only) tool_call_requests=%d generated_total=%d', n, even, n), 1, true) ~= nil,
    'report totals note evicted records: ' .. evicted:match('Totals:[^\n]*'))
  test(evicted:find('prompt_growth=104->' .. (100 + n + 3), 1, true) ~= nil, 'prompt growth spans retained records')
  stats.clear(203)
  -- Tool line: totals, repeats and per-tool counts ordered by frequency.
  stats.record_tool(202, 'read_numbered', true, 'a')
  stats.record_tool(202, 'run_command', false, 'b')
  stats.record_tool(202, 'run_command', false, 'b')
  stats.record_tool(202, 'read_numbered', true, 'c')
  stats.record_tool(202, 'code_nav', true, 'd')
  local with_tools = inst.format_report(202)
  stats.record_tool_output(202, 'read_numbered', 2048)
  stats.record_tool_output(202, 'read_numbered', 1024)
  with_tools = inst.format_report(202)
  test(with_tools:find('Tools: calls=5 failed=2 repeated_identical=1 repeated_after_failure=1 output=3.0 KB | read_numbered=2 [3.0 KB, max 2.0 KB] run_command=2(2 failed) code_nav=1', 1, true) ~= nil,
    'report shows tool tallies: ' .. tostring(with_tools:match('Tools:[^\n]*')))
  stats.clear(202)
  -- Phase split from the first streamed output: role-only and
  -- usage-only chunks do not count as output.
  do
    stats.clear(205)
    now_value = 2000.0
    local calls = {}
    local wrapped = inst.wrap_send(fake_send(calls), { stats = stats, now = clock, decode = decode })
    wrapped({}, { bufnr = 205, id = 'ps-1' })
    local o = calls[1].opts
    now_value = 2001.0
    o.on_chunk(chunk({ choices = { { delta = { role = 'assistant' } } } }), { id = 'ps-1' })
    now_value = 2004.0
    o.on_chunk(sse_content('first'), { id = 'ps-1' })
    now_value = 2005.0
    o.on_chunk(sse_content('second'), { id = 'ps-1' })
    now_value = 2006.0
    o.on_chunk(sse_usage(10000, 2000, 101), { id = 'ps-1' })
    o.on_done(nil, { id = 'ps-1' })
    local r = stats.recent(205)[1]
    test(r.prefill_ms == 4000, 'prompt processing ends at the first output chunk, not the role chunk (got ' .. tostring(r.prefill_ms) .. ')')
    test(r.prefill_tokens_per_second == 2000, 'prompt processing rate uses uncached tokens (got ' .. tostring(r.prefill_tokens_per_second) .. ')')
    test(r.generation_ms == 2000 and r.generation_tokens_per_second == 50, 'generation rate excludes the first token (got ' .. tostring(r.generation_tokens_per_second) .. ')')
    test(math.abs(r.tokens_per_second - 101 / 6) < 1e-9, 'end-to-end rate unchanged')
    local rep = inst.format_report(205)
    test(rep:find('prompt_processing=4000.0ms (2000.0 tok/s) generation=2000.0ms (50.0 tok/s)', 1, true) ~= nil, 'report shows phase split')
    test(rep:find('prompt_processing_total_ms=4000 generation_total_ms=2000', 1, true) ~= nil, 'totals include phase split')
    stats.record(205, { request_id = 'ps-1', cached_prompt_tokens = 9100 })
    test(inst.format_report(205):find('prompt_processing=4000.0ms (- tok/s) generation=2000.0ms (50.0 tok/s)', 1, true) ~= nil,
      'prompt-processing rate hidden below 1000 uncached tokens')
    stats.clear(205)
    stats.clear(206)
    now_value = 3000.0
    calls = {}
    wrapped = inst.wrap_send(fake_send(calls), { stats = stats, now = clock, decode = decode })
    wrapped({}, { bufnr = 206, id = 'ps-2' })
    now_value = 3002.0
    calls[1].opts.on_chunk(chunk({ choices = { { delta = { tool_calls = { { index = 0, id = 't', ['function'] = { name = 'x', arguments = '' } } } } } } }), { id = 'ps-2' })
    now_value = 3003.0
    calls[1].opts.on_done(nil, { id = 'ps-2' })
    test(stats.recent(206)[1].prefill_ms == 2000, 'a tool-call delta counts as first output')
    test(inst.format_report(206):find('prompt_processing=2000.0ms (- tok/s) generation=1000.0ms (- tok/s)', 1, true) ~= nil,
      'phase rates hidden for small samples (no usage; under 100 generated tokens)')
    stats.clear(206)
  end
  -- Generated output split: reasoning, answer and tool-call characters
  -- are counted (lengths only) and reasoning tokens estimated.
  do
    stats.clear(207)
    now_value = 4000.0
    local calls = {}
    local wrapped = inst.wrap_send(fake_send(calls), { stats = stats, now = clock, decode = decode })
    wrapped({}, { bufnr = 207, id = 'rs-1' })
    local o = calls[1].opts
    o.on_chunk(chunk({ choices = { { delta = { reasoning_content = string.rep('r', 600) .. 'SECRET THOUGHT' } } } }), { id = 'rs-1' })
    o.on_chunk(chunk({ choices = { { delta = { reasoning_content = string.rep('r', 186) } } } }), { id = 'rs-1' })
    o.on_chunk(chunk({ choices = { { delta = { content = string.rep('a', 150) } } } }), { id = 'rs-1' })
    o.on_chunk(chunk({ choices = { { delta = { tool_calls = { { index = 0, ['function'] = { name = 'grep', arguments = string.rep('x', 46) } } } } } } }), { id = 'rs-1' })
    o.on_chunk(sse_usage(5000, 4000, 250), { id = 'rs-1' })
    now_value = 4010.0
    o.on_done(nil, { id = 'rs-1' })
    local r = stats.recent(207)[1]
    test(r.reasoning_chars == 800 and r.content_chars == 150 and r.tool_call_chars == 50, 'output characters counted by kind (got '
      .. tostring(r.reasoning_chars) .. '/' .. tostring(r.content_chars) .. '/' .. tostring(r.tool_call_chars) .. ')')
    test(r.reasoning_share == 0.8, 'reasoning share of generated characters')
    local rep7 = inst.format_report(207)
    test(rep7:find('output_chars=answer:150/reasoning:800/tool_args:50 reasoning_tokens≈200', 1, true) ~= nil, 'report shows output split and reasoning token estimate')
    test(rep7:find('reasoning_tokens_total≈200', 1, true) ~= nil, 'totals include the reasoning token estimate')
    test(not vim.inspect(stats.recent(207)):find('SECRET', 1, true) and not rep7:find('SECRET', 1, true), 'reasoning text is never stored or shown')
    stats.clear(207)
  end
  stats.record_tool(204, 'grep_numbered', true, 'x')
  test(inst.format_report(204):find('No request statistics recorded for this chat.\nTools: calls=1', 1, true) ~= nil, 'tool tallies shown without request records')
  test(inst.format_tools(nil) == nil, 'no tool line without tallies')
  stats.clear(204)
end

-- 14. request_handler: statistics collection failure cannot interrupt the request.
do
  local broken_stats = { record = function() error('stats down') end, now = clock }
  -- Point the handler at the broken store by injecting it through the
  -- module-level default is not possible; instead verify the handler
  -- still delegates and returns the job when recording fails by
  -- temporarily shadowing the real store's record.
  local real_record = stats.record
  stats.record = function() error('stats down') end
  local captured = {}
  local client = { adapter = { opts = { stream = true } } }
  function client:request(payload, actions, opts)
    captured[#captured + 1] = actions
    return { shutdown = function() return true end }
  end
  inst.install_request_handler(client.adapter)
  local job_ok, job = pcall(inst.request_handler, client, {}, { callback = function() return 'c' end }, { id = 'bf-1', bufnr = 203 })
  stats.record = real_record
  test(job_ok and type(job) == 'table', 'request succeeds when stats recording fails')
  test(captured[1].callback(nil, sse_content('x')) == 'c', 'original callback still runs when stats fail')
  test(client.adapter.opts.request == inst.request_handler, 'handler restored after stats failure')
end

-- Wait for the deferred assertions in section 12, then finish.
vim.wait(200, function() return false end, 10)
print(('--- %d checks, %d failures'):format(checks, fails))
if fails > 0 then vim.cmd('cquit 1') else vim.cmd('quit') end
