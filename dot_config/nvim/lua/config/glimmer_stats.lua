-- ~/.config/nvim/lua/config/glimmer_stats.lua
--
-- Metadata-only request statistics for Glimmer (CodeCompanion) chats.
--
-- This module is the Phase 1 collection store. It deliberately holds no
-- Neovim, CodeCompanion, or HTTP dependencies so the record shape can be
-- tested with synthetic data and so instrumentation (Phase 2) stays a
-- thin wrapper around the existing adapter handlers.
--
-- Privacy boundary: only the numeric, identifier, and status fields
-- below are ever stored. Prompts, response content, tool arguments,
-- credentials, and raw request/response bodies must never be passed
-- here; `record` rebuilds each entry from an explicit allowlist, so
-- any extra keys a caller supplies are discarded.
--
-- Missing and zero are distinct: an unavailable value is stored as
-- nil (shown as '-' in summaries), while a measured 0 is stored as 0.
-- Derived fields (`duration_ms` from timestamps, `tokens_per_second`,
-- `cached_percent`) are recomputed after every record, so a second
-- `record` call for the same `request_id` merges into the existing
-- entry instead of appending a duplicate. That covers streaming
-- orderings where the usage chunk arrives after the finish reason.
-- An explicit `duration_ms` takes precedence over timestamps.
--
-- Usage:
--   local stats = require('config.glimmer_stats')
--   stats.record(chat_id, {
--     request_id = 'abc123',
--     prompt_tokens = 1204,
--     cached_prompt_tokens = 980,
--     generated_tokens = 312,
--     finish_reason = 'stop',
--     status = 'success',
--     streaming_chunks = 48,
--     decoded_chunks = 47,
--     tool_call_deltas = true,
--     started_at = stats.now(),   -- or duration_ms directly
--   })
--   vim.print(stats.recent(chat_id))
--   print(stats.summary(chat_id))
--
-- At most MAX_PER_CHAT completed requests are kept per chat; older
-- entries are dropped first and counted, so totals over the retained
-- records can say when they no longer cover the whole chat.

local M = {}

---Maximum completed requests retained per chat. Large enough to hold a
---complete multi-step tool investigation; each record is a few numbers.
M.MAX_PER_CHAT = 50

-- Upper bounds for free-form identifier/status strings, so a value
-- accidentally passed as an id cannot become a stored blob.
local MAX_ID_BYTES = 128
local MAX_TEXT_BYTES = 64

---Monotonic-ish timestamp in seconds, for measuring request duration.
---Uses vim.uv.hrtime() when available, otherwise os.clock().
---@return number
function M.now()
  if type(vim) == 'table' and type(vim.uv) == 'table' and type(vim.uv.hrtime) == 'function' then
    local ok, value = pcall(vim.uv.hrtime)

    if ok and type(value) == 'number' then
      return value / 1e9
    end
  end

  return os.clock()
end

-- ---------------------------------------------------------------------
-- Sanitizers: only well-typed, finite, in-range values are stored.
-- ---------------------------------------------------------------------

local function finite_number(value)
  if type(value) ~= 'number' or value ~= value or value == math.huge or value == -math.huge then
    return nil
  end

  return value
end

---Non-negative integer count (token and chunk counts).
local function nonneg_int(value)
  local number = finite_number(value)

  if not number or number < 0 then
    return nil
  end

  return math.floor(number)
end

---Non-negative duration in milliseconds, kept as a number.
local function duration_ms(value)
  local number = finite_number(value)

  if not number or number < 0 then
    return nil
  end

  return number
end

---Bounded string, or nil when the value is not a string.
local function bounded_string(value, max_bytes)
  if type(value) ~= 'string' then
    return nil
  end

  if #value > max_bytes then
    value = value:sub(1, max_bytes)
  end

  if value == '' then
    return nil
  end

  return value
end

