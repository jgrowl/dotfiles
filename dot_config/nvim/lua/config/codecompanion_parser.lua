-- CodeCompanion Markdown prompt compatibility correction.
--
-- The installed CodeCompanion (20.6.0, 652e358) extracts the current user
-- draft in `parser.messages` from `queries/markdown/chat.scm`, which only
-- captures content under H2 (`atx_h2_marker`) sections. Two silent
-- truncations follow:
--
--   * An H1 section produces no captures at all, so everything from the
--     first `#` heading onward is dropped.
--   * An arbitrary H2 heading captures a new `role`, resetting the
--     parser's `last_role` so subsequent content is no longer collected
--     (unless the heading happens to equal the configured user role).
--
-- The correction does not replace the upstream parser and does not
-- reconstruct Markdown from Tree-sitter nodes. `Chat:submit` already
-- passes the authoritative draft boundary: `chat.header_line`, the
-- 1-based row of the current user header, maintained by
-- `BufferPrompt:start_next_message` / `ready_for_input` from
-- `chat.builder.state.current_header_line`. The wrapper reads the buffer
-- verbatim from that row and returns it, applying only these two
-- transformations:
--
--   * Removal of a genuine editor-generated leading context block
--     (`> Context:` followed by `> - ...` items), and
--   * a final `vim.trim` around the concatenated draft.
--
-- Ordinary user-authored blockquotes are preserved, including ones at
-- the start of a draft: unlike upstream `helpers.strip_context`, which
-- removes every leading `>` line, the wrapper only strips a block that
-- carries the `> Context:` header and at least one `> - ` item.
--
-- Registered context items (`> - <file>...</file>` etc.) are removed
-- here rather than left to `Context:remove`: that step blanks the
-- 0-based `cc_context` capture range as if it were 1-based Lua
-- indices, so a blockquote that does not start at row 0 (for example a
-- marker after user content) is left in place, and a genuine multi-line
-- blockquote can be damaged. Removing registered items at extraction
-- keeps the submitted content identical to what upstream intends;
-- `Context:remove` then has nothing left to strip.
--
-- Message-boundary safety
-- ------------------------
-- A role heading alone does not establish a genuine message boundary;
-- user-authored Markdown can contain literal `## <role>` lines. The
-- wrapper therefore only trusts `header_line` when it corroborates the
-- chat's own state: the row must be a `## <user-role>` header *and*,
-- when `chat.builder.state.current_header_line` is available, equal
-- `current_header_line + 1`. A stale `header_line` (pointing at an
-- earlier user message or into assistant output) is rejected: the
-- wrapper returns `nil` rather than falling back to the original
-- parser, whose role-change section-bounding can still combine a
-- stale user header with later turns.
--
-- Returning `nil` alone is not sufficient: `Chat:submit` proceeds on
-- history alone when `parser.messages` returns nil and the chat already
-- holds user messages, dispatching the history and appending a
-- fabricated `blank_prompt` user message. To prevent that, `install()`
-- also wraps `Chat:submit` with a submission-boundary guard. The guard
-- classifies the boundary before anything runs: a row that is not the
-- current user header (and not within the two-row preamble window
-- above it, where the draft is extracted from the current header
-- itself) is an *invalid boundary* and the submit is refused before
-- `prepare_submit` can write a preamble, before history is mutated,
-- and before any request is dispatched. A *valid but empty* draft
-- (current header, no content) is not an invalid boundary: it passes
-- through untouched, preserving upstream's intentional blank-prompt
-- and tool-continuation behavior. `auto_submit` and `regenerate`
-- submits never parse the buffer, so they are never guarded.
--
-- When the boundary is trusted, the draft runs to the end of the
-- buffer verbatim: role-like headings (user, LLM, or tool) inside it
-- are preserved, because cutting at an unfenced `## <llm-role>`
-- heading would silently drop legitimate user-authored Markdown.
-- A rendered assistant turn is never below a trusted header --
-- rendering one moves the builder's record to that header -- and
-- restored boundaries only reach extraction when no unfenced LLM
-- heading follows the trailing header, so end-of-buffer extraction
-- cannot absorb a following assistant turn. See `limitations` in
-- `report()` for the full ambiguity note.
--
-- Upgrade safety: the wrapper is installed only after a behavioral
-- probe proves the installed `parser.messages` truncates H1 and H2
-- drafts. A fixed upstream, a missing/unrecognized API, or an explicit
-- opt-out leaves the original parser untouched. The module is
-- idempotent: repeated `install()` calls never nest wrappers.
--
-- Emergency switch: set `vim.g.codecompanion_parser_compat = false`
-- before plugin setup (or call `disable()`, which sets it), then
-- clear the global and call `install()` to re-enable. Use the
-- `CodeCompanionParserCheck` command for status.

local M = {}

-- Version this correction was developed and verified against.
M.upstream_commit = "652e3584987ba559151b36c359e1bc918e46541f"

-- `utils.notify` is required lazily inside the guard so the module
-- loads without the plugin's utility module on the path.
local function notify_user(message)
  local ok, utils = pcall(require, "codecompanion.utils")
  if ok and type(utils) == "table" and type(utils.notify) == "function" then
    utils.notify(message, vim.log.levels.WARN)
  end
end

-- Registry key used to recognize a wrapped `parser.messages`.
-- (Functions cannot carry fields in LuaJIT, so identity is tracked
-- here rather than as a property on the function itself.)
local installed_wrapper = nil

-- Probe markers are deliberately synthetic and unique to this module.
local PROBE = {
  h1 = { "PROBE-H1-A intro", "", "# PROBE-H1-SECTION", "", "PROBE-H1-B body" },
  h2 = { "PROBE-H2-A intro", "", "## PROBE-H2-SECTION", "", "PROBE-H2-B body" },
}

