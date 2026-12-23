-- ~/.config/nvim/lua/config/glimmer/init.lua
--
-- Glimmer (local llama.cpp model) integration for CodeCompanion. Owns
-- everything Glimmer-specific so lua/plugins/codecompanion.lua stays an
-- ordinary plugin spec:
--
--   adapter()          the Glimmer HTTP adapter and its context budget
--   system_prompt()    chat system prompt (Glimmer instructions + brief)
--   approval()         Glimmer approval hooks for built-in tools
--   register_tools()   navigation tools and the navigate group
--   rule_groups()      rule groups to load for a new chat
--   rules_enabled()    adapter-aware rules loading for Glimmer chats
--   open_chat()        new Glimmer chat (<leader>mg)
--   install()          CodeCompanion patches, after setup (config time)
--   setup()            autocmds and commands (init time)
--   command()          :Glimmer {stats|clear|nav|prompt|output|health}
--
-- :checkhealth config.glimmer is in lua/config/glimmer/health.lua.
--
-- Every patch of CodeCompanion internals lives in install(), with an
-- upgrade tripwire in scripts/tests/glimmer-policy/run.sh.
--
-- Supporting modules: config.glimmer_tools (approval policy and
-- glimmer.md), config.glimmer_navigation (navigation tools),
-- config.glimmer_stats and config.glimmer_instrumentation (statistics).

local navigation = require 'config.glimmer_navigation'
local trust = require 'config.glimmer.trust'

local M = {}

M.ADAPTER = 'glimmer'

-- Working budget for CodeCompanion context management in Glimmer chats:
-- tool results older than three user turns are cleared from 52K tokens
-- (65%) and the chat is compacted by Glimmer from 68K tokens (85%).
-- Tune here; the llama.cpp server limit is unaffected.
M.WORKING_CONTEXT = 80000

-- The server is configured for 524,288 tokens; keep generation headroom.
M.MAX_PROMPT_TOKENS = 500000

-- Largest read_file result kept in a Glimmer chat. Whole-file reads
-- otherwise stay in the context for every later request (a 32 KB read
-- added about 8K tokens to each step of a measured run). Longer results
-- are cut on a line boundary with directions for continuing; see
-- format_read_file, which also numbers the lines.
M.READ_FILE_LIMIT = 16 * 1024

-- Automatic continuation: glimmer.md requires a response that ends
-- without a tool call to finish with [TASK_COMPLETE], [TASK_BLOCKED] or
-- [TASK_CONTINUE]. When a successful turn that used tools ends without
-- COMPLETE or BLOCKED, Glimmer stopped early (observed: announcing the
-- next step mid-investigation, then handing back), so send this
-- follow-up, at most AUTO_CONTINUE_MAX times per user message. Turns
-- without tool use (ordinary conversation) are never continued.
-- vim.g.glimmer_auto_continue = false turns it off.
M.AUTO_CONTINUE_MAX = 2

-- Reasoning effort sent with each Glimmer request as the OpenAI
-- `reasoning_effort` field. Muse-Glimmer's chat template accepts these
-- levels, defaults to xhigh, and turns the level into a "Reasoning
-- strength" line (8, 32, 256, 512) in the system prompt; llama.cpp
-- rejects any other value. Benchmark (scripts/glimmer-eval, two runs per
-- level): high answered as correctly as xhigh with about the same
-- citation accuracy (91-92% vs 92-94% exact) in 25-35% less time;
-- medium and low were faster again but less consistent, with some
-- citations 17 to 48 lines away. Override per session with
-- :Glimmer reasoning, or set vim.g.glimmer_reasoning_effort.
M.REASONING_EFFORTS = { 'low', 'medium', 'high', 'xhigh' }
M.DEFAULT_REASONING_EFFORT = 'high'

M.CONTINUE_PROMPT =
  'Continue the task. Your last response ended without [TASK_COMPLETE] or [TASK_BLOCKED], so work remains: carry out the next step now, using tools. When every requested item is done, give the final answer ending with [TASK_COMPLETE]; if you need input from me, explain and end with [TASK_BLOCKED].'

---True for chats using the Glimmer adapter.
M.is_glimmer = navigation.allowed_adapter

-----------------------------------------------------------------------
-- Adapter
-----------------------------------------------------------------------

---The reasoning effort to send: vim.g.glimmer_reasoning_effort when it
---is a supported level, otherwise DEFAULT_REASONING_EFFORT (an invalid
---value would be rejected by the server).
---@return string
function M.reasoning_effort()
  local value = vim.g.glimmer_reasoning_effort

  if type(value) == 'string' and vim.tbl_contains(M.REASONING_EFFORTS, value) then
    return value
  end

  return M.DEFAULT_REASONING_EFFORT
