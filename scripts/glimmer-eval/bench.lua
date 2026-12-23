-- One unattended Glimmer benchmark run in headless Neovim (started by
-- run-benchmark.sh). Uses the deployed Neovim config and opens the chat the
-- way <leader>mg does, so tools, rules and approval policy are the real ones.
--
-- Contacts only the Glimmer server configured in the adapter. Any tool call
-- that would show an approval prompt is rejected, never accepted, so a run
-- cannot do more than the approval policy allows without asking. The one
-- exception is opt-in for edit checks (GLIMMER_BENCH_ALLOW_EDIT=1, used by
-- run-edit-check.sh in a throwaway project): edit_file on a path inside
-- the working directory is accepted, and with GLIMMER_BENCH_ALLOW_CMD
-- (run-impl-check.sh) run_command for exactly that command string, alone
-- or followed by `2>&1`, optionally with a trailing `; echo "exit:$?"`
-- (Glimmer appends one out of habit; a user would approve it).
--
-- Environment: GLIMMER_BENCH_PROMPT (prompt file), GLIMMER_BENCH_OUT
-- (existing output directory), GLIMMER_BENCH_LEVEL (reasoning effort or
-- "default"), GLIMMER_BENCH_TIMEOUT_MS (optional, default 20 minutes),
-- GLIMMER_BENCH_FETCH_FILE and GLIMMER_BENCH_FETCH_URL (optional: attach the
-- file's text as if /fetch had retrieved it from that URL),
-- GLIMMER_BENCH_TRUST (optional: trust that exact command in the working
-- directory, in a store under the output directory) and
-- GLIMMER_BENCH_TRUST_BRIEF=0 (leave it out of the system prompt).
-- Writes answer.md (final response), transcript.md (chat buffer),
-- tools.txt (the first lines of each tool result), stats.txt (:Glimmer
-- stats report) and run.log.

local PROMPT_FILE = assert(vim.env.GLIMMER_BENCH_PROMPT, 'GLIMMER_BENCH_PROMPT not set')
local OUT = assert(vim.env.GLIMMER_BENCH_OUT, 'GLIMMER_BENCH_OUT not set')
local LEVEL = vim.env.GLIMMER_BENCH_LEVEL or 'default'
local TIMEOUT_MS = tonumber(vim.env.GLIMMER_BENCH_TIMEOUT_MS or '') or 20 * 60 * 1000

-- A run is over when no request or tool has been active for this long
-- (automatic continuation submits within a fraction of a second).
local IDLE_MS = 8000

local log = {}
local T0 = vim.uv.hrtime()

local function say(fmt, ...)
  log[#log + 1] = string.format('[%7.1fs] ' .. fmt, (vim.uv.hrtime() - T0) / 1e9, ...)
end

local function write(name, text)
  local f = assert(io.open(OUT .. '/' .. name, 'w'))
  f:write(text)
  f:close()
end

local function finish(code, msg)
  say('%s', msg)
  write('run.log', table.concat(log, '\n') .. '\n')
  vim.cmd(code == 0 and 'qa!' or 'cq!')
end

local ok, err = xpcall(function()
  local glimmer = require 'config.glimmer'

  if LEVEL == 'default' then
    vim.g.glimmer_reasoning_effort = nil
  elseif vim.tbl_contains(glimmer.REASONING_EFFORTS, LEVEL) then
    vim.g.glimmer_reasoning_effort = LEVEL
  else
    error('unsupported level ' .. LEVEL)
  end

  -- The run submits at once, so a prompt-cache warm-up would only add a
  -- request; keep runs comparable with earlier ones.
  vim.g.glimmer_warm_cache = false

  -- Before the chat opens: the system prompt lists trusted commands.
  local trust_cmd = vim.env.GLIMMER_BENCH_TRUST
  if trust_cmd and trust_cmd ~= '' then
    local trust = require 'config.glimmer.trust'
    trust.store_path = function()
      return OUT .. '/trusted-commands.json'
    end
    trust.add(assert(require('config.glimmer_tools').workspace_root(), 'no workspace root'), trust_cmd)
    if vim.env.GLIMMER_BENCH_TRUST_BRIEF == '0' then
      trust.brief = function()
        return ''
      end
    end
  end

  require('lazy').load { plugins = { 'codecompanion.nvim' } }

  -- Reject every approval prompt (see the header).
  local approval_prompt = require 'codecompanion.interactions.chat.helpers.approval_prompt'
  local labels = require 'codecompanion.interactions.chat.tools.labels'
  local rejected = 0

  local allow_edit = vim.env.GLIMMER_BENCH_ALLOW_EDIT == '1'

  local cwd = vim.fs.normalize(vim.uv.cwd())

  ---The path of an edit_file approval: the tool prompt "Edit `path`?" or
  ---the diff review titled "Proposed changes for `path`:".
  local function edit_path(opts)
    if opts.name == 'edit_file' and type(opts.prompt) == 'string' then
      return opts.prompt:match '^Edit `([^`]+)`%?'
    end

    if opts.name == nil and type(opts.title) == 'string' then
      return opts.title:match '^Proposed changes for `([^`]+)`:'
    end
  end

  local allow_cmd = vim.env.GLIMMER_BENCH_ALLOW_CMD

  ---The command of a pending run_command call, from the call's own
  ---arguments in the chat history (not from the prompt text).
  local function pending_cmd(chat, opts)
    if opts.name ~= 'run_command' or not opts.call_id then
      return nil
    end

    for i = #chat.messages, 1, -1 do
      for _, call in ipairs((chat.messages[i].tools or {}).calls or {}) do
        if (call.call_id or call.id) == opts.call_id then
          local ok, args = pcall(vim.json.decode, call['function'] and call['function'].arguments or '')
          return ok and type(args) == 'table' and args.cmd or nil
        end
      end
    end
  end

  local function cmd_allowed(cmd)
    if not (allow_cmd and cmd) then
      return false
    end
    cmd = cmd:gsub(';%s*echo%s+["\']?[%w_]*[:= ]?%$%?["\']?%s*$', '')
    return cmd == allow_cmd or cmd == allow_cmd .. ' 2>&1'
  end

  approval_prompt.request = function(chat, opts)
    local cmd = pending_cmd(chat, opts)

    if cmd_allowed(cmd) then
      say('approval prompt for run_command %s: accepted', cmd)

      for _, choice in ipairs(opts.choices or {}) do
        if choice.label == labels.accept then
          vim.schedule(choice.callback)
          return
        end
      end
    end

    local path = edit_path(opts)
    local full = path and not path:find('..', 1, true) and vim.fs.normalize(vim.fn.fnamemodify(path, ':p'))
    local inside = full and full:sub(1, #cwd + 1) == cwd .. '/'
    local want = labels.reject

    if allow_edit and inside then
      want = labels.accept
      say('approval prompt for edit_file %s: accepted', path)
    else
      rejected = rejected + 1
      say('approval prompt for %s: rejected%s', tostring(opts.name or opts.title), cmd and (' (' .. cmd .. ')') or '')
    end

    for _, choice in ipairs(opts.choices or {}) do
      if choice.label == want then
        vim.schedule(choice.callback)
        return
      end
    end
  end

  vim.ui.input = function(_, callback)
    callback 'Benchmark runs are unattended; this call needs approval, so it was rejected.'
  end

  -- Track activity to detect the end of the task.
  local active, events, last_activity = 0, 0, vim.uv.now()

  local function touch(delta)
    return function()
      active = math.max(0, active + delta)
      events = events + 1
      last_activity = vim.uv.now()
    end
  end

  for pattern, delta in pairs { CodeCompanionRequestStarted = 1, CodeCompanionRequestFinished = -1, CodeCompanionToolsStarted = 1, CodeCompanionToolsFinished = -1 } do
    vim.api.nvim_create_autocmd('User', { pattern = pattern, callback = touch(delta) })
  end

  glimmer.open_chat()

  local chat

  vim.wait(5000, function()
    chat = require('codecompanion').buf_get_chat(vim.api.nvim_get_current_buf())
    return chat ~= nil and vim.api.nvim_buf_get_lines(chat.bufnr, -2, -1, false)[1]:find('@{navigate}', 1, true) ~= nil
  end, 50)

  if not chat then
    error 'Glimmer chat did not open'
  end

  local prompt = table.concat(vim.fn.readfile(PROMPT_FILE), '\n')
  local last = vim.api.nvim_buf_line_count(chat.bufnr)
  local line = vim.api.nvim_buf_get_lines(chat.bufnr, last - 1, last, false)[1]
  local lines = vim.split(prompt, '\n', { plain = true })

  lines[1] = line .. lines[1]
  vim.api.nvim_buf_set_lines(chat.bufnr, last - 1, last, false, lines)
  say('level=%s prompt=%s', LEVEL, PROMPT_FILE)

  -- The same message and context /fetch adds (slash_commands/builtin/fetch.lua).
  local fetch_file, fetch_url = vim.env.GLIMMER_BENCH_FETCH_FILE, vim.env.GLIMMER_BENCH_FETCH_URL
  if fetch_file and fetch_url then
    local text = table.concat(vim.fn.readfile(fetch_file), '\n')
    chat:add_message(
      { role = 'user', content = string.format('<attachment url="%s">%s</attachment>', fetch_url, text) },
      { context = { id = '<url>' .. fetch_url .. '</url>', url = fetch_url }, visible = false }
    )
    say('attached %s as %s', fetch_file, fetch_url)
  end

  chat:submit()

  local started = vim.uv.now()

  local done = vim.wait(TIMEOUT_MS, function()
    if active > 0 or chat.current_request ~= nil then
      last_activity = vim.uv.now()
      return false
    end

    return events > 0 and vim.uv.now() - last_activity > IDLE_MS
  end, 200)

  say('wall=%.1fs events=%d rejected_prompts=%d', (vim.uv.now() - started) / 1000, events, rejected)

  local answer

  for i = #chat.messages, 1, -1 do
    local m = chat.messages[i]

    if m.role == 'llm' and type(m.content) == 'string' and m.content:match '%S' then
      answer = m.content
      break
    end
  end

  -- The start of each tool result as the model received it.
  local tool_lines = {}

  for _, m in ipairs(chat.messages) do
    if m.role == 'tool' and type(m.content) == 'string' then
      tool_lines[#tool_lines + 1] = '--- ' .. tostring(m.tools and m.tools.call_id or '?') .. '\n' .. table.concat(vim.list_slice(vim.split(m.content, '\n', { plain = true }), 1, 6), '\n')
    end
  end

  write('tools.txt', table.concat(tool_lines, '\n') .. '\n')
  write('answer.md', answer or '')
  write('transcript.md', table.concat(vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false), '\n') .. '\n')
  write('stats.txt', require('config.glimmer_instrumentation').format_report(chat.bufnr) .. '\n')

  if not done then
    finish(3, 'TIMEOUT: the task did not finish in time')
  elseif not answer then
    finish(4, 'NO ANSWER: no final response was found')
  else
    finish(0, 'done')
  end
end, debug.traceback)

if not ok then
  finish(5, 'ERROR: ' .. tostring(err))
end