local state = {
  installed = false, -- a wrapper is currently installed
  active = false, -- the wrapper is installed and is the live parser.messages
  original = nil, -- upstream parser.messages, preserved for the wrapper's fallback
  h1_pass = nil, -- upstream behavioral probe: H1 draft survived intact
  h2_pass = nil, -- upstream behavioral probe: H2 draft survived intact
  corrected_h1_pass = nil, -- wrapper behavioral probe: H1 draft survived intact
  corrected_h2_pass = nil, -- wrapper behavioral probe: H2 draft survived intact
  api_ok = false, -- expected upstream API is present
  failure = nil, -- reason the correction is not active, if it is not
  disabled = false, -- emergency switch was used
  original_submit = nil, -- upstream Chat.submit, preserved for the guard wrapper
  original_ready_for_input = nil, -- upstream Chat.ready_for_input, preserved for the guard wrapper
  submit_guard_active = false, -- the Chat:submit / ready_for_input guards are installed and live
  install_deferred = false, -- install() was deferred out of textlock and has not yet run
}

-----------------------------------------------------------------------
-- Small helpers
-----------------------------------------------------------------------

local function set_failure(reason)
  state.failure = reason
end

local function clear_failure()
  state.failure = nil
end

-- Resolve a role that may be a function of the adapter. When a chat is
-- available, prefer the role the chat itself was built with
-- (`chat.ui.roles`, resolved against `chat.adapter`); otherwise fall
-- back to the global config, resolving functions against a synthetic
-- adapter. Probe headings never equal either form.
local function role_value(role, adapter)
  if type(role) == "function" then
    local ok, value = pcall(role, adapter or { name = "test_adapter", formatted_name = "Test" })
    if ok and type(value) == "string" and value ~= "" then
      return value
    end
    return nil
  end
  if type(role) == "string" and role ~= "" then
    return role
  end
  return nil
end

---Resolve the configured user and LLM role header strings.
---@param chat? table
---@return string|nil user, string|nil llm
local function resolve_roles(chat)
  if type(chat) == "table" and type(chat.ui) == "table" and type(chat.ui.roles) == "table" then
    local user = role_value(chat.ui.roles.user, chat.adapter)
    local llm = role_value(chat.ui.roles.llm, chat.adapter)
    if user or llm then
      return user, llm
    end
  end
  local ok, config = pcall(require, "codecompanion.config")
  if not ok or type(config) ~= "table" then
    return nil, nil
  end
  local roles = config.interactions and config.interactions.chat and config.interactions.chat.roles
  if type(roles) ~= "table" then
    return nil, nil
  end
  return role_value(roles.user, type(chat) == "table" and chat.adapter or nil),
    role_value(roles.llm, type(chat) == "table" and chat.adapter or nil)
end

---Whether the installed parser module exposes the API this correction
---relies on. Anything else is treated as an unrecognized upstream and
---the original parser is left alone.
---@param parser table
---@return boolean
local function api_present(parser)
  if type(parser) ~= "table" then
    return false
  end
  if type(parser.messages) ~= "function" or type(parser.headers) ~= "function" then
    return false
  end
  local ok_helpers, helpers = pcall(require, "codecompanion.interactions.chat.helpers")
  if not ok_helpers or type(helpers) ~= "table" or type(helpers.format_role) ~= "function"
    or type(helpers.strip_context) ~= "function" then
    return false
  end
  return true
end

-----------------------------------------------------------------------
-- Synthetic chats for the behavioral probe
-----------------------------------------------------------------------

---Build a fake chat sufficient for `parser.messages` (and the wrapper):
---a scratch buffer with the given draft lines under a synthetic `##`
---header, plus the fields the parser and wrapper dereference.
---@param lines string[]
---@return table|nil fake, string|nil err
local function make_fake_chat(lines)
  local user_role = select(1, resolve_roles(nil))
  if not user_role then
    return nil, "user role is not resolvable"
  end

  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].bufhidden = "wipe"
  vim.bo[bufnr].swapfile = false
  local all = { "## " .. user_role, "" }
  vim.list_extend(all, lines)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, all)

  local fake = {
    bufnr = bufnr,
    header_line = 1,
    parsers = {},
    -- Corroborate header_line the way a real chat does.
    builder = { state = { current_header_line = 0 } },
  }

  local ok_parser, markdown = pcall(vim.treesitter.get_parser, bufnr, "markdown")
  if not ok_parser or not markdown then
    pcall(vim.api.nvim_buf_delete, bufnr, { force = true })
    return nil, "markdown Tree-sitter parser unavailable"
  end
  fake.parsers.markdown = markdown

  return fake
end

local function destroy_fake_chat(fake)
  if fake and fake.bufnr and vim.api.nvim_buf_is_valid(fake.bufnr) then
    pcall(vim.api.nvim_buf_delete, fake.bufnr, { force = true })
  end
end

---Call `fn(fake, header_line)` for a synthetic chat, always cleaning up.
---@param lines string[]
---@param fn fun(fake: table, header_line: number): any
---@return boolean ok, any result, string|nil err
local function probe_call(lines, fn)
  local fake, err = make_fake_chat(lines)
  if not fake then
    return false, nil, err
  end
  local ok, result = pcall(fn, fake, fake.header_line)
  destroy_fake_chat(fake)
  if not ok then
    return false, nil, tostring(result)
  end
  return true, result
end

