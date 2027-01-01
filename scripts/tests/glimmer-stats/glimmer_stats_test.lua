-- Isolated synthetic validation for config.glimmer_stats.
-- No provider contact, no network. Run by scripts/tests/glimmer-stats/run.sh
-- (or directly with `timeout 60 nvim --headless --clean -l`).

local HOME = os.getenv('HOME') or '/home/jon'
-- This checkout (scripts/tests/glimmer-stats/<file> -> the repository root),
-- so the tests also run from a copy such as a dev-podman sandbox.
local REPO_ROOT = vim.fn.fnamemodify(debug.getinfo(1, 'S').source:sub(2), ':p:h:h:h:h')
local LUA_ROOT = REPO_ROOT .. '/dot_config/nvim/lua'

package.path = LUA_ROOT .. '/?.lua;' .. package.path
vim.opt.runtimepath:prepend(REPO_ROOT .. '/dot_config/nvim')

local stats = require('config.glimmer_stats')

local checks, passed, failed = 0, 0, 0

local function fail(name, detail)
  failed = failed + 1
  print(('FAIL  %s%s'):format(name, detail and (' -- ' .. detail) or ''))
end

local function ok(name, cond, detail)
  checks = checks + 1
  if cond then
    passed = passed + 1
    print(('ok    %s'):format(name))
  else
    fail(name, detail)
  end
end

local function eq(name, expected, actual)
  ok(name, expected == actual, ('expected %s, got %s'):format(vim.inspect(expected), vim.inspect(actual)))
end

local function is_nil(name, actual)
  ok(name, actual == nil, ('expected nil, got %s'):format(vim.inspect(actual)))
end

local function approx(name, expected, actual, eps)
  eps = eps or 1e-9
  ok(name, type(actual) == 'number' and math.abs(actual - expected) <= eps,
    ('expected ~%s, got %s'):format(expected, vim.inspect(actual)))
end

local function run(name, fn)
  local ok_call, err = pcall(fn)
  if not ok_call then
    failed = failed + 1
    print(('FAIL  %s -- raised: %s'):format(name, tostring(err)))
  end
end

local function by_id(chat, id)
  for _, r in ipairs(stats.recent(chat)) do
    if r.request_id == id then return r end
  end
  return nil
end

local function contains(s, needle)
  return type(s) == 'string' and s:find(needle, 1, true) ~= nil
end