end

---Wrap the adapter's parameter handler so each request carries the
---current reasoning effort; read at request time, so a change applies
---to the next request of every open chat.
local function add_reasoning_effort(adapter)
  local handlers = adapter.handlers
  local original = handlers.form_parameters

  handlers.form_parameters = function(self, params, messages)
    if original then
      params = original(self, params, messages)
    end

    return vim.tbl_extend('force', params or {}, { reasoning_effort = M.reasoning_effort() })
  end
end

---Show Glimmer's reasoning in the chat buffer, as CodeCompanion does for
---DeepSeek (display.chat.show_reasoning, folded by fold_reasoning),
---without sending it back. llama.cpp streams it as `reasoning_content`,
---which the OpenAI-compatible adapter otherwise drops. Once extracted,
---CodeCompanion stores it on the message and that adapter would resend it
---as `reasoning`; Muse-Glimmer's template renders that into the prompt, so
---every later request would carry all earlier reasoning. Stripping it
---keeps prompts as they were measured.
local function show_reasoning(adapter)
  local handlers = adapter.handlers

  handlers.parse_message_meta = function(_, data)
    local text = type(data) == 'table' and data.extra and data.extra.reasoning_content

    if type(text) == 'string' and text ~= '' then
      data.output.reasoning = { content = text }

      -- A reasoning-only chunk must not count as an empty answer.
      if data.output.content == '' then
        data.output.content = nil
      end
    end

    return data
  end

  handlers.form_reasoning = function(_, parts)
    local out = {}

    for _, part in ipairs(parts or {}) do
      out[#out + 1] = type(part) == 'table' and part.content or part
    end

    return table.concat(out)
  end

  local form_messages = handlers.form_messages

  handlers.form_messages = function(self, messages)
    local body = form_messages(self, messages)

    for _, message in ipairs(type(body) == 'table' and body.messages or {}) do
      message.reasoning = nil
      message.reasoning_content = nil
    end

    return body
  end
end

function M.adapter()
  local adapter = require('codecompanion.adapters').extend('openai_compatible', {
    name = M.ADAPTER,
    formatted_name = 'Glimmer',

    env = {
      url = 'http://127.0.0.1:18080',
      chat_url = '/v1/chat/completions',
      models_endpoint = '/v1/models',
      api_key = 'file:~/.config/codecompanion/glimmer-api-key',
    },

    opts = {
      stream = true,
      tools = true,
      vision = false,
    },

    schema = {
      model = {
        default = 'muse-glimmer-1.5',

        -- llama.cpp lists bare model ids, so CodeCompanion would
        -- know no context window and never run its context
        -- management for Glimmer. context_window is a working
        -- budget, not the server limit: CodeCompanion clears tool
        -- results older than three user turns at 65% of it and
        -- compacts the chat at 85%. max_prompt_tokens is the real
        -- server limit minus generation headroom; CodeCompanion
        -- refuses to send above it. A fixed list also avoids
        -- querying /v1/models.
        choices = {
          ['muse-glimmer-1.5'] = {
            formatted_name = 'Muse-Glimmer 1.5',

            meta = {
              context_window = M.WORKING_CONTEXT,
              max_prompt_tokens = M.MAX_PROMPT_TOKENS,
            },
          },
        },
      },
    },
  })

  -- Request statistics: install the proven opts.request hook
  -- (idempotent). The handler wraps the actions of the default
  -- Client:request exactly once and restores the hook even on
  -- error; only Glimmer adapters carry it.
  local instrumentation = require 'config.glimmer_instrumentation'

  instrumentation.install_request_handler(adapter)
  instrumentation.effort_provider = M.reasoning_effort
  add_reasoning_effort(adapter)
  show_reasoning(adapter)

  return adapter
end

-----------------------------------------------------------------------
-- System prompt and tools
-----------------------------------------------------------------------

---Chat system prompt: the default for other adapters; for Glimmer the
---default plus glimmer.md, the navigation brief and the project's trusted
---commands (config.glimmer.trust).
function M.system_prompt(ctx)
  local adapter = ctx.adapter

  if adapter and adapter.name == M.ADAPTER then
    local extra = require('config.glimmer_tools').instructions()

    local ok, brief = pcall(navigation.brief)
    local trusted_ok, trusted = pcall(function()
      return trust.brief(require('config.glimmer_tools').workspace_root())
    end)
    local trusted_note = trusted_ok and trusted ~= '' and '\n\n' .. trusted or ''

    return ctx.default_system_prompt .. '\n\n' .. (extra or '') .. (ok and '\n\n' .. brief or '') .. trusted_note
  end

  return ctx.default_system_prompt
end

---`require_approval_before` for a built-in tool: the Glimmer policy in
---Glimmer chats, the tool's original setting elsewhere.
function M.approval(tool_name, original)
  return function(tool, tools)
    return require('config.glimmer_tools').approval_hook(tool_name, original)(tool, tools)
  end
end

---Add the navigation tools and the navigate group to a tools config.
function M.register_tools(tools)
  return navigation.register(tools)
end

-----------------------------------------------------------------------
-- read_file output in Glimmer chats
-----------------------------------------------------------------------

---Rewrite a read_file result for Glimmer: number each line 1-based (the
---read_numbered format) and cut it to at most about `limit` bytes on a
---complete line, saying how to continue. read_file reports 0-based
---ranges and unnumbered text; measured runs re-read files with
---read_numbered just to obtain line numbers they could cite. Anything
---not in the exact read_file format is returned unchanged.
---@param content string
---@param limit integer
---@return string
function M.format_read_file(content, limit)
  if type(content) ~= 'string' then
    return content
  end

  local lines = vim.split(content, '\n', { plain = true })
  local path, first, last, total = (lines[1] or ''):match '^Read file `(.-)` from lines (%d+) %- (%d+) %((%d+) lines total%):$'
  local fence = (lines[2] or ''):match '^(```+)'

  if not path or not fence or lines[#lines] ~= fence or #lines < 3 then
    return content
  end

  -- Lines 3 .. #lines - 1 are file lines first .. last (0-based), so
  -- line i of the result is file line first + i - 2 (1-based).
  first, last = tonumber(first) + 1, tonumber(last) + 1

  local function header(to)
    return string.format('Read file `%s`: lines %d-%d of %s, numbered 1-based (read_file start_line/end_line arguments are 0-based):', path, first, to, total)
  end

  local notice_reserve = 400
  local budget = limit - #header(last) - #lines[2] - #fence - notice_reserve
  local out = { '', lines[2] }
  local used, returned_last = 0, first - 1

  for i = 3, #lines - 1 do
    local n = first + i - 3
    local text = n .. ' | ' .. lines[i]

    -- A first line too large to show alone is reported and counted as
    -- returned, so continuing always makes progress.
    if #text + 1 > budget and n == first then
      text = string.format('%d | [line %d not displayed: too large (%d bytes)]', n, n, #lines[i])
    end

    if used + #text + 1 > budget then
      break
    end

    out[#out + 1] = text
    used = used + #text + 1
    returned_last = n
  end

  out[1] = header(returned_last)
  out[#out + 1] = fence

  if returned_last < last then
    out[#out + 1] = string.format(
      '[Output limited to %d KB in Glimmer chats: returned lines %d-%d of the requested %d-%d (1-based). Continue with read_numbered start_line=%d, or read_file start_line=%d (0-based).]',
      math.floor(limit / 1024),
      first,
      returned_last,
      first,
      last,
      returned_last + 1,
      returned_last
    )
  end

  return table.concat(out, '\n')
end

-----------------------------------------------------------------------
-- run_command output in Glimmer chats
-----------------------------------------------------------------------

---State the exit status in a successful run_command result. CodeCompanion
---reports success (exit 0) with standard output only, so a command whose
---output goes to standard error (print() under `nvim -l`, many test
---runners) returned an empty block; in benchmark runs Glimmer could not
---tell whether tests had passed and re-ran them. Errors already include
---both streams and are left unchanged, as is anything not in this format.
---@param content string
---@return string
function M.annotate_run_command(content)
  if type(content) ~= 'string' then
    return content
  end

  local cmd, block = content:match '^(`[^\n]+`)\n(```+.*)$'

  if not cmd then
    return content
  end

  if block:match '^```+%w*\n```+%s*$' then
    return cmd
      .. ' exited with status 0 (success) and wrote nothing to standard output. Standard error is not shown for successful commands; print() under `nvim -l` writes there. No need to re-run it; include `2>&1` in future commands whose output you need.'
  end

  return cmd .. ' exited with status 0 (standard error is not shown for successful commands):\n' .. block
end

-----------------------------------------------------------------------
-- Automatic continuation
-----------------------------------------------------------------------

---True when a final response (one that requested no tool) does not
---declare the task complete or blocked in its closing text.
---@param text string|nil
---@return boolean
function M.needs_continuation(text)
  local tail = type(text) == 'string' and text:sub(-400) or ''

  return not (tail:find('[TASK_COMPLETE]', 1, true) or tail:find('[TASK_BLOCKED]', 1, true))
end

-- The text of the response that ended the turn: the last non-empty LLM
-- message of the cycle that just finished.
local function final_response(chat)
  local llm = require('codecompanion.config').constants.LLM_ROLE

  for i = #(chat.messages or {}), 1, -1 do
    local m = chat.messages[i]

    if m.role == llm and type(m.content) == 'string' and m.content ~= '' then
      local cycle = m._meta and m._meta.cycle

      if cycle and chat.cycle and cycle < chat.cycle - 1 then
        return nil
      end

      return m.content
    end
  end
end

-- Per-chat continuation state since the user's own last message:
-- automatic continuations sent, whether any tool ran, and whether a
-- follow-up of ours is waiting to be submitted.
local continuation = setmetatable({}, { __mode = 'k' })

local function continuation_state(chat)
  continuation[chat] = continuation[chat] or { count = 0, ours = false, tools = false }

  return continuation[chat]
end

---Note that a tool produced output in this chat's current task.
function M.note_tool_use(chat)
  continuation_state(chat).tools = true
end

---on_completed handler: continue a Glimmer turn that ended early.
function M.on_turn_completed(chat, result)
  if vim.g.glimmer_auto_continue == false or not M.is_glimmer(chat) then
    return
  end

  local state = continuation_state(chat)

  if type(result) ~= 'table' or result.status ~= 'success' or not state.tools then
    return
  end

  if not M.needs_continuation(final_response(chat)) then
    state.count = 0
    return
  end

  if state.count >= M.AUTO_CONTINUE_MAX then
    vim.notify(
      string.format('Glimmer ended %d times without [TASK_COMPLETE] or [TASK_BLOCKED]; not continuing automatically.', state.count + 1),
      vim.log.levels.WARN
    )
    return
  end

  state.count = state.count + 1
  state.ours = true

  vim.notify(string.format('Glimmer stopped before finishing; continuing automatically (%d/%d).', state.count, M.AUTO_CONTINUE_MAX), vim.log.levels.INFO)

  vim.schedule(function()
    chat:add_buf_message {
      role = require('codecompanion.config').constants.USER_ROLE,
      content = M.CONTINUE_PROMPT,
    }

    -- Submit only if the follow-up is still pending: once any submit
    -- has taken it (on_before_submit clears `ours`), never send twice.
    vim.defer_fn(function()
      if state.ours and chat.current_request == nil then
        chat:submit()
      end
    end, 100)
  end)
end

---on_before_submit handler: a submit the user made starts a new task,
---resetting the count and tool use.
function M.on_before_submit(chat)
  local state = continuation_state(chat)

  if state.ours then
    state.ours = false
  else
    state.count = 0
    state.tools = false
  end
end

-----------------------------------------------------------------------
-- Rule groups
-----------------------------------------------------------------------

-- True when the file exists, is at most 8 MiB, and contains `needle`.
local function file_contains(path, needle)
  local stat = vim.uv.fs_stat(path)

  if not stat or stat.type ~= 'file' or stat.size > 8 * 1024 * 1024 then
    return false
  end

  local ok, lines = pcall(vim.fn.readfile, path)

  return ok and table.concat(lines, '\n'):find(needle, 1, true) ~= nil
end

-- Rule groups for a new chat, in load order. Other adapters keep every
-- language group. Glimmer gets rust only inside a Cargo project and
-- leptos only when that project's lockfile or manifest names leptos,
-- so unrelated work (for example this Lua configuration) does not
-- carry about 30 KB of irrelevant Rust and Leptos rules per request.
function M.rule_groups(opts)
  local cwd = vim.fn.getcwd()
  local groups = { 'global', 'coding' }
  local rust, leptos = true, true

  if opts.glimmer then
    local home = vim.uv.fs_realpath(vim.fn.expand '~')
    local cargo = vim.fs.root(cwd, 'Cargo.toml')

    rust = cargo ~= nil and vim.uv.fs_realpath(cargo) ~= home
    leptos = rust and (file_contains(cargo .. '/Cargo.lock', 'name = "leptos"') or file_contains(cargo .. '/Cargo.toml', 'leptos'))
  end

  if rust then
    groups[#groups + 1] = 'rust'
  end

  if leptos then
    groups[#groups + 1] = 'leptos'
  end

  groups[#groups + 1] = 'project'

  if cwd:find('urania', 1, true) then
    groups[#groups + 1] = 'urania'
  end

  if cwd:find('kleio', 1, true) then
    groups[#groups + 1] = 'kleio'
  end

  return groups
end

---`rules.opts.chat.enabled`. Other adapters load every autoload group.
---Glimmer chats load the language groups only for projects that use
---them (see rule_groups) and add them here, because autoload() is not
---told which adapter the chat uses. Any failure falls back to
---CodeCompanion loading the full autoload set.
function M.rules_enabled(chat)
  if not M.is_glimmer(chat) then
    return true
  end

  local ok, err = pcall(function()
    local rules = require 'codecompanion.interactions.shared.rules'
    local groups = require('codecompanion.config').rules

    for _, name in ipairs(M.rule_groups { glimmer = true }) do
      local group = groups[name]

      if group then
        rules.add_to_chat_from_config(chat, {
          name = name,
          opts = group.opts,
          parser = group.parser,
          files = group.files,
        })
      end
    end
  end)

  if not ok then
    vim.notify('Glimmer rules fallback (loading all groups): ' .. tostring(err), vim.log.levels.WARN)
    return true
  end

  return false
end

-----------------------------------------------------------------------
-- Chat entry point
-----------------------------------------------------------------------

---Open a new Glimmer chat, prefill the navigate group and warm the
---server's prompt cache.
function M.open_chat()
  local previous = vim.api.nvim_get_current_buf()

  local chat = require('codecompanion').chat {
    params = {
      adapter = M.ADAPTER,
    },

    approval_mode = 'ask',
  }

  navigation.prefill(previous)

  -- prefill runs on the next tick; warm up after it.
  vim.defer_fn(function()
    pcall(M.warm_cache, chat)
  end, 100)
end

-----------------------------------------------------------------------
-- Prompt-cache warm-up
-----------------------------------------------------------------------

---Send a new Glimmer chat's fixed prompt prefix to the server, so the
---first real request does not wait for it to be processed (about 9 s for
---the ~13K-token system prompt, rules and tool definitions; llama.cpp
---reuses a cached prefix). The request asks for one token and is silent:
---no request events, no statistics. Returns true when it was sent.
---
---The server keeps one conversation's cache, so warming evicts the cache
---of any chat in use: its next request would re-process its whole
---history. A chat is therefore warmed only while no other open Glimmer
---chat has been used.
---
---Only chats that hold nothing but their setup messages are warmed. The
---prefilled @{navigate} mention adds the navigate group when the first
---message is submitted; it is added now instead, through the same
---registry call, so the warm-up carries the same tools in the same order
---(the later mention is a no-op). vim.g.glimmer_warm_cache = false turns
---this off.
---@return boolean
function M.warm_cache(chat)
  if vim.g.glimmer_warm_cache == false or not M.is_glimmer(chat) or chat.current_request then
    return false
  end

  local function used(c)
    for _, message in ipairs(c.messages or {}) do
      if not (message._meta and message._meta.tag) then
        return true
      end
    end

    return false
  end

  if used(chat) then
    return false
  end

  for _, entry in ipairs(require('codecompanion').buf_get_chat() or {}) do
    local other = entry.chat

    if other ~= chat and M.is_glimmer(other) and (used(other) or other.current_request) then
      return false
    end
  end

  local last = vim.api.nvim_buf_get_lines(chat.bufnr, -2, -1, false)[1] or ''

  if last:find('@{navigate}', 1, true) then
    chat.tool_registry:add_group 'navigate'
  end

  -- The payload Chat:submit would build, plus a placeholder user message
  -- after the shared prefix. Shallow copies, as map_roles mutates roles.
  local messages = {}

  for i, message in ipairs(chat.messages) do
    messages[i] = vim.tbl_extend('force', {}, message)
  end

  messages[#messages + 1] = { role = require('codecompanion.config').constants.USER_ROLE, content = '.' }

  local schemas = chat.tool_registry.schemas

  local payload = {
    messages = chat.adapter:map_roles(messages),
    tools = (not vim.tbl_isempty(schemas) and { schemas } or {}),
  }

  -- A copy of the chat's adapter with the chat's settings, one token and
  -- no streaming; the chat's own adapter is not modified.
  local adapter = setmetatable(vim.tbl_extend('force', {}, chat.adapter), getmetatable(chat.adapter))

  adapter.opts = vim.tbl_extend('force', {}, chat.adapter.opts or {}, { stream = false })
  adapter.parameters = vim.deepcopy(chat.adapter.parameters or {})
  adapter:map_schema_to_params(chat.settings)
  adapter.parameters.stream = nil
  adapter.parameters.stream_options = nil
  adapter.parameters.max_tokens = 1

  require('codecompanion.http').new({ adapter = adapter }):send(payload, {
    silent = true,
    on_done = function() end,
    on_error = function() end,
  })

  return true
end

-----------------------------------------------------------------------
-- CodeCompanion patches (config time, after setup)
-----------------------------------------------------------------------

function M.install()
  -- The built-in agent group can suppress the standard chat system
  -- prompt. Preserve its original instructions and append the Glimmer
  -- instructions when that suppression is active.
  local agent = require('codecompanion.config').interactions.chat.tools.groups.agent

  local original = agent.system_prompt

  agent.system_prompt = function(group, ctx)
    local base = original(group, ctx)

    local adapter = ctx and ctx.adapter

    local name = type(adapter) == 'table' and adapter.name or adapter

    if name ~= M.ADAPTER or not agent.opts.ignore_system_prompt then
      return base
    end

    return M.system_prompt {
      adapter = {
        name = M.ADAPTER,
      },

      default_system_prompt = base,
    }
  end

  -- Glimmer chats do not attach MCP server tools automatically: the
  -- default firefox-devtools server adds 37 browser tools (about 20 KB
  -- of schemas) to every request. Servers still start globally, so a
  -- Glimmer chat can opt in with @{mcp:<server>}. Other adapters are
  -- unchanged. Skipping here, rather than removing the group later,
  -- matters: ToolRegistry:remove_group clears the agent group's
  -- ignore_system_prompt flag and re-adds the standard system prompt.
  local chat_helpers = require 'codecompanion.interactions.chat.helpers'
  local start_mcp_servers = chat_helpers.start_mcp_servers

  if type(start_mcp_servers) == 'function' then
    chat_helpers.start_mcp_servers = function(chat, ...)
      if M.is_glimmer(chat) then
        return
      end

      return start_mcp_servers(chat, ...)
    end
  end
end

-----------------------------------------------------------------------
-- Commands
-----------------------------------------------------------------------

local function current_chat()
  return require('codecompanion').buf_get_chat(vim.api.nvim_get_current_buf())
end

local function prompt_check()
  local chat = current_chat()

  if not chat then
    print 'Run inside a CodeCompanion chat.'
    return
  end

  local parts = {}

  for _, m in ipairs(chat.messages or {}) do
    if m.role == 'system' and type(m.content) == 'string' then
      parts[#parts + 1] = m.content
    end
  end

  local s = table.concat(parts, '\n')

  local function has(text)
    return text ~= '' and s:find(text, 1, true) ~= nil
  end

  vim.print {
    adapter = chat.adapter.name,
    bytes = #s,

    agent = has 'You are an automated coding agent',

    markdown = has(require('config.glimmer_tools').instructions() or ''),

    regex = has 'is_regexp',

    navigation = has 'use project_map for layout',

    snapshot = has 'Project snapshot (filtered)',
  }
end

local function output_check()
  local chat = current_chat()

  if not M.is_glimmer(chat) then
    print 'Run inside a Glimmer chat.'
    return
  end

  vim.print(navigation.output_report(chat))
end

local function show_stats()
  local chat = current_chat()

  if not M.is_glimmer(chat) then
    print 'Run inside a Glimmer chat.'
    return
  end

  local ok, report = pcall(require('config.glimmer_instrumentation').format_report, chat.bufnr)

  if not ok then
    print 'Request statistics are unavailable.'
    return
  end

  -- Long reports overflow the message area, so open a scratch
  -- buffer below; q closes it and the buffer is wiped when hidden.
  local lines = vim.split(report, '\n', { plain = true })

  vim.cmd 'botright new'

  local buf = vim.api.nvim_get_current_buf()

  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  pcall(vim.api.nvim_buf_set_name, buf, 'glimmer-stats-' .. chat.bufnr .. '-' .. buf)
  vim.api.nvim_win_set_height(0, math.min(#lines + 1, math.max(5, math.floor(vim.o.lines / 3))))
  vim.keymap.set('n', 'q', '<cmd>close<cr>', { buffer = buf, nowait = true, desc = 'Close Glimmer statistics' })
end

local function clear_stats()
  local chat = current_chat()

  if not M.is_glimmer(chat) then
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
end

local function reasoning(arg)
  local levels = table.concat(M.REASONING_EFFORTS, '|')

  if arg == 'default' then
    vim.g.glimmer_reasoning_effort = nil
  elseif vim.tbl_contains(M.REASONING_EFFORTS, arg) then
    vim.g.glimmer_reasoning_effort = arg
  elseif arg ~= '' then
    print(string.format('Usage: :Glimmer reasoning [%s|default]', levels))
    return
  end

  local effort = M.reasoning_effort()
  local note = effort == M.DEFAULT_REASONING_EFFORT and ' (default)' or ''

  print(string.format('Glimmer reasoning effort: %s%s; applies from the next request.', effort, note))
end

local function trust_command(arg)
  local action, cmd = (arg or ''):match '^(%S*)%s*(.-)$'
  local root = require('config.glimmer_tools').workspace_root()

  if not root then
    print 'Trusted commands need a project directory as the working directory (not ~ or /).'
    return
  end

  if (action == 'add' or action == 'remove') and cmd ~= '' then
    local changed = trust[action](root, cmd)
    local verb = action == 'add' and (changed and 'Trusted' or 'Already trusted') or (changed and 'Removed' or 'Not trusted')

    print(string.format('%s in %s: %s', verb, vim.fn.fnamemodify(root, ':~'), cmd))
    return
  elseif action ~= '' and action ~= 'list' then
    print 'Usage: :Glimmer trust [list | add COMMAND | remove COMMAND]'
    return
  end

  local list = trust.trusted_commands(root)
  local lines =
    { string.format('Trusted commands in %s (run without a prompt in Glimmer chats, except after external content):', vim.fn.fnamemodify(root, ':~')) }

  for _, c in ipairs(list) do
    lines[#lines + 1] = '  ' .. c
  end

  if #list == 0 then
    lines[#lines + 1] = '  none; add one with :Glimmer trust add COMMAND'
  end

  print(table.concat(lines, '\n'))
end

local subcommands = {
  trust = { run = trust_command, desc = 'list, add or remove exact commands trusted in this project' },
  stats = { run = show_stats, desc = 'request and tool statistics for this chat' },
  reasoning = { run = reasoning, desc = 'show or set the reasoning effort (low|medium|high|xhigh|default)' },
  clear = { run = clear_stats, desc = 'clear statistics for this chat' },

  nav = {
    run = function(arg)
      navigation.check(arg)
    end,
    desc = 'check navigation, optionally reading a project-relative path',
  },

  prompt = { run = prompt_check, desc = 'check what the system prompt contains' },
  output = { run = output_check, desc = 'check tool output delivery' },

  health = {
    run = function()
      vim.cmd 'checkhealth config.glimmer'
    end,
    desc = 'run :checkhealth config.glimmer',
  },
}

local subcommand_order = { 'stats', 'clear', 'reasoning', 'trust', 'nav', 'prompt', 'output', 'health' }

local function usage()
  local lines = { 'Usage: :Glimmer {subcommand}' }

  for _, name in ipairs(subcommand_order) do
    lines[#lines + 1] = string.format('  %-9s %s', name, subcommands[name].desc)
  end

  print(table.concat(lines, '\n'))
end

---Run a :Glimmer subcommand from its argument string, for example
---'stats' or 'nav lua/config/glimmer_stats.lua'.
function M.command(args)
  local name, rest = (args or ''):match '^%s*(%S*)%s*(.-)%s*$'
  local sub = subcommands[name]

  if not sub then
    usage()
    return
  end

  sub.run(rest)
end

---Completion for :Glimmer: subcommand names for the first argument.
function M.complete(arglead, cmdline)
  local candidates

  if cmdline:match '^%s*Glimmer!?%s+%S*$' then
    candidates = subcommand_order
  elseif cmdline:match '^%s*Glimmer!?%s+reasoning%s+%S*$' then
    candidates = vim.list_extend(vim.list_slice(M.REASONING_EFFORTS), { 'default' })
  elseif cmdline:match '^%s*Glimmer!?%s+trust%s+%S*$' then
    candidates = { 'list', 'add', 'remove' }
  elseif cmdline:match '^%s*Glimmer!?%s+trust%s+remove%s+' then
    local root = require('config.glimmer_tools').workspace_root()
    return root and trust.trusted_commands(root) or {}
  else
    return {}
  end

  return vim.tbl_filter(function(name)
    return name:sub(1, #arglead) == arglead
  end, candidates)
end

local function define_commands()
  vim.api.nvim_create_user_command('Glimmer', function(cmd)
    M.command(cmd.args)
  end, {
    desc = 'Glimmer: stats, clear, reasoning, trust, nav, prompt, output, health',
    nargs = '*',
    complete = M.complete,
    force = true,
  })

  -- Earlier command names, kept as aliases.
  local aliases = {
    GlimmerStats = 'stats',
    GlimmerStatsClear = 'clear',
    GlimmerNavCheck = 'nav',
    GlimmerPromptCheck = 'prompt',
    GlimmerOutputCheck = 'output',
  }

  for alias, name in pairs(aliases) do
    vim.api.nvim_create_user_command(alias, function(cmd)
      subcommands[name].run(cmd.args)
    end, {
      desc = 'Alias for :Glimmer ' .. name,
      nargs = name == 'nav' and '?' or 0,
      force = true,
    })
  end
end

-----------------------------------------------------------------------
-- Autocmds and commands (init time)
-----------------------------------------------------------------------

function M.setup()
  -- Count finished tool calls per Glimmer chat for :GlimmerStats. The
  -- orchestrator sets tools.status for this call before firing the
  -- event. Only a SHA-256 digest of the name and arguments is passed
  -- on, to detect identical repeated calls; arguments are not stored.
  vim.api.nvim_create_autocmd('User', {
    pattern = 'CodeCompanionToolFinished',
    group = vim.api.nvim_create_augroup('GlimmerToolStats', { clear = true }),

    callback = function(args)
      local data = args.data or {}

      if type(data.name) ~= 'string' or type(data.bufnr) ~= 'number' then
        return
      end

      local ok, chat = pcall(require('codecompanion').buf_get_chat, data.bufnr)

      if not ok or not M.is_glimmer(chat) then
        return
      end

      local digest_ok, digest = pcall(vim.fn.sha256, data.name .. '\0' .. vim.inspect(data.args or {}))
      local status = chat.tools and chat.tools.status

      pcall(require('config.glimmer_stats').record_tool, data.bufnr, data.name, status ~= 'error', digest_ok and digest or nil)
    end,
  })

  vim.api.nvim_create_autocmd('User', {
    pattern = 'CodeCompanionChatCreated',
    group = vim.api.nvim_create_augroup('GlimmerChatCreated', { clear = true }),

    callback = function(args)
      local bufnr = args.data and args.data.bufnr

      if not bufnr then
        return
      end

      local chat = require('codecompanion').buf_get_chat(bufnr)

      navigation.bind(chat)

      if not chat then
        return
      end

      -- Drop retained request statistics when the chat is
      -- permanently destroyed, so they cannot outlive the buffer.
      chat:add_callback('on_closed', function(c)
        local ok, stats = pcall(require, 'config.glimmer_stats')

        if ok and type(stats) == 'table' and type(stats.clear) == 'function' then
          pcall(stats.clear, c.bufnr)
        end

        trust.forget(c.bufnr)
      end)

      -- In Glimmer chats, number and limit read_file results, state the
      -- exit status of successful run_command results, and wrap external
      -- content as untrusted (config.glimmer.trust) (CodeCompanion
      -- reads output.content back after this callback, which is its
      -- documented way to adjust tool output), then record each output's
      -- size for :Glimmer stats. Other tools' outputs are never modified.
      chat:add_callback('on_tool_output', function(c, output)
        if M.is_glimmer(c) and type(output) == 'table' and type(output.tool) == 'string' and type(output.content) == 'string' then
          if output.tool == 'read_file' then
            local ok, limited = pcall(M.format_read_file, output.content, M.READ_FILE_LIMIT)

            if ok and type(limited) == 'string' then
              output.content = limited
            end
          elseif output.tool == 'run_command' then
            local ok, annotated = pcall(M.annotate_run_command, output.content)

            if ok and type(annotated) == 'string' then
              output.content = annotated
            end
          elseif trust.is_external_tool(output.tool) then
            -- Web, MCP and unknown tools: mark the chat untrusted before
            -- the model sees the content, and label it as data.
            trust.mark_untrusted(c, output.tool)
            output.content = trust.wrap_external(output.tool, output.content)
          end

          pcall(require('config.glimmer_stats').record_tool_output, c.bufnr, output.tool, #output.content)
          M.note_tool_use(c)
        end
      end)

      -- Continue Glimmer turns that end without a completion marker.
      chat:add_callback('on_before_submit', function(c)
        if M.is_glimmer(c) then
          pcall(trust.scan_messages, c) -- content added from a URL
        end

        M.on_before_submit(c)
      end)

      chat:add_callback('on_completed', function(c, result)
        M.on_turn_completed(c, result)
      end)
    end,
  })

  -- Glimmer chats always start in approval mode `ask`.
  vim.api.nvim_create_autocmd('User', {
    pattern = 'CodeCompanionChatAdapter',

    group = vim.api.nvim_create_augroup('CodeCompanionGlimmerApprovals', { clear = true }),

    callback = function(args)
      require('config.glimmer_tools').on_chat_adapter(args)
    end,
  })

  define_commands()
end

return M