---Whether the returned message carries every non-blank line of the
---synthetic draft, in order.
---@param lines string[]
---@param message table|nil
---@return boolean
local function draft_survived(lines, message)
  if type(message) ~= "table" or type(message.content) ~= "string" then
    return false
  end
  local expected_lines = {}
  for _, line in ipairs(lines) do
    if line ~= "" then
      expected_lines[#expected_lines + 1] = line
    end
  end
  local expected = table.concat(expected_lines, "\n\n")
  if message.content == expected then
    return true
  end
  -- Upstream joins Tree-sitter captures with "\n\n" but each capture
  -- itself ends in a newline, so its output can carry extra blank
  -- lines. Accept it when every line of the draft appears in order.
  local position = 1
  for _, line in ipairs(expected_lines) do
    local found = message.content:find(line, position, true)
    if not found then
      return false
    end
    position = found + #line
  end
  return true
end

-----------------------------------------------------------------------
-- Boundary validation
-----------------------------------------------------------------------

---Whether the row at `start_range` (1-based) is a `## <role>` header,
---using the same role formatting upstream uses. When `role` is nil
---the row is checked against the chat's user role.
---@param chat table
---@param start_range number
---@param role string|nil
---@return boolean
local function header_is_role(chat, start_range, role)
  local target = role or select(1, resolve_roles(chat))
  if not target then
    return false
  end
  if type(chat) ~= "table" or type(chat.bufnr) ~= "number"
    or type(start_range) ~= "number" or start_range < 1 then
    return false
  end
  if not vim.api.nvim_buf_is_valid(chat.bufnr) then
    return false
  end
  if start_range > vim.api.nvim_buf_line_count(chat.bufnr) then
    return false
  end
  local heading = vim.api.nvim_buf_get_lines(chat.bufnr, start_range - 1, start_range, false)[1] or ""
  local text = heading:match("^##%s+(.-)%s*$")
  if not text then
    return false
  end
  local ok_helpers, helpers = pcall(require, "codecompanion.interactions.chat.helpers")
  if ok_helpers and type(helpers) == "table" and type(helpers.format_role) == "function" then
    return helpers.format_role(text) == target
  end
  return text == target
end

---Whether the row at `start_range` (1-based) is a `## <user-role>`
---header, using the same role formatting upstream uses.
---@param chat table
---@param start_range number
---@return boolean
local function header_is_user(chat, start_range)
  return header_is_role(chat, start_range, nil)
end

---Whether `start_range` corroborates the chat's own record of the
---current header. When `chat.builder.state.current_header_line` is
---available (real chats), `header_line` must equal it plus one (the
---builder's 0-based row versus the 1-based header row). When the
---builder record is unavailable (restored chats, synthetic chats) the
---check cannot be corroborated and this returns false; callers must
---then fall back to the structural restored-chat check rather than
---trusting the row.
---@param chat table
---@param start_range number
---@return boolean
local function header_is_current(chat, start_range)
  if type(chat) == "table" and type(chat.builder) == "table" and type(chat.builder.state) == "table"
    and type(chat.builder.state.current_header_line) == "number" then
    return start_range == chat.builder.state.current_header_line + 1
  end
  return false
end

---The current user header row (1-based), when the builder's record can
---be trusted. The builder sets `current_header_line` only when it
---writes a header (or when a split prompt is reset), and `start_next_message`
---derives `header_line` from it; a row within a few lines above that
---header is the split-prompt preamble / regeneration's just-written
---header, not a stale boundary, so the draft is extracted from the
---current header itself.
---@param chat table
---@return number|nil
local function current_header_row(chat)
  if type(chat) == "table" and type(chat.builder) == "table" and type(chat.builder.state) == "table"
    and type(chat.builder.state.current_header_line) == "number" then
    return chat.builder.state.current_header_line + 1
  end
  return nil
end

local function is_fence_marker(line)
  return line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
end

---Whether `marker` closes the open `fence` run: same character, at
---least as long, and nothing else on the line.
---@param marker string
---@param fence string
---@param line string
---@return boolean
local function closes_fence(marker, fence, line)
  return marker:sub(1, 1) == fence:sub(1, 1) and #marker >= #fence and vim.trim(line) == marker
end

---Whether a heading at `row` (1-based) is outside a fenced code
---block. A heading inside a fence is content, not a boundary.
---@param chat table
---@param row number 1-based
---@return boolean
local function is_unfenced_row(chat, row)
  if type(chat) ~= "table" or type(chat.bufnr) ~= "number" or type(row) ~= "number"
    or not vim.api.nvim_buf_is_valid(chat.bufnr) then
    return false
  end
  local count = vim.api.nvim_buf_line_count(chat.bufnr)
  if row < 1 or row > count then
    return false
  end
  local fence = nil
  local lines = vim.api.nvim_buf_get_lines(chat.bufnr, 0, row - 1, false)
  for _, line in ipairs(lines) do
    local marker = is_fence_marker(line)
    if marker and not fence then
      fence = marker
    elseif marker and fence and closes_fence(marker, fence, line) then
      fence = nil
    end
  end
  return fence == nil
end

---Whether a `## <user-role>` heading at `row` (1-based) is a genuine
---draft start rather than a user-authored literal inside a fenced code
---block. A heading inside a fence is content, not a boundary.
---@param chat table
---@param row number 1-based
---@return boolean
local function is_genuine_user_header(chat, row)
  return is_unfenced_row(chat, row)
end

---The row of the last genuine unfenced `## <user-role>` header in the
---buffer (1-based), or nil when there is none. This is the only
---structural fact a restored chat offers, since its builder never
---writes a header during restore.
---@param chat table
---@return number|nil
local function last_genuine_user_header(chat)
  if type(chat) ~= "table" or type(chat.bufnr) ~= "number"
    or not vim.api.nvim_buf_is_valid(chat.bufnr) then
    return nil
  end
  local count = vim.api.nvim_buf_line_count(chat.bufnr)
  for row = count, 1, -1 do
    if header_is_user(chat, row) and is_genuine_user_header(chat, row) then
      return row
    end
  end
  return nil
end

---Count the submitted user messages in `chat.messages`. History
---messages carry `config.constants.USER_ROLE` ("user"), distinct
---from the display role used in buffer headers. The count is the
---structural evidence for how many buffer user sections are already
---submitted; it never compares message content.
---@param chat table
---@return number
local function submitted_user_message_count(chat)
  if type(chat) ~= "table" or type(chat.messages) ~= "table" then
    return 0
  end
  local ok_config, config = pcall(require, "codecompanion.config")
  local user_role = ok_config and type(config) == "table" and type(config.constants) == "table"
    and config.constants.USER_ROLE or "user"
  local count = 0
  for _, message in ipairs(chat.messages) do
    if type(message) == "table" and message.role == user_role then
      count = count + 1
    end
  end
  return count
end

---The rows of all genuine unfenced `## <user-role>` headers in the
---buffer, in buffer order (1-based).
---@param chat table
---@return number[]
local function genuine_user_header_rows(chat)
  local rows = {}
  if type(chat) ~= "table" or type(chat.bufnr) ~= "number"
    or not vim.api.nvim_buf_is_valid(chat.bufnr) then
    return rows
  end
  for row = 1, vim.api.nvim_buf_line_count(chat.bufnr) do
    if header_is_user(chat, row) and is_genuine_user_header(chat, row) then
      rows[#rows + 1] = row
    end
  end
  return rows
end

---The lines of the user section below `header_row`, up to (not
---including) the next genuine unfenced user or LLM-role header, or
---the buffer end. Fenced role-like headings are content, not
---section boundaries.
---@param chat table
---@param header_row number 1-based header row
---@param llm_role string|nil
---@return string[]
local function section_lines(chat, header_row, llm_role)
  local count = vim.api.nvim_buf_line_count(chat.bufnr)
  local end_row = count
  for row = header_row + 1, count do
    if (header_is_user(chat, row) and is_genuine_user_header(chat, row))
      or (llm_role and header_is_role(chat, row, llm_role) and is_unfenced_row(chat, row)) then
      end_row = row - 1
      break
    end
  end
  if end_row < header_row + 1 then
    return {}
  end
  return vim.api.nvim_buf_get_lines(chat.bufnr, header_row, end_row, false)
end

---Whether the section below `header_row` carries any non-blank
---content. Empty sections are builder/rendering artifacts (the
---initial header, or a header written for a turn whose content is
---typed afterwards), not turns.
---@param chat table
---@param header_row number
---@param llm_role string|nil
---@return boolean
local function section_has_content(chat, header_row, llm_role)
  for _, line in ipairs(section_lines(chat, header_row, llm_role)) do
    if vim.trim(line) ~= "" then
      return true
    end
  end
  return false
end

---The row of the current draft's header for a restored chat (1-based),
---or nil when the buffer holds no uniquely establishable unsent
---draft. The decision is positional and content-bearing, never a
---raw header count (a draft itself can contain role-like headings,
---so a count surplus cannot identify a unique boundary, and a
---submitted message can appear after the last rendered assistant
---header, so position after the last LLM header alone is not
---enough):
---
---* The candidate is the last genuine unfenced `## <user-role>`
---  header that (a) carries content of its own, and (b) follows the
---  last genuine unfenced `## <llm-role>` header. Sections after
---  that assistant header are the trailing user turn; empty
---  sections are builder/rendering artifacts, not turns.
---* The trailing turn is accepted only when it is a single section:
---  if a second content-bearing user section follows the last LLM
---  header (or the candidate's section contains a further unfenced
---  role-like heading that would split it), the boundary is
---  ambiguous and this returns nil. Submitting from an earlier
---  header would merge history into the draft, and submitting from
---  a later one would truncate the draft's beginning.
---
---A buffer ending in an assistant turn, or with no content-bearing
---user section after the last LLM header, holds no current draft.
---A buffer with no user header at all has no current draft.
---@param chat table
---@return number|nil
local function trailing_user_header(chat)
  if type(chat) ~= "table" or type(chat.bufnr) ~= "number"
    or not vim.api.nvim_buf_is_valid(chat.bufnr) then
    return nil
  end
  local _, llm_role = resolve_roles(chat)
  if not llm_role then
    return nil
  end
  local headers = genuine_user_header_rows(chat)
  if #headers == 0 then
    return nil
  end
  -- Find the last genuine unfenced LLM-role header; only user
  -- sections after it can be the trailing turn.
  local count = vim.api.nvim_buf_line_count(chat.bufnr)
  local last_llm = 0
  for row = count, 1, -1 do
    if header_is_role(chat, row, llm_role) and is_unfenced_row(chat, row) then
      last_llm = row
      break
    end
  end
  local candidate = nil
  local content_sections = 0
  for _, header_row in ipairs(headers) do
    if header_row > last_llm and section_has_content(chat, header_row, llm_role) then
      content_sections = content_sections + 1
      candidate = header_row
    end
  end
  if content_sections ~= 1 or not candidate then
    return nil
  end
  -- The candidate's own section must not contain a further unfenced
  -- role-like heading: `section_lines` stops at the first one, so a
  -- split means the draft contains role-like headings that restored
  -- state cannot distinguish from genuine boundaries.
  local section = section_lines(chat, candidate, llm_role)
  if #section ~= vim.api.nvim_buf_line_count(chat.bufnr) - candidate then
    return nil
  end
  return candidate
end

---Whether a row above the current user header is close enough to be
---the preamble / just-written-header case rather than a stale
---boundary. The builder writes each role header two rows after the
---previous content, so the rows immediately above a current header
---are the builder's blank separators; the split prompt's
---`set_header_line` points at the end of the buffer, at most two rows
---past the header the builder wrote. The window is exactly two rows:
---wider windows would let a row inside previous content resolve to
---the current draft and mask a stale boundary, so a row further above
---is always treated as stale.
---@param chat table
---@param start_range number
---@return boolean
local function is_near_current_header(chat, start_range)
  local current = current_header_row(chat)
  if not current or type(start_range) ~= "number" then
    return false
  end
  return start_range >= current - 2 and start_range < current
end

---Whether the buffer's last section is an empty user draft. After
---`Chat:finish` (via `ready_for_input`) the buffer ends in a
---`## <user-role>` header with no content below it: the header
---`finish` opened for the next turn, not a draft. The header is
---empty when no non-blank line follows it up to the buffer end.
---A user header followed by any non-blank line is a real draft
---(establishable by `trailing_user_header`) or an ambiguous
---boundary, never an empty one.
---@param chat table
---@return boolean
local function last_section_is_empty_user_header(chat)
  if type(chat) ~= "table" or type(chat.bufnr) ~= "number"
    or not vim.api.nvim_buf_is_valid(chat.bufnr) then
    return false
  end
  local _, llm_role = resolve_roles(chat)
  if not llm_role then
    return false
  end
  local headers = genuine_user_header_rows(chat)
  local candidate = headers[#headers]
  if not candidate then
    return false
  end
  -- A genuine unfenced LLM-role header below the last user header
  -- means the buffer ends in an assistant turn, not an empty draft.
  local count = vim.api.nvim_buf_line_count(chat.bufnr)
  for row = candidate + 1, count do
    if header_is_role(chat, row, llm_role) and is_unfenced_row(chat, row) then
      return false
    end
  end
  return not section_has_content(chat, candidate, llm_role)
end

---Whether a restored chat's builder record is stale after a completed
---turn. `submit` leaves `header_line` at `line_count + 2` (accounting
---for the LLM header the response will render) and the builder record
---at the header the draft was typed under, so after completion the
---record no longer points at the next input boundary. The next
---`ready_for_input` should open a fresh header in that case.
---@param chat table
---@return boolean
local function restored_record_stale(chat)
  local current = current_header_row(chat)
  if not current or type(chat.header_line) ~= "number" then
    return false
  end
  return chat.header_line ~= current
end

---Classify a submit's draft boundary. Returns "valid" when the row is
---the current user header, within the two-row preamble window above
---it, or -- for a restored chat with no builder record -- the trailing
---user header (the unique content-bearing user section after the
---last genuine unfenced LLM-role header, whose own section contains
---no further unfenced role-like heading). Returns "invalid" when the
---boundary is stale, is not a user header, or cannot be established
---safely, in which case the caller must reject the ordinary
---submission rather than guess. This distinction is what lets the
---submission guard refuse stale boundaries without indiscriminately
---rejecting every nil parser result: a valid-but-empty draft still
---returns "valid".
---@param chat table
---@param start_range number
---@return "valid"|"invalid"
local function classify_boundary(chat, start_range)
  local current = current_header_row(chat)
  if current then
    if start_range == current then
      return header_is_user(chat, start_range) and "valid" or "invalid"
    end
    if is_near_current_header(chat, start_range) then
      return (header_is_user(chat, current) and is_genuine_user_header(chat, current)) and "valid" or "invalid"
    end
    return "invalid"
  end
  -- No builder record: a restored chat. `sessions.load` runs
  -- `Chat.new` (which sets header_line from parser.headers against
  -- the initial render) before `restore_lines` re-plants the saved
  -- buffer, so header_line commonly points at row 1, not at the
  -- draft boundary in the saved lines. Recovery is safe only when
  -- the supplied row *is* the trailing user header. A buffer ending
  -- in an assistant turn has no current draft, an earlier header is
  -- stale, and an assistant header is not a draft boundary at all.
  local trailing = trailing_user_header(chat)
  if not trailing or start_range ~= trailing then
    return "invalid"
  end
  return "valid"
end

---Recover a restored chat's draft boundary from authoritative
---structural metadata, without manufacturing builder state. When the
---builder has no record and the buffer ends in a genuine user draft,
---the trailing user header is the only establishable boundary, so
---`chat.header_line` is set to it -- even when the current row is an
---earlier user header, which is exactly the restore artifact
---(`sessions.load` sets `header_line` against the initial render
---before `restore_lines` re-plants the saved buffer). Returns true
---when a boundary was recovered. This runs only from the submission
---guard, before any history mutation; it never guesses an earlier
---header or an assistant turn.
---@param chat table
---@return boolean
local function recover_restored_boundary(chat)
  if current_header_row(chat) then
    return false
  end
  local trailing = trailing_user_header(chat)
  if not trailing then
    return false
  end
  chat.header_line = trailing
  return true
end

---Whether a restored chat needs a fresh input boundary. Production
---state: `sessions.load` leaves the builder's role record at the user
---role (the `Chat.new` default), so `ready_for_input` never starts a
---new header after a restore, and text typed at the end of the buffer
---would be appended to the historical draft and submitted as one.
---The same staleness recurs after the first restored submission:
---`submit` leaves `header_line` at `line_count + 2` while the builder
---record stays at the draft's header, and `ready_for_input` skips
---opening a new header because the role record still says the user
---role. The next turn must be opened explicitly -- the same call
---`ready_for_input` makes after a completed turn -- which writes the
---header and establishes the builder record. No builder state is
---fabricated here; the builder writes it. Returns true when a new
---header was opened.
---
---The opener runs for two shapes of restored buffer:
---
---* A content-bearing trailing user draft (the `trailing_user_header`
---  case), where a fresh header separates the new turn from the
---  unsent draft.
---* An empty trailing user header, which is the header `finish` /
---  `ready_for_input` opened for the next turn before the session
---  was saved. A fresh header is written so the new draft never
---  merges into that already-opened section and `header_line` /
---  the builder record point at the header the new draft is typed
---  under. A buffer ending in an assistant turn has neither shape:
---  it keeps its upstream behavior untouched.
---@param chat table
---@return boolean
local function open_restored_input_boundary(chat)
  if current_header_row(chat) and not restored_record_stale(chat) then
    return false
  end
  if not trailing_user_header(chat) and not last_section_is_empty_user_header(chat) then
    return false
  end
  local ok, prompt = pcall(function()
    return chat.prompt
  end)
  if not ok or type(prompt) ~= "table" or type(prompt.start_next_message) ~= "function" then
    return false
  end
  -- Force the builder to write a header: render an empty user message
  -- with a forced role header, exactly as
  -- `BufferPrompt:start_next_message` would after an assistant turn.
  local ok_config, config = pcall(require, "codecompanion.config")
  if not ok_config or type(config) ~= "table" or type(config.constants) ~= "table" then
    return false
  end
  local ok_add = pcall(chat.add_buf_message, chat,
    { role = config.constants.USER_ROLE, content = "" },
    { force_role = true })
  if not ok_add then
    return false
  end
  local ok_start = pcall(prompt.start_next_message, prompt)
  return ok_start and current_header_row(chat) ~= nil
end

-----------------------------------------------------------------------
-- The correction
-----------------------------------------------------------------------

---Extract the current user draft verbatim from the chat buffer.
---
---`start_range` is the 1-based row of the current user header (the
---`header_line` `Chat:submit` passes). The caller has already verified
---that row is a genuine, current user header. The header row itself is
---skipped and every remaining line to the end of the buffer is
---returned joined by `"\n"`, after the same leading context-block
---stripping and trimming the upstream parser applies. A trusted
---boundary means the buffer below it is the user's draft, so
---role-like headings (user or LLM) are preserved verbatim: cutting at
---an unfenced `## <llm-role>` heading would silently drop legitimate
---user-authored Markdown. A rendered assistant turn is never below a
---trusted header -- rendering one moves the builder's
---`current_header_line` to that header -- and restored boundaries
---only reach extraction when no unfenced LLM heading follows the
---trailing header (see `trailing_user_header`), so end-of-buffer
---extraction cannot absorb a following assistant turn.
---@param chat table
---@param start_range number
---@return { content: string }|nil
local function extract_draft(chat, start_range)
  local first = start_range + 1 -- first draft row (1-based); the header is start_range
  local lines = vim.api.nvim_buf_get_lines(chat.bufnr, first - 1, -1, false)

  -- Remove a genuine editor-generated leading context block: `> Context:`
  -- followed by at least one `> - ` item, ignoring blank lines between
  -- them. Genuine user-authored blockquotes are preserved: a leading
  -- `>` line without the `> Context:` header, or without a following
  -- item, is user content.
  local i = 1
  while i <= #lines and lines[i] == "" do
    i = i + 1
  end
  if i <= #lines and lines[i] == "> Context:" then
    local j = i + 1
    while j <= #lines and lines[j] == "" do
      j = j + 1
    end
    if j <= #lines and lines[j]:match("^> %- ") then
      -- Drop the blockquote run, allowing blank lines between items.
      local k = j
      while k <= #lines and (lines[k]:match("^> ") or lines[k] == "") do
        k = k + 1
      end
      local kept = {}
      for idx = 1, i - 1 do
        kept[#kept + 1] = lines[idx]
      end
      for idx = k, #lines do
        kept[#kept + 1] = lines[idx]
      end
      lines = kept
    end
  end

  -- Remove registered context-item lines (`> - <id>`), outside fenced
  -- code blocks. Upstream `Context:remove` cannot be relied on for
  -- this: it blanks the 0-based `cc_context` capture range as if it
  -- were 1-based, so a marker not at row 0 survives, and a genuine
  -- multi-line blockquote can be damaged. An id is only removed when
  -- it is actually registered on the chat, so unregistered user
  -- blockquotes that merely look like context survive.
  local registered = {}
  if type(chat.context_items) == "table" then
    for _, item in ipairs(chat.context_items) do
      if type(item) == "table" and type(item.id) == "string" then
        registered[item.id] = true
      end
    end
  end
  if next(registered) then
    local kept = {}
    local fence = nil
    for _, line in ipairs(lines) do
      local marker = is_fence_marker(line)
      if marker and not fence then
        fence = marker
      elseif marker and fence and closes_fence(marker, fence, line) then
        fence = nil
      end
      if not fence then
        local id = line:match("^> %- ([^%s]+)$") or line:match("^> %- (.+)$")
        if id and registered[id] then
          -- Drop the item line; a blank line left behind is handled by
          -- the final trim and by blank-line collapsing below.
          goto continue
        end
      end
      kept[#kept + 1] = line
      ::continue::
    end
    lines = kept
  end

  local content = vim.trim(table.concat(lines, "\n"))
  if content == "" then
    -- Preserve the upstream contract: an empty draft is `nil`, not an
    -- empty message (tool auto-submits send no user message).
    return nil
  end

  return { content = content }
end

---The installed replacement for `parser.messages`. When `start_range`
---is a verified current user header, the draft is extracted verbatim;
---an empty draft stays `nil` and the original parser is *not* consulted
---(consulting it could resurrect content from above the header). A
---row within the two-row preamble window above the current user
---header is the split-prompt preamble or regeneration's just-written
---header, so the draft is extracted from the current header itself.
---For a restored chat with no builder record, only the last genuine
---unfenced user header in the buffer is accepted. Anything else -- a
---stale earlier user header, a row into assistant output, a literal
---role heading inside a fence, or a row that is not a user header at
---all -- is rejected with `nil` and the original parser is *not*
---consulted: the original parser's role-change section bounding
---would re-enter user role at a later `## <user-role>` heading and
---combine a stale boundary with later turns.
---@param chat table
---@param start_range number
---@return { content: string }|nil
local function corrected_messages(chat, start_range)
  if classify_boundary(chat, start_range) ~= "valid" then
    -- Invalid or unestablishable boundary: reject rather than falling
    -- back to the original parser.
    return nil
  end
  -- "valid": extract from the current header when the builder knows
  -- it (covering the two-row preamble window), else from the
  -- requested row -- the last genuine user header in a restored chat.
  local current = current_header_row(chat)
  local start = current or start_range
  local ok, result = pcall(extract_draft, chat, start)
  if ok then
    return result -- may be nil for an empty draft; that is the contract
  end
  -- Extraction failed unexpectedly: reject rather than resurrecting
  -- content through the original parser.
  return nil
end

-----------------------------------------------------------------------
-- Submission-boundary guard
-----------------------------------------------------------------------

---Whether the installed chat module exposes the `submit` and
---`ready_for_input` methods the guard wraps. Anything else is treated
---as an unrecognized upstream and the originals are left alone.
---@param chat_module table
---@return boolean
local function submit_api_present(chat_module)
  return type(chat_module) == "table"
    and type(chat_module.submit) == "function"
    and type(chat_module.ready_for_input) == "function"
end

---The installed replacement for `Chat:submit`. It first tries to
---recover a restored chat's boundary from the trailing user header
---(structural metadata only, before any history mutation). It then
---refuses manual submits whose boundary is invalid or cannot be
---established; everything else is delegated unchanged, preserving
---upstream arguments, return values, and exceptions. The check runs
---before `prepare_submit`, so a refused submit cannot write a
---split-prompt preamble, mutate history, or dispatch a request.
---`auto_submit` and `regenerate` submits never parse the buffer and
---are never guarded. A valid-but-empty draft passes through to
---upstream.
---@param chat table
---@param opts? table
local function guarded_submit(chat, opts)
  opts = opts or {}
  if not opts.auto_submit and not opts.regenerate then
    pcall(recover_restored_boundary, chat)
    local ok, classification = pcall(classify_boundary, chat, chat.header_line)
    if ok and classification ~= "valid" then
      notify_user(
        "CodeCompanion draft boundary is not the current user header; submission refused. "
          .. "Start a new message to continue this restored conversation.")
      return
    end
  end
  return state.original_submit(chat, opts)
end

---The installed replacement for `Chat:ready_for_input`. It preserves
---upstream behavior, then opens a fresh input boundary for a restored
---chat whose saved buffer ends in a user draft or in the empty user
---header `finish` opened for the next turn (see
---`open_restored_input_boundary`). Live chats and chats whose buffer
---ends in an assistant turn are unaffected.
---@param chat table
---@param opts? table
local function guarded_ready_for_input(chat, opts)
  if not opts or not opts.auto_submit then
    pcall(open_restored_input_boundary, chat)
  end
  return state.original_ready_for_input(chat, opts)
end

---Install the submission-boundary guard around `Chat:submit` and
---`Chat:ready_for_input`. Idempotent: an already-installed guard is
---never wrapped again.
---@return boolean installed, string|nil reason
local function install_submit_guard()
  local ok, chat_module = pcall(require, "codecompanion.interactions.chat")
  if not ok or not submit_api_present(chat_module) then
    state.submit_guard_active = false
    return false, "expected upstream Chat:submit API not present; leaving original submit active"
  end
  if chat_module.submit == guarded_submit and chat_module.ready_for_input == guarded_ready_for_input then
    state.submit_guard_active = true
    return true, nil
  end
  state.original_submit = chat_module.submit
  state.original_ready_for_input = chat_module.ready_for_input
  chat_module.submit = guarded_submit
  chat_module.ready_for_input = guarded_ready_for_input
  state.submit_guard_active = chat_module.submit == guarded_submit
    and chat_module.ready_for_input == guarded_ready_for_input
  return state.submit_guard_active, nil
end

---Remove the submission-boundary guard, restoring the original
---`Chat:submit` and `Chat:ready_for_input`.
function uninstall_submit_guard()
  local ok, chat_module = pcall(require, "codecompanion.interactions.chat")
  if ok and type(chat_module) == "table" then
    if state.original_submit and chat_module.submit == guarded_submit then
      chat_module.submit = state.original_submit
    end
    if state.original_ready_for_input and chat_module.ready_for_input == guarded_ready_for_input then
      chat_module.ready_for_input = state.original_ready_for_input
    end
  end
  state.original_submit = nil
  state.original_ready_for_input = nil
  state.submit_guard_active = false
end

-----------------------------------------------------------------------
-- Installation / verification
-----------------------------------------------------------------------

---Run the H1 and H2 behavioral probes against `fn` (a
---`parser.messages`-shaped function). Returns two booleans.
---@param fn fun(chat: table, start_range: number): table|nil
---@return boolean h1_pass, boolean h2_pass, string|nil err
local function probe(fn)
  local ok1, result1, err1 = probe_call(PROBE.h1, function(fake, header_line)
    return fn(fake, header_line)
  end)
  if not ok1 then
    return false, false, "H1 probe error: " .. tostring(err1)
  end
  local ok2, result2, err2 = probe_call(PROBE.h2, function(fake, header_line)
    return fn(fake, header_line)
  end)
  if not ok2 then
    return false, false, "H2 probe error: " .. tostring(err2)
  end
  return draft_survived(PROBE.h1, result1), draft_survived(PROBE.h2, result2)
end

---Install the compatibility correction when the installed parser is
---known to truncate H1/H2 drafts. Idempotent: a second call is a
---no-op, and an already-wrapped parser or submit is never wrapped
---again.
---
---The behavioral probes mutate a scratch buffer, so they cannot run
---under textlock. A lazy.nvim key handler invokes this function
---synchronously from an `expr` mapping, where textlock is active;
---calling `install()` directly there raises E565. When a textlock is
---in force, `install()` instead schedules the real installation on
---the main event loop and reports `false` with a "deferred" reason:
---the caller must not treat that as a permanent failure, and the
---installation runs before any submission can occur. Outside
---textlock (including `:Lazy load` and the regression suite) the
---installation runs synchronously as before.
---@return boolean installed, string|nil reason
function M.install()
  -- Defer the whole installation out of textlock. `vim.schedule`
  -- queues the callback on the main event loop, where buffer
  -- mutation is allowed; the caller (lazy.nvim's key handler)
  -- returns immediately and the re-fed real mapping runs before
  -- the scheduled callback, so a chat may exist before the wrapper
  -- is installed. That ordering is safe: the wrapper only needs to
  -- be live before the first submission, and a submission cannot
  -- happen before the scheduled callback runs (the user must type
  -- a draft first, which itself requires the main event loop).
  -- The guard is therefore installed before any submit can occur.
  -- `state.install_deferred` records the pending installation so
  -- `report()` can distinguish it from a permanent failure.
  --
  -- The textlock check uses a probe, not `vim.in_fast_event()`: the
  -- latter reports `false` inside lazy.nvim's `expr` key handler
  -- (verified on Neovim 0.12.6 -- the handler runs on the main
  -- event loop but under textlock), so it cannot detect this
  -- condition. Instead, attempt a harmless mutation on a fresh
  -- scratch buffer and treat E565 as the signal. The probe buffer
  -- is deleted before returning, so a successful probe leaves no
  -- side effects; under textlock the mutation is refused before
  -- any text changes, and the delete is deferred with the
  -- installation (deleting a buffer under textlock raises E565
  -- too), so the probe buffer is cleaned up by the scheduled
  -- callback rather than leaked.
  local probe_buf = vim.api.nvim_create_buf(false, true)
  local probe_ok, probe_err = pcall(vim.api.nvim_buf_set_lines, probe_buf, 0, -1, false, { "install-probe" })
  local under_textlock = (not probe_ok) and tostring(probe_err):find("E565", 1, true) ~= nil
  if under_textlock or vim.in_fast_event() then
    state.install_deferred = true
    vim.schedule(function()
      state.install_deferred = false
      if probe_buf and vim.api.nvim_buf_is_valid(probe_buf) then
        pcall(vim.api.nvim_buf_delete, probe_buf, { force = true })
      end
      M.install()
    end)
    return false, "install deferred out of textlock"
  end
  pcall(vim.api.nvim_buf_delete, probe_buf, { force = true })

  -- The global is the source of truth for the emergency switch:
  -- `disable()` also sets it, so clearing the global re-enables the
  -- correction on the next install.
  if vim.g.codecompanion_parser_compat == false then
    state.disabled = true
    state.installed = false
    state.active = false
    set_failure("disabled by vim.g.codecompanion_parser_compat = false")
    return false, state.failure
  end
  state.disabled = false

  local ok, parser = pcall(require, "codecompanion.interactions.chat.parser")
  if not ok or type(parser) ~= "table" then
    state.installed = false
    state.active = false
    set_failure("could not load codecompanion.interactions.chat.parser")
    return false, state.failure
  end

  state.api_ok = api_present(parser)
  if not state.api_ok then
    state.installed = false
    state.active = false
    set_failure("expected upstream parser API not present; leaving original parser active")
    return false, state.failure
  end

  -- Idempotency: never nest wrappers.
  if type(parser.messages) == "function" and parser.messages == installed_wrapper then
    if state.submit_guard_active then
      state.installed = true
      state.active = true
      clear_failure()
      return true, nil
    end
    -- A previous install left the guard unrestored (e.g. a failed
    -- probe rolled the parser back but not the guard); install it now.
    local guard_ok, guard_reason = install_submit_guard()
    if guard_ok then
      state.installed = true
      state.active = true
      clear_failure()
      return true, nil
    end
    set_failure("submission guard could not be installed: " .. tostring(guard_reason))
    return false, state.failure
  end

  local h1_pass, h2_pass, err = probe(parser.messages)
  state.h1_pass = h1_pass
  state.h2_pass = h2_pass
  if err then
    state.installed = false
    state.active = false
    set_failure("upstream probe could not run: " .. err)
    return false, state.failure
  end

  if h1_pass and h2_pass then
    -- Upstream already handles both cases; do not touch it.
    state.installed = false
    state.active = false
    clear_failure()
    return false, "upstream parser already handles H1 and H2 headings"
  end

  state.original = parser.messages
  parser.messages = corrected_messages
  installed_wrapper = corrected_messages
  state.installed = true

  local corrected_h1, corrected_h2, corrected_err = probe(parser.messages)
  state.corrected_h1_pass = corrected_h1
  state.corrected_h2_pass = corrected_h2
  if corrected_err or not (corrected_h1 and corrected_h2) then
    -- The wrapper did not verify: restore the original parser rather
    -- than leave an unverified replacement installed.
    parser.messages = state.original
    installed_wrapper = nil
    state.original = nil
    state.installed = false
    state.active = false
    set_failure("corrected parser failed verification"
      .. (corrected_err and (": " .. corrected_err) or ""))
    return false, state.failure
  end

  -- Install the submission-boundary guard alongside the parser
  -- wrapper. If it cannot be installed, roll the parser wrapper back
  -- too: a parser-only install would silently re-admit history-only
  -- dispatches for stale boundaries.
  local guard_ok, guard_reason = install_submit_guard()
  if not guard_ok then
    parser.messages = state.original
    installed_wrapper = nil
    state.original = nil
    state.installed = false
    state.active = false
    set_failure("submission guard could not be installed: " .. tostring(guard_reason))
    return false, state.failure
  end

  state.active = parser.messages == corrected_messages
  clear_failure()
  return true, nil
end

---Remove the wrapper, restoring the original `parser.messages` and
---`Chat:submit`. Also sets `vim.g.codecompanion_parser_compat =
---false`; clearing the global and calling `install()` re-enables the
---correction. A pending deferred installation is cancelled: the
---scheduled callback re-checks the global on entry and returns
---without installing, and `install_deferred` is cleared here so the
---pending state does not outlive the disable.
function M.disable()
  vim.g.codecompanion_parser_compat = false
  state.install_deferred = false
  state.disabled = true
  uninstall_submit_guard()
  local ok, parser = pcall(require, "codecompanion.interactions.chat.parser")
  if ok and type(parser) == "table" and state.original then
    if type(parser.messages) == "function" and parser.messages == installed_wrapper then
      parser.messages = state.original
    end
  end
  installed_wrapper = nil
  state.installed = false
  state.active = false
  state.original = nil
  set_failure("disabled by request")
end

---Whether the correction is currently active (installed and live).
---@return boolean
function M.is_active()
  return state.installed and state.active
end

---Whether the submission-boundary guard is currently installed and
---live.
---@return boolean
function M.guard_active()
  return state.submit_guard_active
end

---A status report safe to print: booleans and reasons only, never user
---prompts, credentials, history, tool output, or HTTP headers.
---@return table
function M.report()
  return {
    installed = state.installed,
    active = state.active,
    disabled = state.disabled,
    api_present = state.api_ok,
    upstream_h1_pass = state.h1_pass,
    upstream_h2_pass = state.h2_pass,
    corrected_h1_pass = state.corrected_h1_pass,
    corrected_h2_pass = state.corrected_h2_pass,
    upstream_commit = M.upstream_commit,
    failure_reason = state.failure,
    submit_guard_active = state.submit_guard_active,
    install_deferred = state.install_deferred,
    limitations = {
      "A literal '## <user-role>' or '## <llm-role>' heading inside a trusted draft is preserved verbatim; with an authoritative builder boundary the draft is read to the end of the buffer, so such headings cannot be distinguished from genuine headers -- but they are user content and are never cut. A stale header_line is rejected with nil instead of falling back to the original parser.",
      "Headings inside fenced code blocks are preserved because the draft is read verbatim from the buffer, not from Tree-sitter captures.",
      "A valid-but-empty draft (current header, no content) passes through to upstream, which intentionally appends a blank_prompt user message when the chat holds history. Only invalid boundaries are refused by the submission guard.",
      "A restored chat without builder state accepts only a uniquely establishable trailing draft: the single content-bearing user section after the last genuine unfenced '## <llm-role>' header, whose own section contains no further unfenced role-like heading. A draft containing unfenced role-like headings splits into multiple candidate sections and is ambiguous, so ordinary submissions are refused with a notice rather than silently submitting a truncated or merged draft.",
    },
  }
end

---Define the `CodeCompanionParserCheck` user command. Idempotent.
function M.define_command()
  vim.api.nvim_create_user_command("CodeCompanionParserCheck", function()
    vim.print(M.report())
  end, {
    desc = "Report CodeCompanion parser compatibility correction status",
    force = true,
  })
end

return M