-- 1. Retention limit
run('retention-limit', function()
  eq('MAX_PER_CHAT is 50', 50, stats.MAX_PER_CHAT)
  local chat = 'retention'
  for i = 1, 51 do
    stats.record(chat, { request_id = 'req-' .. i, status = 'success', generated_tokens = i })
  end
  eq('retention: nothing dropped below the limit', 1, stats.dropped(chat))
  stats.record(chat, { request_id = 'req-52', status = 'success', generated_tokens = 52 })
  local recs = stats.recent(chat)
  eq('retention: 52 records keep 50', 50, #recs)
  eq('retention: oldest dropped (first is req-3)', 'req-3', recs[1].request_id)
  eq('retention: newest kept (last is req-52)', 'req-52', recs[#recs].request_id)
  eq('retention: evictions counted', 2, stats.dropped(chat))
  stats.record(chat, { request_id = 'req-52', generated_tokens = 99 })
  eq('retention: merging a retained id evicts nothing', 2, stats.dropped(chat))
  local limited = stats.recent(chat, 2)
  eq('recent limit 2 returns 2', 2, #limited)
  eq('recent limit 2 first is req-51', 'req-51', limited[1].request_id)
  eq('clear removes retained records', 50, stats.clear(chat))
  eq('clear resets the eviction count', 0, stats.dropped(chat))
  eq('unknown chat has no evictions', 0, stats.dropped('never-seen'))
end)

-- 2. Independent chats
run('independent-chats', function()
  stats.record('chat-a', { request_id = 'a1', prompt_tokens = 100 })
  stats.record('chat-b', { request_id = 'b1', prompt_tokens = 200 })
  stats.record('chat-b', { request_id = 'b2', prompt_tokens = 300 })
  eq('chat-a has 1', 1, #stats.recent('chat-a'))
  eq('chat-b has 2', 2, #stats.recent('chat-b'))
  eq('chat-a prompt', 100, stats.recent('chat-a')[1].prompt_tokens)
  eq('chat-b first prompt', 200, stats.recent('chat-b')[1].prompt_tokens)
end)

-- 3. Clearing one chat preserves others
run('clear-one-preserves-others', function()
  stats.record('keep-1', { request_id = 'k1', generated_tokens = 1 })
  stats.record('drop-me', { request_id = 'd1', generated_tokens = 2 })
  stats.record('drop-me', { request_id = 'd2', generated_tokens = 3 })
  stats.record('keep-2', { request_id = 'k2', generated_tokens = 4 })
  eq('clear returns removed count', 2, stats.clear('drop-me'))
  eq('cleared chat empty', 0, #stats.recent('drop-me'))
  eq('keep-1 preserved', 1, #stats.recent('keep-1'))
  eq('keep-2 preserved', 1, #stats.recent('keep-2'))
  eq('keep-1 value intact', 1, stats.recent('keep-1')[1].generated_tokens)
  eq('clear unknown returns 0', 0, stats.clear('never-seen'))
  eq('second clear returns 0', 0, stats.clear('drop-me'))
end)

-- 4. Missing usage distinguishable from zero
run('missing-usage', function()
  local r = stats.record('missing-usage', { request_id = 'm1', finish_reason = 'stop', status = 'success' })
  is_nil('missing: prompt_tokens nil', r.prompt_tokens)
  is_nil('missing: cached_prompt_tokens nil', r.cached_prompt_tokens)
  is_nil('missing: generated_tokens nil', r.generated_tokens)
  is_nil('missing: tokens_per_second nil', r.tokens_per_second)
  is_nil('missing: duration_ms nil', r.duration_ms)
  is_nil('missing: cached_percent nil', r.cached_percent)
  is_nil('missing: streaming_chunks nil', r.streaming_chunks)
  is_nil('missing: decoded_chunks nil', r.decoded_chunks)
  is_nil('missing: tool_call_deltas nil', r.tool_call_deltas)
  eq('missing: finish_reason kept', 'stop', r.finish_reason)
  eq('missing: status kept', 'success', r.status)
  local s = stats.summary('missing-usage')
  ok('missing: summary shows prompt=-', contains(s, 'prompt=-'), s)
  ok('missing: summary shows generated=-', contains(s, 'generated=-'), s)
  ok('missing: summary shows tps=-', contains(s, 'tps=-'), s)
end)

-- 5. Zero token counts
run('zero-token-counts', function()
  local r = stats.record('zero', { request_id = 'z1', prompt_tokens = 0, cached_prompt_tokens = 0,
    generated_tokens = 0, duration_ms = 1000, status = 'success' })
  eq('zero: prompt_tokens is 0 not nil', 0, r.prompt_tokens)
  eq('zero: cached_prompt_tokens is 0 not nil', 0, r.cached_prompt_tokens)
  eq('zero: generated_tokens is 0 not nil', 0, r.generated_tokens)
  is_nil('zero prompt + zero cached: cached_percent is nil (undefined, not 0)', r.cached_percent)
  eq('zero: tokens_per_second is 0', 0, r.tokens_per_second)
  eq('zero: duration_ms is 1000', 1000, r.duration_ms)
  local r2 = stats.record('zero', { request_id = 'z2', prompt_tokens = 0, cached_prompt_tokens = 0, generated_tokens = 5 })
  is_nil('zero prompt: cached_percent nil (no div by zero)', r2.cached_percent)
  -- Measured zero cached with positive prompt is a defined 0 percent.
  local zero_cached = stats.record('zero', { request_id = 'z3', prompt_tokens = 100, cached_prompt_tokens = 0 })
  eq('zero cached + positive prompt: cached_percent is 0', 0, zero_cached.cached_percent)
  -- Missing cached information is nil, distinct from a measured 0.
  local missing_cached = stats.record('zero', { request_id = 'z4', prompt_tokens = 100 })
  is_nil('missing cached: cached_tokens nil', missing_cached.cached_prompt_tokens)
  is_nil('missing cached: cached_percent nil', missing_cached.cached_percent)
  -- Missing prompt information is nil, distinct from a measured 0.
  local missing_prompt = stats.record('zero', { request_id = 'z5', cached_prompt_tokens = 10 })
  is_nil('missing prompt: prompt_tokens nil', missing_prompt.prompt_tokens)
  is_nil('missing prompt: cached_percent nil', missing_prompt.cached_percent)
end)

-- 6. Cached counts and percentages, incl. recalculation after partial update
run('cached-percent', function()
  local r = stats.record('cached', { request_id = 'c1', prompt_tokens = 1000, cached_prompt_tokens = 250 })
  eq('cached: 25 percent', 25, r.cached_percent)
  local r2 = stats.record('cached', { request_id = 'c2', prompt_tokens = 1204, cached_prompt_tokens = 980 })
  approx('cached: 980/1204 percent', 81.3953488372093, r2.cached_percent, 1e-9)
  local first = stats.record('cached', { request_id = 'c3', prompt_tokens = 1000 })
  is_nil('cached partial: percent nil before cached arrives', first.cached_percent)
  local updated = stats.record('cached', { request_id = 'c3', cached_prompt_tokens = 500 })
  eq('cached partial: prompt preserved', 1000, updated.prompt_tokens)
  eq('cached partial: percent recalculated to 50', 50, updated.cached_percent)
  eq('cached partial: still one c3 record', 1, (function() local n=0 for _,x in ipairs(stats.recent('cached')) do if x.request_id=='c3' then n=n+1 end end return n end)())
end)

-- 7. Duration and throughput
run('duration-throughput', function()
  local r = stats.record('dur', { request_id = 'd1', generated_tokens = 100, duration_ms = 2000 })
  eq('explicit duration kept', 2000, r.duration_ms)
  eq('throughput 100 tok / 2s = 50', 50, r.tokens_per_second)
  local r2 = stats.record('dur', { request_id = 'd2', generated_tokens = 50, started_at = 10, ended_at = 12 })
  eq('timestamp duration derived 2000ms', 2000, r2.duration_ms)
  eq('timestamp throughput 25', 25, r2.tokens_per_second)
  local partial = stats.record('dur', { request_id = 'd3', generated_tokens = 100, started_at = 5 })
  is_nil('partial: duration nil with only start', partial.duration_ms)
  is_nil('partial: tps nil with only start', partial.tokens_per_second)
  local done = stats.record('dur', { request_id = 'd3', ended_at = 7 })
  eq('partial: duration recalculated 2000ms', 2000, done.duration_ms)
  eq('partial: tps recalculated 50', 50, done.tokens_per_second)
  local updated = stats.record('dur', { request_id = 'd1', generated_tokens = 200 })
  eq('recalc: tps doubles after generated update', 100, updated.tokens_per_second)
  eq('recalc: duration preserved', 2000, updated.duration_ms)
  local precedence = stats.record('dur', { request_id = 'd4', generated_tokens = 10, started_at = 0, ended_at = 10, duration_ms = 500 })
  eq('explicit duration takes precedence over timestamps', 500, precedence.duration_ms)
  eq('precedence tps', 20, precedence.tokens_per_second)
end)

-- 8/9. Finish reasons
run('finish-reasons', function()
  local stop = stats.record('finish', { request_id = 'f-stop', finish_reason = 'stop', status = 'success' })
  eq('stop finish_reason', 'stop', stop.finish_reason)
  local tool = stats.record('finish', { request_id = 'f-tool', finish_reason = 'tool_calls',
    tool_call_deltas = true, status = 'success' })
  eq('tool_calls finish_reason', 'tool_calls', tool.finish_reason)
  eq('tool_call_deltas true kept', true, tool.tool_call_deltas)
  local no_delta = stats.record('finish', { request_id = 'f-nodelta', finish_reason = 'length' })
  is_nil('tool_call_deltas absent stays nil', no_delta.tool_call_deltas)
end)

-- 10. Usage after finish reason (late usage updates existing record)
run('late-usage', function()
  stats.record('late', { request_id = 'late1', finish_reason = 'stop', status = 'success',
    streaming_chunks = 10, started_at = 1 })
  local r = stats.record('late', { request_id = 'late1', prompt_tokens = 200, cached_prompt_tokens = 50,
    generated_tokens = 40, decoded_chunks = 9, ended_at = 3 })
  eq('late usage: still one record', 1, #stats.recent('late'))
  eq('late usage: prompt filled', 200, r.prompt_tokens)
  eq('late usage: cached filled', 50, r.cached_prompt_tokens)
  eq('late usage: generated filled', 40, r.generated_tokens)
  eq('late usage: cached_percent 25', 25, r.cached_percent)
  eq('late usage: finish_reason preserved', 'stop', r.finish_reason)
  eq('late usage: streaming preserved', 10, r.streaming_chunks)
  eq('late usage: decoded filled', 9, r.decoded_chunks)
  eq('late usage: duration derived from both timestamps', 2000, r.duration_ms)
end)

-- 11. Malformed / incomplete metadata
run('malformed', function()
  is_nil('record nil chat returns nil', stats.record(nil, { request_id = 'x' }))
  is_nil('record boolean chat returns nil', stats.record(true, { request_id = 'x' }))
  is_nil('record string entry returns nil', stats.record('bad-entry', 'not a table'))
  is_nil('record nil entry returns nil', stats.record('bad-entry', nil))
  is_nil('record number entry returns nil', stats.record('bad-entry', 42))
  eq('invalid entries stored nothing', 0, #stats.recent('bad-entry'))
  local r = stats.record('malformed', { prompt_tokens = '100', generated_tokens = -1,
    cached_prompt_tokens = math.huge, streaming_chunks = 'many', decoded_chunks = 2.7,
    finish_reason = 42, tool_call_deltas = 'yes', duration_ms = -10 })
  is_nil('malformed: string prompt dropped', r.prompt_tokens)
  is_nil('malformed: negative generated dropped', r.generated_tokens)
  is_nil('malformed: infinite cached dropped', r.cached_prompt_tokens)
  is_nil('malformed: string streaming dropped', r.streaming_chunks)
  eq('malformed: fractional decoded floored', 2, r.decoded_chunks)
  is_nil('malformed: numeric finish_reason dropped', r.finish_reason)
  is_nil('malformed: string tool_call_deltas dropped', r.tool_call_deltas)
  is_nil('malformed: negative duration dropped', r.duration_ms)
  local long_id = stats.record('malformed', { request_id = string.rep('a', 200), status = string.rep('s', 100) })
  ok('long request_id truncated to <=128', #long_id.request_id <= 128, tostring(#long_id.request_id))
  ok('long status truncated to <=64', #long_id.status <= 64, tostring(#long_id.status))
  local empty = stats.record('malformed', {})
  ok('empty entry still returns a record table', type(empty) == 'table')
end)

-- 12. Duplicate completion events do not inflate counts
run('duplicates', function()
  stats.record('dups', { request_id = 'dup1', prompt_tokens = 100, status = 'success' })
  stats.record('dups', { request_id = 'dup1', prompt_tokens = 100, status = 'success' })
  eq('identical duplicate: one record', 1, #stats.recent('dups'))
  stats.record('dups', { request_id = 'dup1', status = 'error' })
  eq('duplicate with changed status: still one record', 1, #stats.recent('dups'))
  eq('duplicate update applied', 'error', stats.recent('dups')[1].status)
  stats.record('dups', { request_id = 'dup2', prompt_tokens = 5 })
  eq('distinct id adds a record', 2, #stats.recent('dups'))
end)

-- 13. No retained message content / tool arguments / credentials
run('privacy', function()
  -- Synthetic sentinel values: distinctive markers that must never
  -- survive the allowlist. They are not credentials.
  local sentinel = 'SENTINEL'
  stats.record('privacy', {
    request_id = 'p1', status = 'success', finish_reason = 'stop',
    prompt = sentinel, messages = { { role = 'user', content = sentinel } },
    response_content = sentinel, content = sentinel,
    tool_arguments = sentinel, arguments = sentinel,
    api_key = sentinel, authorization = 'Bearer ' .. sentinel,
    body = sentinel, prompt_tokens = 10,
  })
  local recs = stats.recent('privacy')
  local blob = vim.inspect(recs) .. '\n' .. stats.summary('privacy')
  ok('privacy: sentinel not retained in records or summary', not contains(blob, sentinel))
  for _, key in ipairs({ 'prompt', 'messages', 'response_content', 'content', 'tool_arguments', 'arguments', 'api_key', 'authorization', 'body' }) do
    eq('privacy: no retained ' .. key, nil, recs[1][key])
  end
  local allowed = { request_id=true, prompt_tokens=true, cached_prompt_tokens=true, generated_tokens=true,
    finish_reason=true, status=true, streaming_chunks=true, decoded_chunks=true, tool_call_deltas=true,
    started_at=true, ended_at=true, duration_ms=true, duration_ms_explicit=true,
    tokens_per_second=true, cached_percent=true }
  local bad_keys = {}
  for _, r in ipairs(recs) do
    for k in pairs(r) do if not allowed[k] then bad_keys[#bad_keys+1] = tostring(k) end end
  end
  eq('privacy: only allowlisted keys stored', '', table.concat(bad_keys, ','))
end)

-- Identical request IDs in different chats stay isolated
run('same-id-different-chats', function()
  stats.record('iso-a', { request_id = 'shared', prompt_tokens = 111 })
  stats.record('iso-b', { request_id = 'shared', prompt_tokens = 222 })
  eq('iso-a keeps 111', 111, by_id('iso-a', 'shared').prompt_tokens)
  eq('iso-b keeps 222', 222, by_id('iso-b', 'shared').prompt_tokens)
  stats.record('iso-a', { request_id = 'shared', generated_tokens = 9 })
  eq('updating iso-a leaves iso-b generated nil', nil, by_id('iso-b', 'shared').generated_tokens)
  eq('iso-a generated updated', 9, by_id('iso-a', 'shared').generated_tokens)
end)

-- Missing request IDs do not merge unrelated requests
run('missing-ids-no-merge', function()
  stats.record('noid', { prompt_tokens = 10, status = 'success' })
  stats.record('noid', { prompt_tokens = 20, status = 'success' })
  eq('two id-less records stay separate', 2, #stats.recent('noid'))
  eq('first id-less prompt', 10, stats.recent('noid')[1].prompt_tokens)
  eq('second id-less prompt', 20, stats.recent('noid')[2].prompt_tokens)
  stats.record('noid', { request_id = 'with-id', prompt_tokens = 30 })
  stats.record('noid', { prompt_tokens = 40 })
  eq('id-less after ided record does not merge', 4, #stats.recent('noid'))
end)

-- Returned tables are copies
run('copy-isolation', function()
  stats.record('copy-chat', { request_id = 'cp1', prompt_tokens = 77 })
  local got = stats.recent('copy-chat')
  got[1].prompt_tokens = 999
  eq('recent() returns copies', 77, stats.recent('copy-chat')[1].prompt_tokens)
  local returned = stats.record('copy-chat', { request_id = 'cp2', prompt_tokens = 55 })
  returned.prompt_tokens = 999
  eq('record() returns a copy', 55, by_id('copy-chat', 'cp2').prompt_tokens)
end)

-- now() and summary basics
run('now-and-summary', function()
  local t1, t2 = stats.now(), stats.now()
  ok('now() returns a number', type(t1) == 'number')
  ok('now() is non-decreasing', t2 >= t1)
  eq('empty summary message', 'No request statistics recorded for this chat.', stats.summary('empty-chat'))
  stats.record('summ', { request_id = 's1', prompt_tokens = 100, generated_tokens = 10, duration_ms = 1000, status = 'success' })
  stats.record('summ', { request_id = 's2', prompt_tokens = 200, generated_tokens = 20, duration_ms = 2000, status = 'success' })
  local s = stats.summary('summ')
  ok('summary totals prompt=300', contains(s, 'prompt=300'), s)
  ok('summary totals generated=30', contains(s, 'generated=30'), s)
  ok('summary totals duration=3000', contains(s, 'duration=3000'), s)
end)

-- Prompt-processing / generation split
run('phase-split', function()
  local r = stats.record('phase', { request_id = 'p1', started_at = 10, first_token_at = 13, ended_at = 15,
    prompt_tokens = 9000, cached_prompt_tokens = 3000, generated_tokens = 41 })
  eq('prefill ms', 3000, r.prefill_ms)
  eq('prefill tok/s over uncached tokens', 2000, r.prefill_tokens_per_second)
  eq('generation ms', 2000, r.generation_ms)
  eq('generation tok/s excludes first token', 20, r.generation_tokens_per_second)
  local bad = stats.record('phase', { request_id = 'p2', started_at = 10, first_token_at = 9, ended_at = 8, generated_tokens = 5 })
  is_nil('first output before start: no prefill', bad.prefill_ms)
  is_nil('end before first output: no generation', bad.generation_ms)
  local one = stats.record('phase', { request_id = 'p3', started_at = 0, first_token_at = 1, ended_at = 2, generated_tokens = 1 })
  is_nil('single token: no generation rate', one.generation_tokens_per_second)
  local nofirst = stats.record('phase', { request_id = 'p4', started_at = 0, ended_at = 2, generated_tokens = 10 })
  is_nil('no first output: no split', nofirst.prefill_ms)
  eq('no first output: end-to-end rate still derived', 5, nofirst.tokens_per_second)
  stats.clear('phase')
end)

-- Generated output split
run('output-split', function()
  local r = stats.record('split', { request_id = 'o1', content_chars = 100, reasoning_chars = 300, tool_call_chars = 0, generated_tokens = 120 })
  eq('content chars', 100, r.content_chars)
  eq('reasoning chars', 300, r.reasoning_chars)
  eq('reasoning share', 0.75, r.reasoning_share)
  local bad = stats.record('split', { request_id = 'o2', content_chars = -5, reasoning_chars = 'lots' })
  is_nil('negative chars rejected', bad.content_chars)
  is_nil('non-numeric chars rejected', bad.reasoning_chars)
  is_nil('no share without counts', bad.reasoning_share)
  local none = stats.record('split', { request_id = 'o3', content_chars = 0, reasoning_chars = 0, tool_call_chars = 0 })
  is_nil('no share when nothing was generated', none.reasoning_share)
  stats.clear('split')
end)

-- Tool-call tallies
run('tool-tallies', function()
  local chat = 'tools'
  is_nil('no tallies before any call', stats.tool_summary(chat))
  ok('record ok', stats.record_tool(chat, 'read_numbered', true, 'fp-a'))
  stats.record_tool(chat, 'read_numbered', true, 'fp-a')
  stats.record_tool(chat, 'run_command', false, 'fp-b')
  stats.record_tool(chat, 'run_command', false, 'fp-b')
  stats.record_tool(chat, 'run_command', true, 'fp-b')
  stats.record_tool(chat, 'grep_numbered', true, nil)
  local t = stats.tool_summary(chat)
  eq('total calls', 6, t.total)
  eq('failed calls', 2, t.errors)
  eq('identical repeats', 3, t.repeated)
  eq('repeats after a failed identical call', 2, t.repeated_after_error)
  eq('per-tool calls', 3, t.by_name.run_command.calls)
  eq('per-tool failures', 2, t.by_name.run_command.errors)
  eq('no fingerprint still counted', 1, t.by_name.grep_numbered.calls)
  t.by_name.run_command.calls = 99
  eq('summary is a copy', 3, stats.tool_summary(chat).by_name.run_command.calls)
  ok('invalid chat rejected', not stats.record_tool({}, 'x', true))
  ok('missing name rejected', not stats.record_tool(chat, nil, true))
  eq('rejected calls not counted', 6, stats.tool_summary(chat).total)
  for i = 1, 70 do
    stats.record_tool('many-names', 'tool' .. i, true)
  end
  local m = stats.tool_summary('many-names')
  local distinct = 0
  for _ in pairs(m.by_name) do distinct = distinct + 1 end
  ok('tool names bounded', distinct <= 65 and m.by_name.other ~= nil and m.total == 70, distinct)
  ok('output size recorded', stats.record_tool_output(chat, 'read_numbered', 1200))
  stats.record_tool_output(chat, 'read_numbered', 300)
  stats.record_tool_output(chat, 'project_map', 13000)
  ok('invalid size rejected', not stats.record_tool_output(chat, 'x', -1) and not stats.record_tool_output(chat, 'x', 'big'))
  local o = stats.tool_summary(chat)
  eq('chat output bytes', 14500, o.output_bytes)
  eq('per-tool output bytes', 1500, o.by_name.read_numbered.output_bytes)
  eq('per-tool max output', 1200, o.by_name.read_numbered.max_output_bytes)
  eq('per-tool output count', 2, o.by_name.read_numbered.outputs)
  eq('output before any finished call creates the entry', 0, o.by_name.project_map.calls)
  eq('output does not count as a call', 6, o.total)
  stats.clear(chat)
  is_nil('clear drops tallies', stats.tool_summary(chat))
  local blob = vim.inspect(stats.tool_summary('many-names'))
  ok('no fingerprint values exposed', not blob:find('fp%-'))
end)

print(('ASSERTIONS: %d PASSED: %d FAILED: %d'):format(checks, passed, failed))
if failed > 0 then
  vim.cmd('cquit 1')
else
  vim.cmd('quit')
end