---Recompute derived fields from the raw stored values, so a partial
---update can complete a duration, throughput, or cached percentage.
---Unavailable inputs leave the derived field nil (never 0), keeping
---"not measured" distinguishable from a measured value.
local function derive(record)
  record.duration_ms = nil
  record.tokens_per_second = nil
  record.cached_percent = nil
  record.prefill_ms = nil
  record.prefill_tokens_per_second = nil
  record.generation_ms = nil
  record.generation_tokens_per_second = nil
  record.reasoning_share = nil

  if record.duration_ms_explicit ~= nil then
    record.duration_ms = record.duration_ms_explicit
  elseif record.started_at and record.ended_at and record.ended_at >= record.started_at then
    record.duration_ms = (record.ended_at - record.started_at) * 1000
  end

  if record.duration_ms and record.duration_ms > 0 and record.generated_tokens then
    record.tokens_per_second = record.generated_tokens / (record.duration_ms / 1000)
  end

  if record.prompt_tokens and record.prompt_tokens > 0 and record.cached_prompt_tokens then
    record.cached_percent = 100 * record.cached_prompt_tokens / record.prompt_tokens
  end

  -- With the arrival time of the first generated output, split the
  -- request into prompt processing (start to first output) and
  -- generation (first output to end). tokens_per_second above spans
  -- both, so it understates generation speed on long prompts.
  -- Share of generated characters that were reasoning, used to estimate
  -- how many generated tokens went to reasoning.
  local chars = (record.content_chars or 0) + (record.reasoning_chars or 0) + (record.tool_call_chars or 0)

  if chars > 0 and record.reasoning_chars then
    record.reasoning_share = record.reasoning_chars / chars
  end

  local first = record.first_token_at

  if first and record.started_at and first >= record.started_at then
    record.prefill_ms = (first - record.started_at) * 1000

    if record.prefill_ms > 0 and record.prompt_tokens and record.cached_prompt_tokens and record.prompt_tokens >= record.cached_prompt_tokens then
      record.prefill_tokens_per_second = (record.prompt_tokens - record.cached_prompt_tokens) / (record.prefill_ms / 1000)
    end
  end

  if first and record.ended_at and record.ended_at >= first then
    record.generation_ms = (record.ended_at - first) * 1000

    -- The first token was already produced at `first`.
    if record.generation_ms > 0 and record.generated_tokens and record.generated_tokens > 1 then
      record.generation_tokens_per_second = (record.generated_tokens - 1) / (record.generation_ms / 1000)
    end
  end
end

---Apply one entry to a stored record through the allowlist. Unknown
---keys are dropped on purpose; nothing but metadata can survive.
---Only fields present in `entry` overwrite; absent fields keep their
---previously recorded value, which is what makes merging safe.
local function apply(entry, record)
  local value

  value = bounded_string(entry.request_id, MAX_ID_BYTES)
  if value ~= nil then
    record.request_id = value
  end

  value = nonneg_int(entry.prompt_tokens)
  if value ~= nil then
    record.prompt_tokens = value
  end

  value = nonneg_int(entry.cached_prompt_tokens)
  if value ~= nil then
    record.cached_prompt_tokens = value
  end

  value = nonneg_int(entry.generated_tokens)
  if value ~= nil then
    record.generated_tokens = value
  end

  value = bounded_string(entry.finish_reason, MAX_TEXT_BYTES)
  if value ~= nil then
    record.finish_reason = value
  end

  value = nonneg_int(entry.streaming_chunks)
  if value ~= nil then
    record.streaming_chunks = value
  end

  value = nonneg_int(entry.decoded_chunks)
  if value ~= nil then
    record.decoded_chunks = value
  end

  -- Generated characters by kind (lengths only, never text).
  for _, key in ipairs { 'content_chars', 'reasoning_chars', 'tool_call_chars' } do
    value = nonneg_int(entry[key])
    if value ~= nil then
      record[key] = value
    end
  end

  if type(entry.tool_call_deltas) == 'boolean' then
    record.tool_call_deltas = entry.tool_call_deltas
  end

  value = finite_number(entry.started_at)
  if value ~= nil then
    record.started_at = value
  end

  value = finite_number(entry.ended_at)
  if value ~= nil then
    record.ended_at = value
  end

  value = finite_number(entry.first_token_at)
  if value ~= nil then
    record.first_token_at = value
  end

  value = duration_ms(entry.duration_ms)
  if value ~= nil then
    record.duration_ms_explicit = value
  end

  value = bounded_string(entry.status, MAX_TEXT_BYTES)
  if value ~= nil then
    record.status = value
  end

  value = bounded_string(entry.reasoning_effort, MAX_TEXT_BYTES)
  if value ~= nil then
    record.reasoning_effort = value
  end

  derive(record)

  return record
end

---Shallow copy, so callers cannot mutate stored statistics.
local function copy(record)
  local out = {}

  for key, value in pairs(record) do
    out[key] = value
  end

  return out
end

