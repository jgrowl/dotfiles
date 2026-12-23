-- ~/.config/nvim/lua/config/glimmer_instrumentation.lua
--
-- Glimmer request instrumentation (Phase 2). Wraps the HTTP client's
-- `send` lifecycle and feeds the Phase 1 store in
-- `config.glimmer_stats`. Not yet wired into the plugin configuration;
-- see "Integration" below.
--
-- Verified against the installed CodeCompanion (codecompanion.nvim):
--   * `Client:send(payload, opts)` builds `meta = { id = ... }` and
--     forwards `opts` (including `bufnr`, set by `Chat:_submit_http`)
--     into the request lifecycle, so callbacks receive `(data, meta)`
--     and `opts.bufnr` identifies the originating chat.
--   * Streaming chunks arrive as raw string lines via `on_chunk`;
--     the final streaming `on_done` receives `nil`. Non-streaming
--     `on_done` receives the response table `{ status, headers, body }`.
--     HTTP errors (status >= 400) and transport failures arrive via
--     `on_error` instead of `on_done`.
--   * `Client:send` returns a handle with `id`, `job`, `cancel()`,
--     and `status()`; `Chat:stop()` cancels through that handle.
--   * The Glimmer adapter extends `openai_compatible`, which delegates
--     response parsing to `openai_legacy` (chat-completions shape:
--     `usage.prompt_tokens`, `usage.completion_tokens`,
--     `usage.prompt_tokens_details.cached_tokens`,
--     `choices[].finish_reason`, `choices[].delta.tool_calls`).
--
-- Privacy boundary: only numeric counts, the request id, the finish
-- reason, chunk counters, timestamps, and a status string are ever
-- recorded. Prompts, response content, tool-call names/arguments,
-- headers, credentials, and error bodies are never read into stored
-- state and are discarded after each chunk is parsed.
--
-- Failure isolation: every statistics call is wrapped in `pcall`,
-- and chunk decoding is best-effort. A statistics failure can never
-- change a handler's arguments, return value, or error behavior;
-- original callbacks are invoked with the exact arguments they
-- received, and the underlying `send` is not `pcall`ed.
--
-- Per-request state is held in a tracker created for each `send`
-- call, so concurrent requests never share counters or metadata.
-- The first terminal event (`on_done`, `on_error`, or `cancel`)
-- fixes the status; later terminal events are ignored, while
-- metadata-only updates (usage, finish reason) still merge into the
-- same store record by request id, so usage arriving after the
-- finish reason completes one entry.
--
-- `send_sync` is delegated unchanged: it has no `meta`/callback
-- lifecycle to correlate, and its results are not instrumented.
--
-- Production integration (`M.request_handler`, wired into the Glimmer
-- adapter factory's `opts.request`): `Chat:_submit_http` constructs
-- the HTTP client internally (`get_client(adapter).new({ adapter =
-- mapped_settings }):send(payload, opts)`), so a client-instance
-- wrapper cannot be installed from the factory. The adapter-scoped
-- `opts.request` hook is the supported seam: `Client:request` calls
-- it with `(self, payload, actions, opts)` before building the
-- request. The handler wraps `actions`, then delegates to the
-- default `Client:request` implementation by temporarily clearing
-- `self.adapter.opts.request` and restoring it in a `pcall`, so
-- delegation cannot recurse, the upstream implementation still
-- executes exactly once, and restoration is exception-safe. Only
-- Glimmer adapters carry the hook, so other adapters are untouched.
-- `M.install_request_handler` adds it idempotently.
--
-- Usage:
--   local instrumentation = require('config.glimmer_instrumentation')
--   local adapter = adapters.extend('openai_compatible', {
--     opts = { request = instrumentation.request_handler },
--   })
--
-- `wrap_send(send, opts)` is the lower-level form for a bare
-- `function(payload, opts) -> handle`. `opts` may inject `stats`
-- (default: `require('config.glimmer_stats')`), `now`, and `decode`
-- for tests; `opts.chat` / `opts.bufnr` override the chat key when
-- the per-request `send` opts carry none.

local M = {}

---Optional function returning the reasoning effort the next request is
---sent with (nil for the template default); set by the Glimmer adapter.
---@type nil|fun(): string|nil
M.effort_provider = nil

local STATUS_SUCCESS = 'success'
local STATUS_ERROR = 'error'
local STATUS_CANCELLED = 'cancelled'

-- ---------------------------------------------------------------------
-- JSON / chunk helpers (pure; no Neovim required)
-- ---------------------------------------------------------------------

---Reduce a chunk to its JSON text, mirroring
---`codecompanion.adapters.utils.clean_streamed_data`: a response table
---contributes its `body`, a string contributes from the first `{`.
---Returns nil when there is no JSON text to parse.
local function clean(data)
  if type(data) == 'table' then
    if type(data.body) == 'string' then
      return data.body
    end

    return nil
  end

  if type(data) ~= 'string' or data == '' then
    return nil
  end

  local start = data:find('{', 1, true)

  if start then
    return data:sub(start)
  end
end

---Default JSON decoder, guarded so the module loads and runs without
---a `vim` global. Returns a table or nil; never raises.
local function default_decode(str)
  if type(vim) ~= 'table' or type(vim.json) ~= 'table' or type(vim.json.decode) ~= 'function' then
    return nil
  end

  local ok, value = pcall(vim.json.decode, str, { luanil = { object = true } })

  if ok and type(value) == 'table' then
    return value
  end

  local ok2, value2 = pcall(vim.json.decode, str)

  if ok2 and type(value2) == 'table' then
    return value2
  end

  return nil
end

---Decode with any failure (including a misbehaving injected decoder)
---turned into nil, so malformed metadata can never interrupt a request.
local function decode_safe(decode, text)
  local ok, decoded = pcall(decode, text)

  if ok and type(decoded) == 'table' then
    return decoded
  end
end

---Non-negative integer count, or nil. The stats store re-sanitizes,
---but rejecting invalid values here keeps bad metadata out entirely.
local function nonneg_int(value)
  if type(value) ~= 'number' or value ~= value or value == math.huge or value == -math.huge or value < 0 then
    return nil
  end

  return math.floor(value)
end

---Usage metadata from a decoded chat-completions payload. Accepts
---the `input_tokens` / `output_tokens` spellings as a fallback for
---Responses-style payloads; only fields that validate are returned.
local function extract_usage_from_decoded(decoded)
  if type(decoded) ~= 'table' or type(decoded.usage) ~= 'table' then
    return nil
  end

  local usage = decoded.usage
  local out = {}
  local value

  value = nonneg_int(usage.prompt_tokens or usage.input_tokens)
  if value ~= nil then
    out.prompt_tokens = value
  end

  value = nonneg_int(usage.completion_tokens or usage.output_tokens)
  if value ~= nil then
    out.generated_tokens = value
  end

  if type(usage.prompt_tokens_details) == 'table' then
    value = nonneg_int(usage.prompt_tokens_details.cached_tokens)
    if value ~= nil then
      out.cached_prompt_tokens = value
    end
  end

  if next(out) then
    return out
  end
end

---First non-empty `finish_reason` among the choices, or nil.
local function extract_finish_reason_from_decoded(decoded)
  if type(decoded) ~= 'table' or type(decoded.choices) ~= 'table' then
    return nil
  end

  for _, choice in ipairs(decoded.choices) do
    if type(choice) == 'table' and type(choice.finish_reason) == 'string' and choice.finish_reason ~= '' then
      return choice.finish_reason
    end
  end
end

---Whether any choice carries tool-call deltas (streaming) or tool
---calls (non-streaming). Only the presence flag is ever recorded;
---names, ids, and arguments are discarded.
local function has_tool_calls(decoded)
  if type(decoded) ~= 'table' or type(decoded.choices) ~= 'table' then
    return false
  end

  for _, choice in ipairs(decoded.choices) do
    if type(choice) == 'table' then
      local delta = choice.delta or choice.message

      if type(delta) == 'table' and type(delta.tool_calls) == 'table' and #delta.tool_calls > 0 then
        return true
      end
    end
  end

  return false
end

---True when a streamed payload carries generated output: content,
---reasoning content, or a tool-call delta. Role-only and usage-only
---chunks do not count.
local function has_output(decoded)
  if type(decoded) ~= 'table' or type(decoded.choices) ~= 'table' then
    return false
  end

  for _, choice in ipairs(decoded.choices) do
    local delta = type(choice) == 'table' and choice.delta

    if type(delta) == 'table' then
      if (type(delta.content) == 'string' and delta.content ~= '') or (type(delta.reasoning_content) == 'string' and delta.reasoning_content ~= '') then
        return true
      end

      if type(delta.tool_calls) == 'table' and #delta.tool_calls > 0 then
        return true
      end
    end
  end

  return false
end

---Characters of generated output in one streamed payload, by kind:
---answer content, reasoning content (`reasoning_content` or
---`reasoning`), and tool-call arguments and names. Only the lengths are
---returned; the text itself is never kept.
local function output_chars(decoded)
  local content, reasoning, tool = 0, 0, 0

  if type(decoded) ~= 'table' or type(decoded.choices) ~= 'table' then
    return content, reasoning, tool
  end

  for _, choice in ipairs(decoded.choices) do
    local delta = type(choice) == 'table' and choice.delta

    if type(delta) == 'table' then
      if type(delta.content) == 'string' then
        content = content + #delta.content
      end

      if type(delta.reasoning_content) == 'string' then
        reasoning = reasoning + #delta.reasoning_content
      elseif type(delta.reasoning) == 'string' then
        reasoning = reasoning + #delta.reasoning
      end

      if type(delta.tool_calls) == 'table' then
        for _, call in ipairs(delta.tool_calls) do
          local fn = type(call) == 'table' and call['function']

          if type(fn) == 'table' then
            tool = tool + (type(fn.arguments) == 'string' and #fn.arguments or 0) + (type(fn.name) == 'string' and #fn.name or 0)
          end
        end
      end
    end
  end

  return content, reasoning, tool
end

---Merge the usage fields, finish reason, and tool-call flag from one
---decoded payload into `entry`. Metadata only; nothing else survives.
local function apply_metadata(decoded, entry)
  local usage = extract_usage_from_decoded(decoded)

  if usage then
    for key, value in pairs(usage) do
      entry[key] = value
    end
  end

  local finish = extract_finish_reason_from_decoded(decoded)

  if finish then
    entry.finish_reason = finish
  end

  if has_tool_calls(decoded) then
    entry.tool_call_deltas = true
  end
end

---Extract usage counts from a raw chunk string or a response table.
---Returns a table with any of `prompt_tokens`, `generated_tokens`,
---and `cached_prompt_tokens`, or nil when no valid usage is present.
---@param data string|table
---@param decode? fun(string): table|nil
---@return table|nil
function M.extract_usage(data, decode)
  local text = clean(data)

  if not text then
    return nil
  end

  return extract_usage_from_decoded(decode_safe(decode or default_decode, text))
end

---Extract the first finish reason from a raw chunk string or a
---response table, or nil when the payload carries none.
---@param data string|table
---@param decode? fun(string): table|nil
---@return string|nil
function M.extract_finish_reason(data, decode)
  local text = clean(data)

  if not text then
    return nil
  end

  return extract_finish_reason_from_decoded(decode_safe(decode or default_decode, text))
end

-- ---------------------------------------------------------------------
-- Per-request tracker
-- ---------------------------------------------------------------------

local function valid_chat(chat)
  return type(chat) == 'string' or type(chat) == 'number'
end

---Chat key for a request: `bufnr` from the per-request send opts
---(set by `Chat:_submit_http`), falling back to a chat object or a
---wrap-level override. Nil when no chat can be identified, in which
---case the request is still wrapped but nothing is recorded.
local function resolve_chat(send_opts, wrap_opts)
  if type(send_opts) == 'table' then
    if valid_chat(send_opts.bufnr) then
      return send_opts.bufnr
    end

    if valid_chat(send_opts.chat) then
      return send_opts.chat
    end

    if type(send_opts.chat) == 'table' and valid_chat(send_opts.chat.bufnr) then
      return send_opts.chat.bufnr
    end
  end

  if type(wrap_opts) == 'table' then
    if valid_chat(wrap_opts.chat) then
      return wrap_opts.chat
    end

    if valid_chat(wrap_opts.bufnr) then
      return wrap_opts.bufnr
    end
  end
end

local function new_state(send_opts, wrap_opts)
  local stats = wrap_opts and wrap_opts.stats

  if stats == nil then
    local ok, loaded = pcall(require, 'config.glimmer_stats')

    if ok then
      stats = loaded
    end
  end

  local now = (wrap_opts and wrap_opts.now)
    or (type(stats) == 'table' and type(stats.now) == 'function' and stats.now)
    or os.clock

  return {
    chat = resolve_chat(send_opts, wrap_opts),
    stats = stats,
    now = now,
    decode = (wrap_opts and wrap_opts.decode) or default_decode,
    request_id = nil,
    started_at = nil,
    terminal = false,
    streaming_chunks = 0,
    decoded_chunks = 0,
    content_chars = 0,
    reasoning_chars = 0,
    tool_call_chars = 0,
  }
end

---Clock read that can never raise; falls back to `os.clock()`.
local function safe_now(state)
  local ok, value = pcall(state.now)

  if ok and type(value) == 'number' then
    return value
  end

  return os.clock()
end

---Record one metadata entry. Failures are swallowed by design: a
---statistics failure must never interrupt a model request.
local function record(state, entry)
  if not valid_chat(state.chat) then
    return
  end

  if type(state.stats) ~= 'table' or type(state.stats.record) ~= 'function' then
    return
  end

  pcall(state.stats.record, state.chat, entry)
end

local function note_meta(state, meta)
  if type(meta) == 'table' and type(meta.id) == 'string' and meta.id ~= '' then
    state.request_id = meta.id
  end
end

---Observe one chunk or final response table: count it, and record
---any usage / finish-reason / tool-call metadata it carries. The
---raw data is discarded after parsing; only extracted numbers,
---booleans, and the finish reason reach the store. Metadata updates
---are accepted even after a terminal event, so usage arriving late
---merges into the same record by request id.
local function observe(state, data, meta)
  note_meta(state, meta)

  local entry = {}

  if state.request_id then
    entry.request_id = state.request_id
  end

  if type(data) == 'string' and data ~= '' then
    state.streaming_chunks = state.streaming_chunks + 1
    entry.streaming_chunks = state.streaming_chunks

    local text = clean(data)

    if text then
      local decoded = decode_safe(state.decode, text)

      if decoded then
        state.decoded_chunks = state.decoded_chunks + 1
        entry.decoded_chunks = state.decoded_chunks
        apply_metadata(decoded, entry)

        if not state.first_token_at and not state.terminal and has_output(decoded) then
          state.first_token_at = safe_now(state)
          entry.first_token_at = state.first_token_at
        end

        local content, reasoning, tool = output_chars(decoded)

        if content + reasoning + tool > 0 then
          state.content_chars = state.content_chars + content
          state.reasoning_chars = state.reasoning_chars + reasoning
          state.tool_call_chars = state.tool_call_chars + tool
          entry.content_chars = state.content_chars
          entry.reasoning_chars = state.reasoning_chars
          entry.tool_call_chars = state.tool_call_chars
        end
      end
    end
  elseif type(data) == 'table' then
    -- Non-streaming final response table: metadata only, no chunk
    -- counters (it was not delivered as a stream).
    local text = clean(data)

    if text then
      local decoded = decode_safe(state.decode, text)

      if decoded then
        apply_metadata(decoded, entry)
      end
    end
  end

  if next(entry) then
    record(state, entry)
  end
end

---Close the request with a terminal status. The first terminal
---event wins; later terminal events are ignored so a late `on_error`
---after a cancel (or a late `on_done` after an error) cannot rewrite
---history. Chunk counters are flushed here so a request that ends
---without any metadata chunk still leaves a countable record.
local function finalize(state, status, data)
  if state.terminal then
    return
  end

  state.terminal = true

  if type(data) == 'table' then
    observe(state, data, nil)
  end

  local entry = {
    status = status,
    ended_at = safe_now(state),
  }

  if state.started_at then
    entry.started_at = state.started_at
  end

  if state.first_token_at then
    entry.first_token_at = state.first_token_at
  end

  if state.request_id then
    entry.request_id = state.request_id
  end

  if state.reasoning_effort then
    entry.reasoning_effort = state.reasoning_effort
  end

  if state.streaming_chunks > 0 then
    entry.streaming_chunks = state.streaming_chunks
  end

  if state.decoded_chunks > 0 then
    entry.decoded_chunks = state.decoded_chunks
  end

  record(state, entry)
end

-- ---------------------------------------------------------------------
-- Wrappers
-- ---------------------------------------------------------------------

---Wrap a bare `send(payload, opts) -> handle` function. The returned
---function behaves identically for the caller: it calls the original
---`send` with the same payload and an opts table carrying the same
---fields, plus wrapped `on_chunk` / `on_done` / `on_error` callbacks
---that record statistics first (failure-isolated) and then invoke
---the original callback with the exact arguments and return its
---return value. The returned handle preserves `id`, `job`, and
---`status()`; `cancel()` records a cancelled terminal status and
---then delegates to the original cancel, returning its result.
---@param send fun(payload: table, opts?: table): table|nil
---@param opts? { stats?: table, now?: fun(): number, decode?: fun(string): table|nil, chat?: string|number, bufnr?: number }
---@return fun(payload: table, opts?: table): table|nil
function M.wrap_send(send, opts)
  if type(send) ~= 'function' then
    return send
  end

  opts = opts or {}

  return function(payload, send_opts)
    local original = type(send_opts) == 'table' and send_opts or {}
    local state = new_state(original, opts)

    state.started_at = safe_now(state)

    local wrapped = {}

    for key, value in pairs(original) do
      wrapped[key] = value
    end

    wrapped.on_chunk = function(data, meta)
      observe(state, data, meta)

      if type(original.on_chunk) == 'function' then
        return original.on_chunk(data, meta)
      end
    end

    wrapped.on_done = function(data, meta)
      note_meta(state, meta)

      -- `Client:send` already routes HTTP >= 400 to `on_error`, but
      -- classify defensively so a response table delivered here with
      -- an error status cannot be recorded as a success.
      local status = STATUS_SUCCESS

      if type(data) == 'table' and type(data.status) == 'number' and data.status >= 400 then
        status = STATUS_ERROR
      end

      finalize(state, status, data)

      if type(original.on_done) == 'function' then
        return original.on_done(data, meta)
      end
    end

    wrapped.on_error = function(err, meta)
      note_meta(state, meta)
      -- Error bodies may contain provider detail; never parsed.
      finalize(state, STATUS_ERROR, nil)

      if type(original.on_error) == 'function' then
        return original.on_error(err, meta)
      end
    end

    local handle = send(payload, wrapped)

    if type(handle) ~= 'table' then
      return handle
    end

    local original_cancel = handle.cancel

    return {
      id = handle.id,
      job = handle.job,

      status = function()
        if type(handle.status) == 'function' then
          return handle.status(handle)
        end
      end,

      cancel = function()
        finalize(state, STATUS_CANCELLED, nil)

        if type(original_cancel) == 'function' then
          return original_cancel(handle)
        end

        return false
      end,
    }
  end
end

---Wrap an HTTP client instance (the result of `Client.new(...)`).
---The proxy's `:send` is instrumented via `wrap_send`; `:send_sync`
---delegates unchanged; every other field delegates to the original
---client. The original client is not mutated.
---@param client table
---@param opts? table Same options as `wrap_send`
---@return table
function M.wrap_client(client, opts)
  if type(client) ~= 'table' or type(client.send) ~= 'function' then
    return client
  end

  local wrapped_send = M.wrap_send(
    function(payload, send_opts)
      return client:send(payload, send_opts)
    end,
    opts
  )

  local proxy = setmetatable({}, { __index = client })

  proxy.send = function(_, payload, send_opts)
    return wrapped_send(payload, send_opts)
  end

  if type(client.send_sync) == 'function' then
    proxy.send_sync = function(_, payload, send_opts)
      return client:send_sync(payload, send_opts)
    end
  end

  return proxy
end

-- ---------------------------------------------------------------------
-- Production integration: the `opts.request` handler
-- ---------------------------------------------------------------------

-- Registry of handlers this module has installed, so repeated factory
-- resolutions can recognize an already-installed handler and skip
-- re-wrapping. Functions cannot carry fields in Lua, so the marker
-- lives in this table keyed by function reference.
local installed_request_handlers = {}

---Instrumented `opts.request` handler for an HTTP adapter, invoked by
---`Client:request` as `self.adapter.opts.request(self, payload,
---actions, opts)`. Wraps `actions` to observe chunks and completion,
---then delegates to the default `Client:request` implementation
---exactly once. The original `opts.request` (this function) is
---temporarily removed from the adapter for the synchronous delegation
---and restored in a `pcall`, so delegation cannot recurse and the
---handler is restored even when delegation raises. The returned job's
---`shutdown` is wrapped so `Chat:stop()` finalizes as 'cancelled'.
---All statistics work is failure-isolated: a statistics failure never
---changes the arguments, return value, or error behavior of the
---original request. The adapter is never mutated beyond the
---transient, synchronous clear/restore of this one field.
---@param self CodeCompanion.HTTPClient
---@param payload table
---@param actions { callback: fun(err: nil|table, data: nil|table), done?: fun() }
---@param opts? table Request opts; `opts.id` and `opts.bufnr` identify the request and its originating chat
---@return table|nil job
function M.request_handler(self, payload, actions, opts)
  local state = new_state(opts or {}, {})

  state.started_at = safe_now(state)

  -- `Client:send` sets `meta.id` and passes it through `request_opts`
  -- as `opts.id`; `Chat:_submit_http` sets `opts.bufnr`. Adopt the
  -- id now so chunk observations before the first callback still
  -- merge into the same record.
  if type(opts) == 'table' and type(opts.id) == 'string' and opts.id ~= '' then
    state.request_id = opts.id
  end

  -- The reasoning effort this request is sent with (the Glimmer
  -- adapter adds it while building the body), so runs at different
  -- levels can be compared. nil means the template default.
  if type(M.effort_provider) == 'function' then
    local ok, effort = pcall(M.effort_provider)

    state.reasoning_effort = ok and type(effort) == 'string' and effort or 'default'
  end

  local is_streaming = self.adapter and self.adapter.opts and self.adapter.opts.stream

  local wrapped_actions = {
    callback = function(...)
      local err, data = ...

      if err then
        -- Error payloads may contain provider detail; never parsed.
        finalize(state, STATUS_ERROR, nil)
      else
        observe(state, data, nil)

        -- Non-streaming final response tables have no separate
        -- completion signal, so finalize here when the response is
        -- a success. HTTP >= 400 tables arrive via the error branch
        -- in the default implementation instead.
        if not is_streaming and type(data) == 'table' and type(data.status) == 'number' and data.status < 400 then
          -- Defer one tick so an error delivered in the same final
          -- callback sequence (e.g. HTTP >= 400 after `done`) wins,
          -- mirroring `Client:send`'s own deferred `on_done`.
          if type(vim) == 'table' and type(vim.schedule) == 'function' then
            vim.schedule(function()
              if not state.terminal then
                finalize(state, STATUS_SUCCESS, nil)
              end
            end)
          else
            finalize(state, STATUS_SUCCESS, nil)
          end
        end
      end

      return actions.callback(...)
    end,

    done = function()
      -- Streaming completion: `Client:send` delivers `on_done(nil)`
      -- after this, so defer finalization one tick for the same
      -- reason as above. Non-streaming completion is finalized by
      -- the callback branch.
      if is_streaming and type(vim) == 'table' and type(vim.schedule) == 'function' then
        vim.schedule(function()
          if not state.terminal then
            finalize(state, STATUS_SUCCESS, nil)
          end
        end)
      end

      if type(actions.done) == 'function' then
        return actions.done()
      end
    end,
  }

  -- Delegate to the default `Client:request`. Removing the hook
  -- for the synchronous call makes recursion impossible; the
  -- `pcall` guarantees restoration even if delegation raises.
  local adapter_opts = self.adapter and self.adapter.opts

  if type(adapter_opts) ~= 'table' or type(self.request) ~= 'function' then
    return nil
  end

  local saved = adapter_opts.request
  adapter_opts.request = nil

  local ok, job = pcall(self.request, self, payload, wrapped_actions, opts)

  adapter_opts.request = saved

  if not ok then
    error(job, 0)
  end

  -- Cancellation finalizes here, before the upstream `shutdown`
  -- (curl kill) runs, so a late chunk or error cannot rewrite it.
  if type(job) == 'table' and type(job.shutdown) == 'function' then
    local original_shutdown = job.shutdown

    job.shutdown = function(...)
      finalize(state, STATUS_CANCELLED, nil)
      return original_shutdown(...)
    end
  end

  return job
end

installed_request_handlers[M.request_handler] = true

---Install the instrumented request handler on an adapter's `opts`,
---idempotently: an already-installed handler is returned unchanged,
---so repeated factory resolutions never stack instrumentation. A
---foreign `opts.request` function (not this module's) is preserved
---and this handler is not installed over it.
---@param adapter table HTTP adapter definition or resolved adapter
---@param opts? table Accepted for symmetry with the other wrappers; currently unused
---@return function|nil The handler now installed on `adapter.opts.request`, or nil when the adapter has no `opts` table
function M.install_request_handler(adapter, opts)
  if type(adapter) ~= 'table' or type(adapter.opts) ~= 'table' then
    return nil
  end

  local existing = adapter.opts.request

  if type(existing) == 'function' and installed_request_handlers[existing] then
    return existing
  end

  if existing ~= nil then
    -- Preserve a foreign custom request implementation; do not
    -- silently replace upstream or third-party behavior.
    return nil
  end

  adapter.opts.request = M.request_handler

  return M.request_handler
end

---Readable, metadata-only report of the most recent requests for a
---chat (up to `stats.MAX_PER_CHAT`). Measured zero is printed as `0`;
---unavailable values are printed as `-`. Contains no prompt,
---response, credential, header, or tool-argument data.
---@param chat string|number
---@return string
---Estimated generated tokens spent on reasoning: generated tokens times
---the share of generated characters that were reasoning. Nil when
---either is unknown.
local function reasoning_tokens(record)
  if type(record.generated_tokens) == 'number' and type(record.reasoning_share) == 'number' then
    return math.floor(record.generated_tokens * record.reasoning_share + 0.5)
  end
end

-- Phase rates from small samples mostly measure the fixed per-request
-- overhead (about 300 ms observed) or chunk timing rather than speed,
-- so the report shows them only above these sizes. Stored values are
-- unchanged.
local MIN_PREFILL_TOKENS_FOR_RATE = 1000
local MIN_GENERATED_TOKENS_FOR_RATE = 100

function M.format_report(chat)
  local ok, stats = pcall(require, 'config.glimmer_stats')

  if not ok or type(stats) ~= 'table' or type(stats.recent) ~= 'function' then
    return 'Request statistics are unavailable.'
  end

  local records = stats.recent(chat)
  local tools_line = type(stats.tool_summary) == 'function' and M.format_tools(stats.tool_summary(chat)) or nil

  if #records == 0 then
    return 'No request statistics recorded for this chat.' .. (tools_line and '\n' .. tools_line or '')
  end

  local function num(value, format)
    if type(value) ~= 'number' then
      return '-'
    end

    return string.format(format or '%g', value)
  end

  local lines = { string.format('Request statistics: %d record(s) for chat %s', #records, tostring(chat)) }

  for i, record in ipairs(records) do
    local uncached = '-'
    local uncached_count

    if type(record.prompt_tokens) == 'number' and type(record.cached_prompt_tokens) == 'number' then
      uncached_count = record.prompt_tokens - record.cached_prompt_tokens
      uncached = tostring(uncached_count)
    end

    lines[#lines + 1] = string.format(
      '#%d id=%s status=%s effort=%s prompt=%s cached=%s (%s%%) uncached=%s generated=%s duration=%sms prompt_processing=%sms (%s tok/s) generation=%sms (%s tok/s) end_to_end_tok/s=%s output_chars=answer:%s/reasoning:%s/tool_args:%s reasoning_tokens≈%s finish=%s chunks=%s/%s tool_call_deltas=%s',
      i,
      record.request_id or '-',
      record.status or '-',
      record.reasoning_effort or '-',
      num(record.prompt_tokens, '%d'),
      num(record.cached_prompt_tokens, '%d'),
      num(record.cached_percent),
      uncached,
      num(record.generated_tokens, '%d'),
      num(record.duration_ms, '%.1f'),
      num(record.prefill_ms, '%.1f'),
      num(uncached_count and uncached_count >= MIN_PREFILL_TOKENS_FOR_RATE and record.prefill_tokens_per_second or nil, '%.1f'),
      num(record.generation_ms, '%.1f'),
      num((record.generated_tokens or 0) >= MIN_GENERATED_TOKENS_FOR_RATE and record.generation_tokens_per_second or nil, '%.1f'),
      num(record.tokens_per_second),
      num(record.content_chars, '%d'),
      num(record.reasoning_chars, '%d'),
      num(record.tool_call_chars, '%d'),
      num(reasoning_tokens(record), '%d'),
      record.finish_reason or '-',
      num(record.streaming_chunks, '%d'),
      num(record.decoded_chunks, '%d'),
      record.tool_call_deltas and 'yes' or 'no'
    )
  end

  lines[#lines + 1] = M.format_totals(records, type(stats.dropped) == 'function' and stats.dropped(chat) or 0)

  if tools_line then
    lines[#lines + 1] = tools_line
  end

  return table.concat(lines, '\n')
end

---One-line tool-call summary: totals, identical repeats (and repeats of
---a call whose previous identical attempt failed), then per-tool counts
---by frequency. Returns nil when no tool calls were recorded.
---@param summary table|nil As returned by stats.tool_summary
---@return string|nil
function M.format_tools(summary)
  if type(summary) ~= 'table' or ((summary.total or 0) == 0 and (summary.output_bytes or 0) == 0) then
    return nil
  end

  local function kb(bytes)
    return string.format('%.1f KB', (bytes or 0) / 1024)
  end

  local names = {}

  for name, entry in pairs(summary.by_name or {}) do
    names[#names + 1] = {
      name = name,
      calls = entry.calls or 0,
      errors = entry.errors or 0,
      outputs = entry.outputs or 0,
      output_bytes = entry.output_bytes or 0,
      max_output_bytes = entry.max_output_bytes or 0,
    }
  end

  table.sort(names, function(a, b)
    if a.calls ~= b.calls then
      return a.calls > b.calls
    end

    return a.name < b.name
  end)

  local parts = {}

  for _, n in ipairs(names) do
    local part = n.name .. '=' .. n.calls .. (n.errors > 0 and ('(' .. n.errors .. ' failed)') or '')

    if n.outputs > 0 then
      part = part .. ' [' .. kb(n.output_bytes) .. ', max ' .. kb(n.max_output_bytes) .. ']'
    end

    parts[#parts + 1] = part
  end

  return string.format(
    'Tools: calls=%d failed=%d repeated_identical=%d repeated_after_failure=%d output=%s | %s',
    summary.total or 0,
    summary.errors or 0,
    summary.repeated or 0,
    summary.repeated_after_error or 0,
    kb(summary.output_bytes),
    table.concat(parts, ' ')
  )
end

---Task-level totals over retained records. A sum includes only records
---where the value was measured; "(k/n)" marks sums with missing values.
---Older records evicted by the retention limit are reported, because
---the totals then no longer cover the whole chat.
---@param records table[] Records oldest first, as from stats.recent
---@param dropped number Records evicted before these
---@return string
function M.format_totals(records, dropped)
  local function total(field)
    local sum, measured = 0, 0

    for _, record in ipairs(records) do
      local value = type(field) == 'function' and field(record) or record[field]

      if type(value) == 'number' then
        sum = sum + value
        measured = measured + 1
      end
    end

    if measured == 0 then
      return '-'
    end

    local text = sum == math.floor(sum) and string.format('%d', sum) or string.format('%.1f', sum)

    return measured < #records and string.format('%s (%d/%d)', text, measured, #records) or text
  end

  local tool_requests = 0

  for _, record in ipairs(records) do
    if record.tool_call_deltas then
      tool_requests = tool_requests + 1
    end
  end

  local first, last = records[1].prompt_tokens, records[#records].prompt_tokens

  local growth = '-'

  if type(first) == 'number' and type(last) == 'number' then
    growth = string.format('%d->%d', first, last)
  end

  return string.format(
    'Totals: requests=%d%s tool_call_requests=%d generated_total=%s reasoning_tokens_total≈%s uncached_total=%s duration_total_ms=%s prompt_processing_total_ms=%s generation_total_ms=%s prompt_growth=%s',
    #records,
    dropped > 0 and string.format(' (plus %d older dropped; totals cover retained only)', dropped) or '',
    tool_requests,
    total 'generated_tokens',
    total(reasoning_tokens),
    total(function(record)
      if type(record.prompt_tokens) == 'number' and type(record.cached_prompt_tokens) == 'number' then
        return record.prompt_tokens - record.cached_prompt_tokens
      end
    end),
    total 'duration_ms',
    total 'prefill_ms',
    total 'generation_ms',
    growth
  )
end

return M