-- ---------------------------------------------------------------------
-- Storage: chat key -> array of records, oldest first.
-- ---------------------------------------------------------------------

local by_chat = {}

-- Chat key -> number of records evicted by the retention limit.
local dropped_by_chat = {}

local function valid_chat(chat)
  return type(chat) == 'string' or type(chat) == 'number'
end

---Record one completed request for a chat.
---@param chat string|number Chat identifier (for example a bufnr or chat id)
---@param entry table Metadata as described in the header; extra keys are ignored
---@return table|nil The normalized record that was stored, or nil if rejected
function M.record(chat, entry)
  if not valid_chat(chat) or type(entry) ~= 'table' then
    return nil
  end

  local list = by_chat[chat]

  if not list then
    list = {}
    by_chat[chat] = list
  end

  local record

  -- Merge into the existing entry for the same request id so that
  -- usage arriving after the finish reason (or a duplicate completion
  -- event) completes one record instead of appending a second one.
  local id = bounded_string(entry.request_id, MAX_ID_BYTES)

  if id ~= nil then
    for _, existing in ipairs(list) do
      if existing.request_id == id then
        record = existing
        break
      end
    end
  end

  if not record then
    record = {}
    list[#list + 1] = record
  end

  apply(entry, record)

  while #list > M.MAX_PER_CHAT do
    table.remove(list, 1)
    dropped_by_chat[chat] = (dropped_by_chat[chat] or 0) + 1
  end

  return copy(record)
end

---Recent records for a chat, oldest first. Returns copies, so callers
---cannot mutate the stored statistics. With `limit`, only the most
---recent `limit` records are returned.
---@param chat string|number
---@param limit? number
---@return table
function M.recent(chat, limit)
  local list = valid_chat(chat) and by_chat[chat] or nil

  if not list or #list == 0 then
    return {}
  end

  local first = 1

  if type(limit) == 'number' and limit >= 0 and math.floor(limit) < #list then
    first = #list - math.floor(limit) + 1
  end

  local out = {}

  for i = first, #list do
    out[#out + 1] = copy(list[i])
  end

  return out
end

-- ---------------------------------------------------------------------
-- Tool-call tallies: chat key -> counts per tool name, plus repeats of
-- an identical call. Callers pass an opaque fingerprint of the tool name
-- and arguments (for example a SHA-256 digest); arguments and outputs
-- are never passed here.
-- ---------------------------------------------------------------------

local MAX_TOOL_NAMES = 64
local MAX_FINGERPRINTS = 1000

local tools_by_chat = {}

---Record one finished tool call.
---@param chat string|number
---@param name string Tool name
---@param ok boolean Whether CodeCompanion reported success
---@param fingerprint? string Opaque digest identifying identical calls
---@return boolean recorded
-- Tallies and the per-tool entry for a chat, created on first use.
-- Names beyond MAX_TOOL_NAMES share an 'other' entry.
local function tool_entry(chat, name)
  name = bounded_string(name, MAX_TEXT_BYTES)

  if not valid_chat(chat) or not name then
    return nil
  end

  local t = tools_by_chat[chat]

  if not t then
    t = { total = 0, errors = 0, repeated = 0, repeated_after_error = 0, output_bytes = 0, names = 0, by_name = {}, seen = {}, seen_count = 0 }
    tools_by_chat[chat] = t
  end

  local entry = t.by_name[name]

  if not entry then
    if t.names >= MAX_TOOL_NAMES then
      name = 'other'
      entry = t.by_name.other
    end

    if not entry then
      entry = { calls = 0, errors = 0, outputs = 0, output_bytes = 0, max_output_bytes = 0 }
      t.by_name[name] = entry
      t.names = t.names + 1
    end
  end

  return t, entry
end

function M.record_tool(chat, name, ok, fingerprint)
  local t, entry = tool_entry(chat, name)

  if not t then
    return false
  end

  t.total = t.total + 1
  entry.calls = entry.calls + 1

  if ok ~= true then
    t.errors = t.errors + 1
    entry.errors = entry.errors + 1
  end

  fingerprint = bounded_string(fingerprint, MAX_ID_BYTES)

  if fingerprint then
    local previous = t.seen[fingerprint]

    if previous ~= nil then
      t.repeated = t.repeated + 1

      if previous == false then
        t.repeated_after_error = t.repeated_after_error + 1
      end
    end

    if previous ~= nil or t.seen_count < MAX_FINGERPRINTS then
      if previous == nil then
        t.seen_count = t.seen_count + 1
      end

      t.seen[fingerprint] = ok == true
    end
  end

  return true
end

---Record the size of one tool output added to the chat history. Only the
---byte count is passed; the output itself never reaches this module.
---@param chat string|number
---@param name string Tool name
---@param bytes number Output size in bytes
---@return boolean recorded
function M.record_tool_output(chat, name, bytes)
  bytes = nonneg_int(bytes)

  if not bytes then
    return false
  end

  local t, entry = tool_entry(chat, name)

  if not t then
    return false
  end

  t.output_bytes = t.output_bytes + bytes
  entry.outputs = entry.outputs + 1
  entry.output_bytes = entry.output_bytes + bytes
  entry.max_output_bytes = math.max(entry.max_output_bytes, bytes)

  return true
end

---Tool-call tallies for a chat (a copy), or nil when none were recorded.
---@param chat string|number
---@return table|nil { total, errors, repeated, repeated_after_error, output_bytes, by_name = { [name] = { calls, errors, outputs, output_bytes, max_output_bytes } } }
function M.tool_summary(chat)
  local t = valid_chat(chat) and tools_by_chat[chat] or nil

  if not t then
    return nil
  end

  local by_name = {}

  for name, entry in pairs(t.by_name) do
    by_name[name] = {
      calls = entry.calls,
      errors = entry.errors,
      outputs = entry.outputs,
      output_bytes = entry.output_bytes,
      max_output_bytes = entry.max_output_bytes,
    }
  end

  return {
    total = t.total,
    errors = t.errors,
    repeated = t.repeated,
    repeated_after_error = t.repeated_after_error,
    output_bytes = t.output_bytes,
    by_name = by_name,
  }
end

---How many of a chat's records the retention limit has evicted.
---@param chat string|number
---@return number
function M.dropped(chat)
  return valid_chat(chat) and dropped_by_chat[chat] or 0
end

---Drop all recorded statistics for a chat.
---@param chat string|number
---@return number How many records were removed
function M.clear(chat)
  if valid_chat(chat) then
    tools_by_chat[chat] = nil
  end

  if not valid_chat(chat) or not by_chat[chat] then
    return 0
  end

  local removed = #by_chat[chat]

  by_chat[chat] = nil
  dropped_by_chat[chat] = nil

  return removed
end

-- ---------------------------------------------------------------------
-- Diagnostic summary
-- ---------------------------------------------------------------------

local function dash(value)
  if value == nil then
    return '-'
  end

  return tostring(value)
end

local function format_number(value)
  if type(value) ~= 'number' then
    return '-'
  end

  return string.format('%g', value)
end

---Readable multi-line summary of a chat's recorded requests, with a
---totals line. Contains metadata only, never prompt or response text.
---@param chat string|number
---@return string
function M.summary(chat)
  local records = M.recent(chat)

  if #records == 0 then
    return 'No request statistics recorded for this chat.'
  end

  local lines = { string.format('Request statistics: %d record(s) for chat %s', #records, tostring(chat)) }

  local total_prompt, total_generated, total_duration, with_tool_deltas = 0, 0, 0, 0

  for i, record in ipairs(records) do
    total_prompt = total_prompt + (record.prompt_tokens or 0)
    total_generated = total_generated + (record.generated_tokens or 0)
    total_duration = total_duration + (record.duration_ms or 0)

    if record.tool_call_deltas then
      with_tool_deltas = with_tool_deltas + 1
    end

    lines[#lines + 1] = string.format(
      '#%d id=%s status=%s prompt=%s cached=%s (%s%%) generated=%s tps=%s finish=%s chunks=%s/%s tool_deltas=%s duration=%sms',
      i,
      dash(record.request_id),
      dash(record.status),
      dash(record.prompt_tokens),
      dash(record.cached_prompt_tokens),
      format_number(record.cached_percent),
      dash(record.generated_tokens),
      format_number(record.tokens_per_second),
      dash(record.finish_reason),
      dash(record.streaming_chunks),
      dash(record.decoded_chunks),
      record.tool_call_deltas and 'yes' or 'no',
      format_number(record.duration_ms)
    )
  end

  lines[#lines + 1] = string.format(
    'Totals: prompt=%d generated=%d duration=%sms tool_delta_requests=%d',
    total_prompt,
    total_generated,
    format_number(total_duration),
    with_tool_deltas
  )

  return table.concat(lines, '\n')
end

return M
