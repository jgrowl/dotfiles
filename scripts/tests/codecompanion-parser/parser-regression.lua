-- Regression suite for the CodeCompanion Markdown parser correction.
--
-- Real CodeCompanion components: Chat.new, add_buf_message, the buffer
-- prompt builder, parser.messages (upstream and wrapped), and
-- Context:remove. The only doubles are HTTP (blocked, so no model
-- contact is possible) and the simulated-upstream tests, which swap in
-- a stub parser.messages to exercise upgrade detection.
--
-- Usage: nvim --headless --clean -u NONE -l parser-regression.lua
-- Exits 0 on success, 1 on any failure, 2 on harness/setup error.
-- Run via scripts/tests/codecompanion-parser/run.sh for exit-status
-- capture and the negative control.

local CC = vim.env.CODECOMPANION_DIR
  or vim.fs.normalize(vim.fn.expand("~/.local/share/nvim/lazy/codecompanion.nvim"))
local REPO = vim.fs.normalize(vim.fn.getcwd())
local SOURCE_LUA = REPO .. "/dot_config/nvim/lua"

local failures, checks = 0, 0

local function fail(name, detail)
  failures = failures + 1
  print(("FAIL  %s%s"):format(name, detail and (" -- " .. detail) or ""))
end

local function ok(name, condition, detail)
  checks = checks + 1
  if condition then
    print(("ok    %s"):format(name))
  else
    fail(name, detail)
  end
end

local function eq(name, expected, actual)
  checks = checks + 1
  if expected == actual then
    print(("ok    %s"):format(name))
  else
    fail(name, ("expected %s, got %s"):format(vim.inspect(expected), vim.inspect(actual)))
  end
end

local function expect_content(name, expected, message)
  eq(name, expected, type(message) == "table" and message.content or nil)
end

-- ---------------------------------------------------------------------
-- Setup: real plugin, test config, blocked HTTP
-- ---------------------------------------------------------------------

vim.opt.runtimepath:prepend(CC)
vim.opt.runtimepath:prepend(vim.fn.expand("~/.local/share/nvim/lazy/plenary.nvim"))
vim.opt.runtimepath:prepend(vim.fn.expand("~/.local/share/nvim/lazy/nvim-treesitter"))
vim.opt.runtimepath:prepend(vim.fn.expand("~/.local/share/nvim/lazy/mini.nvim"))
vim.opt.runtimepath:prepend(SOURCE_LUA)
-- `tests.config` lives under the plugin root, not its `lua/` directory.
package.path = CC .. "/?.lua;" .. CC .. "/?/init.lua;" .. SOURCE_LUA .. "/?.lua;" .. package.path

vim.treesitter.language.register("markdown", "codecompanion")

local ok_ts = pcall(vim.treesitter.language.add, "markdown")
if not ok_ts then
  print("HARNESS-ERROR: markdown Tree-sitter parser unavailable")
  vim.cmd("cquit 2")
end

-- Block every HTTP entry point before anything can dispatch a request.
local curl = require("codecompanion.utils.curl")
for _, m in ipairs({ "get", "post", "request", "get_sync", "post_sync", "request_sync" }) do
  if type(curl[m]) == "function" then
    curl[m] = function()
      error("real HTTP blocked in parser regression suite", 2)
    end
  end
end

local ok_config, config = pcall(require, "codecompanion.config")
if not ok_config then
  print("HARNESS-ERROR: could not load codecompanion.config")
  vim.cmd("cquit 2")
end
local ok_test_config, test_config = pcall(require, "tests.config")
if not ok_test_config then
  print("HARNESS-ERROR: could not load tests.config")
  vim.cmd("cquit 2")
end
config.setup(vim.deepcopy(test_config))

local Chat = require("codecompanion.interactions.chat")
local parser = require("codecompanion.interactions.chat.parser")
local sessions = require("codecompanion.interactions.chat.sessions")
local session_storage = require("codecompanion.interactions.chat.sessions.storage")
-- Pristine upstream functions, captured before any install() call so
-- disable/restoration checks compare against the real originals.
local PRISTINE_MESSAGES = parser.messages
local PRISTINE_SUBMIT = Chat.submit
local compat = require("config.codecompanion_parser")

local USER_ROLE = config.interactions.chat.roles.user -- "foo" in tests.config
local LLM_ROLE = config.interactions.chat.roles.llm -- "assistant"

-- ---------------------------------------------------------------------
-- Chat fixtures
-- ---------------------------------------------------------------------

local open_chats = {}

local function fresh_chat(adapter)
  local chat = Chat.new({
    buffer_context = { bufnr = 1, filetype = "lua" },
    adapter = adapter or "test_adapter",
    hidden = true,
  })
  if not chat then
    error("Chat.new returned nil")
  end
  open_chats[#open_chats + 1] = chat
  return chat
end

local function close_all_chats()
  for _, chat in ipairs(open_chats) do
    pcall(vim.api.nvim_buf_delete, chat.bufnr, { force = true })
  end
  open_chats = {}
end

---Mirror the upstream test helper: append an LLM response, open a new
---user header, and type the draft under it.
local function add_response(chat, response, typed)
  if response ~= nil then
    chat:add_buf_message({ role = "llm", content = response })
  end
  chat:add_buf_message({ role = "user", content = "" })
  chat.header_line = (chat.builder.state.current_header_line or 0) + 1
  if typed and #typed > 0 then
    vim.api.nvim_buf_set_lines(chat.bufnr, -1, -1, false, typed)
  end
end

---A second genuine user turn after an LLM reply.
local function add_second_turn(chat, typed)
  chat:add_buf_message({ role = "llm", content = "LLM reply TOK-9" })
  chat:add_buf_message({ role = "user", content = "" })
  chat.header_line = (chat.builder.state.current_header_line or 0) + 1
  if typed and #typed > 0 then
    vim.api.nvim_buf_set_lines(chat.bufnr, -1, -1, false, typed)
  end
end

local CLOSED = "Here you go:\n\n````lua\nlocal x = 1\n````\n"
local UNOPEN = "Here you go:\n\n````lua\nlocal x = 1\n"

-- ---------------------------------------------------------------------
-- Phase 1: negative controls against the ORIGINAL parser
-- ---------------------------------------------------------------------

local function phase_original()
  print("== original parser (before install) ==")

  -- H1 defect: only the first paragraph survives.
  local chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 intro", "", "# SECTION", "", "TOK-2 body" })
  expect_content("original truncates at H1", "TOK-1 intro", parser.messages(chat, chat.header_line))

  -- H2 defect: only the first paragraph survives.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 intro", "", "## SECTION", "", "TOK-2 body" })
  expect_content("original truncates at H2", "TOK-1 intro", parser.messages(chat, chat.header_line))

  -- H3 survives (control proving the defect is heading-level specific).
  chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 intro", "", "### SECTION", "", "TOK-2 body" })
  expect_content("original keeps H3", "TOK-1 intro\n\n\n### SECTION\n\nTOK-2 body",
    parser.messages(chat, chat.header_line))

  -- Consecutive H2 headings: only the first paragraph survives.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 intro", "", "## A", "", "TOK-2 a", "", "## B", "", "TOK-3 b" })
  expect_content("original truncates at consecutive H2", "TOK-1 intro",
    parser.messages(chat, chat.header_line))
end

-- ---------------------------------------------------------------------
-- Phase 2: install (idempotent), report, command
-- ---------------------------------------------------------------------

local function phase_install()
  print("== installation ==")
  local installed, reason = compat.install()
  ok("install() returns true for defective upstream", installed, tostring(reason))
  ok("report().active", compat.report().active == true)
  ok("report().installed", compat.report().installed == true)
  eq("report().upstream_h1_pass", false, compat.report().upstream_h1_pass)
  eq("report().upstream_h2_pass", false, compat.report().upstream_h2_pass)
  eq("report().corrected_h1_pass", true, compat.report().corrected_h1_pass)
  eq("report().corrected_h2_pass", true, compat.report().corrected_h2_pass)
  eq("report().api_present", true, compat.report().api_present)
  ok("report().failure_reason is nil", compat.report().failure_reason == nil)

  local wrapped = parser.messages
  ok("parser.messages is wrapped", type(wrapped) == "function" and compat.is_active())

  local installed2, reason2 = compat.install()
  ok("second install() returns true", installed2, tostring(reason2))
  eq("second install() does not re-wrap", wrapped, parser.messages)
  ok("is_active() after double install", compat.is_active())

  compat.define_command()
  compat.define_command()
  ok("CodeCompanionParserCheck command exists", vim.fn.exists(":CodeCompanionParserCheck") == 2)

  -- Textlock deferral: `install()` called from an `expr` mapping
  -- (lazy.nvim's key handler) runs under textlock, where the
  -- buffer-mutating behavioral probes raise E565. The install must
  -- defer itself via `vim.schedule` and complete on the main event
  -- loop, without raising. The standalone reproduction in the task
  -- verification drives the real `expr` mapping through
  -- `nvim_feedkeys` under `-S` and asserts the deferred return and
  -- pending state there. Here the completion assertions hold
  -- either way: after `disable()`, a fresh `install()` must leave
  -- the wrapper installed and `install_deferred` cleared.
  compat.disable()
  vim.g.codecompanion_parser_compat = nil
  local deferred_result, deferred_reason = compat.install()
  -- Outside textlock the install runs synchronously (the deferred
  -- path is exercised by the standalone `-S` reproduction); both
  -- outcomes must end installed.
  ok("textlock: install() returns without raising", deferred_result ~= nil, tostring(deferred_reason))
  local deferred_installed = vim.wait(5000, function()
    return compat.is_active()
  end, 20)
  ok("textlock: deferred install completes on the event loop", deferred_installed)
  ok("textlock: install_deferred cleared after completion",
    compat.report().install_deferred == false)
  ok("textlock: deferred install wraps the parser", parser.messages ~= PRISTINE_MESSAGES)
  ok("textlock: deferred install activates the guard", compat.guard_active())

  -- The command must not error and must not print user content; the
  -- harness runs it with output discarded and only asserts success.
  local ok_cmd, err = pcall(vim.cmd, "CodeCompanionParserCheck")
  ok("CodeCompanionParserCheck runs", ok_cmd, tostring(err))
end

-- ---------------------------------------------------------------------
-- Phase 3: Markdown preservation through the corrected parser
-- ---------------------------------------------------------------------

local function phase_markdown()
  print("== markdown preservation (corrected parser) ==")

  local cases = {
    { name = "plain text", typed = { "TOK-1 please do TOK-2", "", "and TOK-3" },
      expected = "TOK-1 please do TOK-2\n\nand TOK-3" },
    { name = "H1", typed = { "TOK-1 intro", "", "# SECTION", "", "TOK-2 body" },
      expected = "TOK-1 intro\n\n# SECTION\n\nTOK-2 body" },
    { name = "H2", typed = { "TOK-1 intro", "", "## SECTION", "", "TOK-2 body" },
      expected = "TOK-1 intro\n\n## SECTION\n\nTOK-2 body" },
    { name = "H3", typed = { "TOK-1 intro", "", "### SECTION", "", "TOK-2 body" },
      expected = "TOK-1 intro\n\n### SECTION\n\nTOK-2 body" },
    { name = "H4", typed = { "TOK-1 intro", "", "#### SECTION", "", "TOK-2 body" },
      expected = "TOK-1 intro\n\n#### SECTION\n\nTOK-2 body" },
    { name = "H5", typed = { "TOK-1 intro", "", "##### SECTION", "", "TOK-2 body" },
      expected = "TOK-1 intro\n\n##### SECTION\n\nTOK-2 body" },
    { name = "H6", typed = { "TOK-1 intro", "", "###### SECTION", "", "TOK-2 body" },
      expected = "TOK-1 intro\n\n###### SECTION\n\nTOK-2 body" },
    { name = "consecutive H1 and H2", typed = { "TOK-1 intro", "", "# TOP", "", "## SUB", "", "TOK-2 body" },
      expected = "TOK-1 intro\n\n# TOP\n\n## SUB\n\nTOK-2 body" },
    { name = "prompt beginning with H1", typed = { "# TITLE", "", "TOK-1 body" },
      expected = "# TITLE\n\nTOK-1 body" },
    { name = "prompt beginning with H2", typed = { "## TITLE", "", "TOK-1 body" },
      expected = "## TITLE\n\nTOK-1 body" },
    { name = "empty heading", typed = { "TOK-1 intro", "", "#", "", "TOK-2 body" },
      expected = "TOK-1 intro\n\n#\n\nTOK-2 body" },
    { name = "nested lists and indentation", typed = { "TOK-1 list", "", "- one", "  - nested", "    - deep",
        "- two", "1. first", "2. second" },
      expected = "TOK-1 list\n\n- one\n  - nested\n    - deep\n- two\n1. first\n2. second" },
    { name = "table and blockquote", typed = { "TOK-1 data", "", "| a | b |", "| --- | --- |", "| 1 | 2 |",
        "", "> quoted TOK-2", "> more quote" },
      expected = "TOK-1 data\n\n| a | b |\n| --- | --- |\n| 1 | 2 |\n\n> quoted TOK-2\n> more quote" },
    { name = "bold italic inline code horizontal rule", typed = { "TOK-1 **bold** and *italic* and `code`", "", "---", "", "TOK-2 end" },
      expected = "TOK-1 **bold** and *italic* and `code`\n\n---\n\nTOK-2 end" },
    { name = "unicode content", typed = { "TOK-1 héllo wörld ✓", "", "## Café", "", "TOK-2 résumé" },
      expected = "TOK-1 héllo wörld ✓\n\n## Café\n\nTOK-2 résumé" },
    { name = "literal hashes in ordinary text", typed = { "TOK-1 hash #1 and #tag and C# code" },
      expected = "TOK-1 hash #1 and #tag and C# code" },
    { name = "rust source and attributes", typed = { "TOK-1 rust:", "", "```rust", "#[derive(Debug)]", "fn main() { let x = 1; }", "```", "", "TOK-2 done" },
      expected = "TOK-1 rust:\n\n```rust\n#[derive(Debug)]\nfn main() { let x = 1; }\n```\n\nTOK-2 done" },
    { name = "nested markdown example", typed = { "TOK-1 example:", "", "````markdown", "# Outer", "", "## Inner", "", "TOK-2 inside", "````", "", "TOK-3 after" },
      expected = "TOK-1 example:\n\n````markdown\n# Outer\n\n## Inner\n\nTOK-2 inside\n````\n\nTOK-3 after" },
    { name = "headings inside closed fence", typed = { "TOK-1 intro", "", "````markdown", "## SECTION", "", "TOK-2 inside", "````", "", "TOK-3 after" },
      expected = "TOK-1 intro\n\n````markdown\n## SECTION\n\nTOK-2 inside\n````\n\nTOK-3 after" },
    { name = "headings inside unclosed fence", typed = { "TOK-1 intro", "", "````markdown", "## SECTION", "", "TOK-2 inside" },
      expected = "TOK-1 intro\n\n````markdown\n## SECTION\n\nTOK-2 inside" },
    { name = "unclosed fence plain", typed = { "TOK-1 plain" }, expected = "TOK-1 plain", response = UNOPEN },
    { name = "fenced code block kept in recovered prompt", typed = { "fix this:", "", "````lua", "local y = 2", "````" },
      expected = "fix this:\n\n````lua\nlocal y = 2\n````", response = UNOPEN },
    { name = "empty prompt", typed = {}, expected = nil },
    { name = "empty prompt under unclosed fence", typed = {}, expected = nil, response = UNOPEN },
  }

  for _, case in ipairs(cases) do
    local chat = fresh_chat()
    add_response(chat, case.response or CLOSED, case.typed)
    local message = parser.messages(chat, chat.header_line)
    expect_content("corrected: " .. case.name, case.expected, message)
  end

  -- Empty draft following previous tool executions: simulate a tool
  -- summary rendered under the LLM header, then a new empty draft.
  local chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 first" })
  chat:add_buf_message({ role = "llm", content = "TOOL-1 tool result" }, { type = chat.MESSAGE_TYPES.TOOL_MESSAGE })
  chat:add_buf_message({ role = "user", content = "" })
  chat.header_line = (chat.builder.state.current_header_line or 0) + 1
  eq("corrected: empty draft after tool message is nil", nil,
    (function()
      local m = parser.messages(chat, chat.header_line)
      return type(m) == "table" and m.content or nil
    end)())
end

-- ---------------------------------------------------------------------
-- Phase 4: message boundaries (assistant / tool / stale / transcripts)
-- ---------------------------------------------------------------------

local function phase_boundaries()
  print("== message boundaries (corrected parser) ==")

  -- 1. Previous assistant response, then a new draft.
  local chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 first turn" })
  add_second_turn(chat, { "TOK-2 second", "", "## SECTION", "", "TOK-3 body" })
  expect_content("assistant response then new draft", "TOK-2 second\n\n## SECTION\n\nTOK-3 body",
    parser.messages(chat, chat.header_line))

  -- 2. Previous tool output, then a new draft.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 first" })
  chat:add_buf_message({ role = "llm", content = "TOOL-1 result line" }, { type = chat.MESSAGE_TYPES.TOOL_MESSAGE })
  chat:add_buf_message({ role = "user", content = "" })
  chat.header_line = (chat.builder.state.current_header_line or 0) + 1
  vim.api.nvim_buf_set_lines(chat.bufnr, -1, -1, false, { "TOK-2 after tool", "", "# SECTION", "", "TOK-3 body" })
  expect_content("tool output then new draft", "TOK-2 after tool\n\n# SECTION\n\nTOK-3 body",
    parser.messages(chat, chat.header_line))

  -- 3. Multiple previous assistant and tool messages.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 first" })
  chat:add_buf_message({ role = "llm", content = "ASSIST-1 reply" })
  chat:add_buf_message({ role = "llm", content = "TOOL-1 result" }, { type = chat.MESSAGE_TYPES.TOOL_MESSAGE })
  chat:add_buf_message({ role = "llm", content = "ASSIST-2 reply" })
  chat:add_buf_message({ role = "user", content = "" })
  chat.header_line = (chat.builder.state.current_header_line or 0) + 1
  vim.api.nvim_buf_set_lines(chat.bufnr, -1, -1, false, { "TOK-2 final draft" })
  expect_content("multiple assistant/tool messages then draft", "TOK-2 final draft",
    parser.messages(chat, chat.header_line))

  -- 4. Stale header_line pointing at an earlier user message.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 first", "", "## SECTION", "", "TOK-2 body" })
  local first_header = chat.header_line
  add_second_turn(chat, { "TOK-3 second" })
  local stale = parser.messages(chat, first_header)
  ok("stale header_line at earlier user message does not leak TOK-3",
    not (type(stale) == "table" and stale.content:find("TOK-3", 1, true)), vim.inspect(stale))
  expect_content("current header_line after stale probe", "TOK-3 second",
    parser.messages(chat, chat.header_line))

  -- 5. Stale header_line pointing into assistant output.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 first" })
  local rows = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
  local target
  for i, line in ipairs(rows) do
    if line == "Here you go:" then
      target = i
    end
  end
  ok("stale header_line into assistant output is nil", target ~= nil
    and parser.messages(chat, target) == nil)

  -- 6. Literal role-like headings inside a pasted example transcript
  -- (unfenced) under an authoritative builder boundary: the draft
  -- is the user's verbatim text, so every heading and identifier
  -- is preserved to the end of the buffer.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 transcript:", "", "## " .. USER_ROLE, "", "TOK-2 user says",
    "", "## " .. LLM_ROLE, "", "TOK-3 assistant says" })
  expect_content("transcript: role-like headings preserved verbatim",
    "TOK-1 transcript:\n\n## " .. USER_ROLE .. "\n\nTOK-2 user says\n\n## " .. LLM_ROLE
      .. "\n\nTOK-3 assistant says",
    parser.messages(chat, chat.header_line))

  -- 7. Same headings inside fenced code blocks: all preserved.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 example:", "", "````markdown", "## " .. USER_ROLE, "", "## " .. LLM_ROLE,
    "", "## tool", "", "TOK-2 inside fence", "````", "", "TOK-3 after" })
  expect_content("role headings inside fence preserved",
    "TOK-1 example:\n\n````markdown\n## " .. USER_ROLE .. "\n\n## " .. LLM_ROLE
      .. "\n\n## tool\n\nTOK-2 inside fence\n````\n\nTOK-3 after",
    parser.messages(chat, chat.header_line))

  -- 8. Dynamically generated assistant role names under an
  -- authoritative builder boundary: a literal `## <dynamic llm
  -- role>` heading inside the draft is user-authored Markdown, so
  -- it is preserved verbatim along with everything after it.
  chat = fresh_chat("test_adapter")
  local dyn = "CodeCompanion (Dynamic Adapter)"
  chat.ui.roles.llm = dyn
  add_response(chat, CLOSED, { "TOK-1 first", "", "## " .. dyn, "", "ASSIST-DYN reply" })
  expect_content("dynamic assistant role heading preserved verbatim",
    "TOK-1 first\n\n## " .. dyn .. "\n\nASSIST-DYN reply",
    parser.messages(chat, chat.header_line))

  -- 9. Restored conversation: rebuild the buffer from saved lines and
  -- locate the trailing user header after the last assistant header,
  -- as the restored-chat structural check does.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 first", "", "## SECTION", "", "TOK-2 body" })
  local saved = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
  local restored = fresh_chat()
  vim.api.nvim_buf_set_lines(restored.bufnr, 0, -1, false, saved)
  local last_llm_row, last_user_row = 0, nil
  for i, line in ipairs(saved) do
    if line == "## " .. LLM_ROLE then last_llm_row = i end
  end
  for i = last_llm_row + 1, #saved do
    if saved[i] == "## " .. USER_ROLE then last_user_row = i; break end
  end
  ok("restored: trailing user header found", last_user_row ~= nil)
  local restored_msg = last_user_row and parser.messages(restored, last_user_row)
  expect_content("restored conversation preserves headings",
    "TOK-1 first\n\n## SECTION\n\nTOK-2 body", restored_msg)

  -- 10. Genuine boundaries preserved: second turn extraction.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "TOK-1 first" })
  add_second_turn(chat, { "TOK-2 second" })
  expect_content("genuine second turn", "TOK-2 second", parser.messages(chat, chat.header_line))
end

-- ---------------------------------------------------------------------
-- Phase 5: context semantics
-- ---------------------------------------------------------------------

local function phase_context()
  print("== context semantics (corrected parser) ==")

  -- Leading context block stripped (upstream recover_messages behavior).
  local chat = fresh_chat()
  add_response(chat, UNOPEN, { "> Context:", "> - <file>foo.lua</file>", "", "please fix the bug" })
  expect_content("leading context block stripped", "please fix the bug",
    parser.messages(chat, chat.header_line))

  -- Attachment markers following headings: production registers the
  -- attachment with Context:add at attach time (slash commands, editor
  -- context, Chat:add_context), before drafting, and renders the item
  -- into the buffer. Register first, then parse, matching that order.
  -- The marker must be stripped at extraction; upstream Context:remove
  -- blanks the 0-based cc_context capture range as if it were 1-based,
  -- so a marker not at row 0 would survive that step.
  chat = fresh_chat()
  chat.context:add({
    id = "<file>attach.lua</file>",
    path = "attach.lua",
    source = "parser_regression",
    opts = { sync_all = false, sync_diff = false, visible = false },
  })
  add_response(chat, CLOSED, { "# SECTION", "", "TOK-1 body", "", "> - <file>attach.lua</file>" })
  local with_attach = parser.messages(chat, chat.header_line)
  expect_content("registered attachment marker stripped at extraction",
    "# SECTION\n\nTOK-1 body", with_attach)
  -- The surviving message passes through Context:remove unchanged.
  local removed = chat.context:remove(vim.deepcopy(with_attach))
  eq("Context:remove leaves stripped message unchanged",
    with_attach and with_attach.content, removed and removed.content)

  -- Unregistered user-authored text resembling an attachment marker is
  -- preserved verbatim: only registered ids are stripped.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "# SECTION", "", "TOK-1 body", "", "> - <file>not-registered.lua</file>" })
  expect_content("unregistered attachment-like marker preserved",
    "# SECTION\n\nTOK-1 body\n\n> - <file>not-registered.lua</file>",
    parser.messages(chat, chat.header_line))

  -- Custom configured role names. The roles a chat uses are captured
  -- at Chat construction (chat/init.lua module locals, passed through
  -- init_components), so mutating config.interactions.chat.roles
  -- after construction cannot affect it. Establish the custom roles
  -- on the chat's own ui.roles before its messages are built.
  chat = fresh_chat()
  chat.ui.roles.user = "CustomUser"
  chat.ui.roles.llm = "CustomLLM"
  -- Rebuild the draft under the custom user header.
  vim.api.nvim_buf_set_lines(chat.bufnr, 0, -1, false, {
    "## CustomUser", "", "TOK-1 intro", "", "## SECTION", "", "TOK-2 body",
  })
  chat.header_line = 1
  chat.builder.state.current_header_line = 0
  expect_content("custom user role", "TOK-1 intro\n\n## SECTION\n\nTOK-2 body",
    parser.messages(chat, chat.header_line))
end

-- ---------------------------------------------------------------------
-- Phase 6: upgrade detection (simulated upstream variants)
-- ---------------------------------------------------------------------

local function phase_upgrade()
  print("== upgrade detection ==")
  -- The pristine upstream function captured before the first install.
  local original = PRISTINE_MESSAGES

  -- Simulated fixed upstream: a stub that returns the whole draft
  -- verbatim. install() must leave it alone.
  local function fixed_stub(chat, start_range)
    local lines = vim.api.nvim_buf_get_lines(chat.bufnr, start_range, -1, false)
    local content = vim.trim(table.concat(lines, "\n"))
    if content == "" then
      return nil
    end
    return { content = content }
  end
  parser.messages = fixed_stub
  local installed_fixed, reason_fixed = compat.install()
  eq("fixed upstream: install() returns false", false, installed_fixed)
  ok("fixed upstream: parser untouched", parser.messages == fixed_stub, tostring(reason_fixed))
  ok("fixed upstream: not active", not compat.is_active())

  -- Simulated broken upstream API: messages missing.
  parser.messages = nil
  local installed_broken, reason_broken = compat.install()
  eq("broken API: install() returns false", false, installed_broken)
  ok("broken API: failure reason recorded", type(reason_broken) == "string" and reason_broken ~= "")

  -- Restore the real (defective) upstream and reinstall.
  parser.messages = original
  local installed_again = compat.install()
  ok("defective upstream reinstalled after simulation", installed_again)
  ok("wrapper restored after simulation", type(parser.messages) == "function" and compat.is_active())

  -- Emergency switch.
  compat.disable()
  ok("disable() deactivates", not compat.is_active())
  eq("disable() restores original messages", original, parser.messages)
  local installed_disabled = compat.install()
  eq("install() while disabled returns false", false, installed_disabled)
  vim.g.codecompanion_parser_compat = nil
  ok("clearing global re-enables install", compat.install())
  ok("wrapper active after re-enable", compat.is_active())
  compat.disable()
  vim.g.codecompanion_parser_compat = nil
  eq("disable() restores original after re-enable", original, parser.messages)
end

-- ---------------------------------------------------------------------
-- Phase 7: submit-level behavior with the real Chat:submit
-- ---------------------------------------------------------------------
--
-- The wrapper is installed at this point (phase 6 ends disabled, so
-- reinstall first). Transport is mocked at `adapter.opts.request` --
-- the hook `codecompanion.http.Client:request` consults before any
-- curl invocation -- so the real `Chat:submit` -> `_submit_http` ->
-- `Client:send` path runs and the recorded payload is exactly what
-- would go on the wire. The mock also models the real completion
-- lifecycle: invoking `actions.done` drives `on_done` -> `Chat:done`,
-- which clears `chat.current_request`. Each scenario uses an
-- independent fixture and waits for that idle state before the next
-- submit, so a blocked submit can never be mistaken for parser
-- rejection. No model provider is contacted.
--
-- The mock closure captures its own local `requests` table; rebinding
-- the caller's local (`requests = {}`) does not reset the installed
-- closure's table. Every submit therefore re-installs the mock via
-- `mock_transport(chat)` and asserts against the table that call
-- returns, giving each submit its own request counter.
--
-- The submission-boundary guard distinguishes an invalid boundary
-- from a legitimately empty draft: stale boundaries are refused
-- before any request or history mutation, while a valid-but-empty
-- draft passes through to upstream's intentional blank-prompt
-- behavior.

---Install a per-chat transport mock that records payloads and returns
---a handle without doing any I/O. `actions.done` is invoked through
---`vim.schedule`, mirroring `Client:send` deferring `on_done` to the
---next tick, so `Chat:done` clears `chat.current_request` and the
---chat returns to idle exactly as a real completed request does.
---@param chat table
---@return table requests  recorded payloads, in order
local function mock_transport(chat)
  local requests = {}
  chat.adapter.opts.request = function(_, payload, actions, _)
    requests[#requests + 1] = payload
    vim.schedule(function()
      if actions and type(actions.done) == "function" then
        actions.done()
      end
    end)
    return {
      id = "mock-" .. #requests,
      job = { shutdown = function() end },
      cancel = function() return true end,
      status = function() return "pending" end,
    }
  end
  return requests
end

---Install a transport mock that models a realistic completed turn:
---`actions.callback` delivers a streaming chunk carrying `content`,
---so `Chat:_submit_http`'s `process_chunk` renders the assistant
---response under a `## <llm-role>` header via `add_buf_message`
---before `actions.done` completes the turn. `test_adapter` defines
---no `parse_chat` / `chat_output` handler, so `call_handler`
---returns nil and no chunk is rendered; the mock therefore installs
---a `parse_chat` handler on the chat's adapter that reports the
---chunk as a successful assistant output, exactly as a real
---adapter's handler would. Returns the recorded requests table.
---@param chat table
---@param content string assistant response text to render
---@return table requests recorded payloads, in order
local function mock_transport_with_response(chat, content)
  -- `process_chunk` indexes `adapter.features`; `test_adapter`
  -- defines none, so provide the empty table a resolved adapter
  -- would carry.
  chat.adapter.features = chat.adapter.features or {}
  -- Flat-format adapters resolve `parse_chat` via the legacy
  -- `chat_output` handler name; install under both. The flat
  -- signature is `(adapter, data, tools)`, not an args table.
  local function chat_output(_, data)
    return { status = "success", output = { content = data } }
  end
  chat.adapter.handlers.parse_chat = chat_output
  chat.adapter.handlers.chat_output = chat_output
  local requests = {}
  chat.adapter.opts.request = function(_, payload, actions, _)
    requests[#requests + 1] = payload
    vim.schedule(function()
      if actions and type(actions.callback) == "function" then
        actions.callback(nil, content)
      end
      if actions and type(actions.done) == "function" then
        actions.done()
      end
    end)
    return {
      id = "mock-resp-" .. #requests,
      job = { shutdown = function() end },
      cancel = function() return true end,
      status = function() return "pending" end,
    }
  end
  return requests
end

---Wait until the chat is idle again (no request in flight), so the
---next submit is not blocked by the in-progress guard. Returns false
---if the chat never became idle.
---@param chat table
---@return boolean
local function wait_idle(chat)
  return vim.wait(2000, function()
    return chat.current_request == nil
  end, 10)
end

local function submit_safely(chat, opts)
  local ok_submit, err = pcall(chat.submit, chat, opts)
  if not ok_submit then
    fail("submit() did not error", tostring(err))
  end
  return ok_submit
end

local function last_message_content(payload)
  if type(payload) ~= "table" or type(payload.messages) ~= "table" then
    return nil
  end
  local last = payload.messages[#payload.messages]
  return last and last.content or nil
end

local function payload_contains(payload, needle)
  if type(payload) ~= "table" or type(payload.messages) ~= "table" then
    return false
  end
  for _, message in ipairs(payload.messages) do
    if type(message.content) == "string" and message.content:find(needle, 1, true) then
      return true
    end
  end
  return false
end

local function phase_submit()
  print("== submit-level behavior (real Chat:submit, mocked transport) ==")

  -- The upgrade phase left the wrapper disabled; reinstall for the
  -- submit-level checks.
  local reinstalled, reinstall_reason = compat.install()
  ok("submit phase: wrapper reinstalled", reinstalled, tostring(reinstall_reason))

  -- Positive control: a valid Markdown draft is submitted completely.
  local chat = fresh_chat()
  add_response(chat, CLOSED, { "SUBMIT-1 intro", "", "# SECTION", "", "## SUB", "", "SUBMIT-2 body", "", "- item one" })
  local requests = mock_transport(chat)
  submit_safely(chat, {})
  eq("valid Markdown draft: exactly one request", 1, #requests)
  eq("valid Markdown draft: full content in payload",
    "SUBMIT-1 intro\n\n# SECTION\n\n## SUB\n\nSUBMIT-2 body\n\n- item one",
    last_message_content(requests[1]))
  ok("valid Markdown draft: user message appended to chat history",
    type(chat.messages) == "table" and chat.messages[#chat.messages] ~= nil
      and chat.messages[#chat.messages].content
      and chat.messages[#chat.messages].content:find("SUBMIT-2 body", 1, true) ~= nil,
    vim.inspect(chat.messages[#chat.messages]))
  ok("valid Markdown draft: chat returns idle after completion", wait_idle(chat))

  -- Stale user header: the guard refuses the submit before any
  -- request or history mutation.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "STALE-1 first", "", "## SECTION", "", "STALE-2 body" })
  local stale_header = chat.header_line
  add_second_turn(chat, { "STALE-3 second" })
  local before = #chat.messages
  local snapshot = vim.deepcopy(chat.messages)
  eq("stale user header: parser returns nil", nil, parser.messages(chat, stale_header))
  requests = mock_transport(chat)
  chat.header_line = stale_header
  submit_safely(chat, {})
  eq("stale user header (no history): zero requests", 0, #requests)
  eq("stale user header: no new user message added", before, #chat.messages)
  eq("stale user header: history unchanged", vim.inspect(snapshot), vim.inspect(chat.messages))
  ok("stale user header: chat not busy", chat.current_request == nil and not chat._turn_in_progress)

  -- Positive control for the stale user header case: the equivalent
  -- chat with a valid current header submits its draft exactly once.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "STALE-1 first", "", "## SECTION", "", "STALE-2 body" })
  add_second_turn(chat, { "STALE-3 second", "", "## SUB", "", "STALE-4 body" })
  requests = mock_transport(chat)
  submit_safely(chat, {})
  eq("stale user header positive control: exactly one request", 1, #requests)
  eq("stale user header positive control: full draft in payload",
    "STALE-3 second\n\n## SUB\n\nSTALE-4 body", last_message_content(requests[1]))
  ok("stale user header positive control: chat idle after completion", wait_idle(chat))

  -- Stale user header with existing user history: the guard refuses
  -- the submit strictly -- zero requests, no blank_prompt insertion,
  -- history unchanged, no busy state -- and the chat still accepts
  -- the valid current draft afterwards.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "STALEH-1 first" })
  requests = mock_transport(chat)
  submit_safely(chat, {})
  eq("stale user header (history) setup: first turn dispatched once", 1, #requests)
  ok("stale user header (history) setup: chat idle", wait_idle(chat))
  local stale_history_header = chat.header_line
  add_second_turn(chat, { "STALEH-3 second draft" })
  eq("stale user header (history): parser returns nil", nil, parser.messages(chat, stale_history_header))
  local before_history = #chat.messages
  local history_snapshot = vim.deepcopy(chat.messages)
  requests = mock_transport(chat)
  chat.header_line = stale_history_header
  submit_safely(chat, {})
  eq("stale user header (history): zero requests", 0, #requests)
  eq("stale user header (history): no blank_prompt appended", before_history, #chat.messages)
  eq("stale user header (history): history unchanged", vim.inspect(history_snapshot), vim.inspect(chat.messages))
  ok("stale user header (history): chat not busy", chat.current_request == nil and not chat._turn_in_progress)
  -- The valid current draft still submits after the refusal.
  requests = mock_transport(chat)
  chat.header_line = (chat.builder.state.current_header_line or 0) + 1
  submit_safely(chat, {})
  eq("stale user header (history): subsequent valid submit dispatches once", 1, #requests)
  eq("stale user header (history): subsequent valid submit sends current draft",
    "STALEH-3 second draft", last_message_content(requests[1]))
  ok("stale user header (history): chat idle after valid submit", wait_idle(chat))

  -- Stale assistant header: pointing at a row inside assistant output
  -- must not submit anything new.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "ASTALE-1 first" })
  local rows = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
  local assistant_row
  for i, line in ipairs(rows) do
    if line == "Here you go:" then assistant_row = i end
  end
  ok("stale assistant header: row found", assistant_row ~= nil)
  eq("stale assistant header: parser returns nil", nil, parser.messages(chat, assistant_row))
  before = #chat.messages
  local assistant_snapshot = vim.deepcopy(chat.messages)
  requests = mock_transport(chat)
  chat.header_line = assistant_row
  submit_safely(chat, {})
  eq("stale assistant header: zero requests", 0, #requests)
  eq("stale assistant header: no new user message added", before, #chat.messages)
  eq("stale assistant header: history unchanged", vim.inspect(assistant_snapshot), vim.inspect(chat.messages))
  ok("stale assistant header: chat not busy", chat.current_request == nil and not chat._turn_in_progress)

  -- Positive control for the stale assistant header case: the
  -- equivalent chat with a valid current header submits its draft.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "ASTALE-1 first", "", "# SECTION", "", "ASTALE-2 body" })
  requests = mock_transport(chat)
  submit_safely(chat, {})
  eq("stale assistant header positive control: exactly one request", 1, #requests)
  eq("stale assistant header positive control: full draft in payload",
    "ASTALE-1 first\n\n# SECTION\n\nASTALE-2 body", last_message_content(requests[1]))
  ok("stale assistant header positive control: chat idle after completion", wait_idle(chat))

  -- Invalid draft with existing history: an empty current draft stays
  -- nil. With no prior user history the submit is a clean no-op; the
  -- equivalent valid draft is the positive control above.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "HIST-1 first" })
  requests = mock_transport(chat)
  submit_safely(chat, {})
  eq("invalid draft (history) setup: first turn dispatched once", 1, #requests)
  ok("invalid draft (history) setup: chat idle", wait_idle(chat))
  -- A valid-but-empty draft is intentional, not an invalid boundary:
  -- the guard passes it through and upstream appends its blank_prompt
  -- message exactly once. This documents the deliberate behavior.
  add_second_turn(chat, {})
  local before_empty = #chat.messages
  requests = mock_transport(chat)
  eq("empty draft with history: parser returns nil", nil, parser.messages(chat, chat.header_line))
  submit_safely(chat, {})
  eq("empty draft with history: exactly one request", 1, #requests)
  eq("empty draft with history: one blank_prompt message appended", before_empty + 1, #chat.messages)
  eq("empty draft with history: appended message is the blank placeholder",
    "", last_message_content(requests[1]))
  ok("empty draft with history: chat idle after completion", wait_idle(chat))

  -- Regeneration still works: a real LLM message in history, then
  -- Chat:regenerate submits with the regenerate marker and the prior
  -- user content intact. The first turn is completed (idle) before
  -- regenerating, as a real request completion would leave it.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "REGEN-1 question" })
  requests = mock_transport(chat)
  submit_safely(chat, {})
  eq("regeneration setup: first turn dispatched once", 1, #requests)
  ok("regeneration setup: chat idle after first turn", wait_idle(chat))
  chat:add_message({ role = config.constants.LLM_ROLE, content = "REGEN-2 answer" })
  requests = mock_transport(chat)
  local ok_regen, err_regen = pcall(chat.regenerate, chat)
  if not ok_regen then
    fail("regenerate() did not error", tostring(err_regen))
  end
  eq("regeneration: exactly one request", 1, #requests)
  ok("regeneration: request carries prior user content",
    payload_contains(requests[1], "REGEN-1 question"),
    vim.inspect(requests[1] and last_message_content(requests[1])))

  -- Automatic tool continuation still works: an auto_submit with no
  -- new draft dispatches the existing history exactly once, after the
  -- previous request has completed.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "TOOLSUB-1 question" })
  requests = mock_transport(chat)
  submit_safely(chat, {})
  eq("auto_submit setup: first turn dispatched once", 1, #requests)
  ok("auto_submit setup: chat idle after first turn", wait_idle(chat))
  requests = mock_transport(chat)
  submit_safely(chat, { auto_submit = true })
  eq("auto_submit tool continuation: exactly one request", 1, #requests)
  ok("auto_submit tool continuation: request carries prior user content",
    payload_contains(requests[1], "TOOLSUB-1 question"),
    vim.inspect(requests[1] and last_message_content(requests[1])))

  -- Multiple independent chats remain isolated: a stale submission
  -- refused on one chat does not affect another chat's valid draft.
  local chat_a = fresh_chat()
  add_response(chat_a, CLOSED, { "ISO-A-1 first" })
  add_second_turn(chat_a, { "ISO-A-2 second" })
  local chat_b = fresh_chat()
  add_response(chat_b, CLOSED, { "ISO-B-1 valid" })
  local iso_requests_a = mock_transport(chat_a)
  local iso_requests_b = mock_transport(chat_b)
  chat_a.header_line = chat_a.header_line - 10 -- stale: inside previous content
  submit_safely(chat_a, {})
  eq("isolation: stale chat dispatches zero requests", 0, #iso_requests_a)
  submit_safely(chat_b, {})
  eq("isolation: valid chat dispatches exactly one request", 1, #iso_requests_b)
  eq("isolation: valid chat sends its own draft", "ISO-B-1 valid", last_message_content(iso_requests_b[1]))
  ok("isolation: valid chat idle after completion", wait_idle(chat_b))

  -- Disablement restores original behavior: the guard and parser
  -- wrapper are both removed.
  compat.disable()
  vim.g.codecompanion_parser_compat = nil
  eq("submit phase: disable restores original messages", PRISTINE_MESSAGES, parser.messages)
  eq("submit phase: disable restores original submit", PRISTINE_SUBMIT, Chat.submit)
  ok("submit phase: guard inactive after disable", not compat.guard_active())
end

-- ---------------------------------------------------------------------
-- Phase 8: restored chats (real restoration path)
-- ---------------------------------------------------------------------
--
-- Restore mirrors `sessions.load` exactly: `Chat.new({ messages = ... })`
-- runs `BufferPrompt:set_header_line` against the initial render,
-- then `sessions.load` re-plants the saved lines with
-- `restore_lines` and never re-runs `set_header_line`. The builder
-- never writes a header during restore, so `current_header_line`
-- stays nil and `header_line` commonly points at row 1, not at the
-- last header in the saved buffer. The guard must therefore recover
-- the last genuine header structurally, or refuse the submission.

---Restore `saved_lines` into a fresh chat through the real upstream
---restore path, seeding history with the same messages a session
---would carry. No header correction is applied: `header_line` is
---left exactly as `Chat.new` / `restore_lines` left it.
---@param saved_lines string[]
---@return table restored
local function restore_chat(saved_lines, history)
  local chat = fresh_chat()
  chat.messages = vim.deepcopy(history)
  chat.prompt:restore_lines({ lines = saved_lines })
  return chat
end

---The history a restored session would carry for `saved_lines`.
---@param draft string
---@return table
local function restored_history(draft)
  return {
    { role = "system", content = "default system prompt" },
    { role = "user", content = draft },
  }
end

local function phase_restored()
  print("== restored chats (real restoration path) ==")

  -- Phase 7 ends disabled; reinstall for the restored-chat checks.
  local reinstalled, reinstall_reason = compat.install()
  ok("restored phase: wrapper reinstalled", reinstalled, tostring(reinstall_reason))
  ok("restored phase: guard active", compat.guard_active())

  -- 1. Restore and immediately submit without additional lifecycle
  -- operations: the real restore leaves header_line at row 1 while
  -- the draft sits under the trailing user header. The guard
  -- recovers the trailing header from structural metadata and the
  -- draft submits exactly once, with no duplication of history.
  local chat = fresh_chat()
  add_response(chat, CLOSED, { "REST-1 intro", "", "# SECTION", "", "REST-2 body" })
  local saved = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
  local restored = restore_chat(saved, restored_history("REST-1 intro\n\n# SECTION\n\nREST-2 body"))
  eq("restore immediate submit: no builder record", nil, restored.builder.state.current_header_line)
  eq("restore immediate submit: header_line left at row 1", 1, restored.header_line)
  local requests = mock_transport(restored)
  submit_safely(restored, {})
  eq("restore immediate submit: exactly one request", 1, #requests)
  eq("restore immediate submit: full draft in payload",
    "REST-1 intro\n\n# SECTION\n\nREST-2 body", last_message_content(requests[1]))
  ok("restore immediate submit: chat idle after completion", wait_idle(restored))

  -- 2. Restore of a saved chat whose lines end in a user draft:
  -- `ready_for_input` opens a fresh input boundary through the
  -- prompt's `start_next_message` path (production state: `sessions.load`
  -- calls `Chat.new` with `args.last_role` unset, so `_last_role`
  -- defaults to the user role and upstream never starts a header),
  -- and the new draft submits without absorbing the historical one.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "PREP-1 first", "", "# SECTION", "", "PREP-2 body" })
  saved = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
  restored = restore_chat(saved, restored_history("PREP-1 first\n\n# SECTION\n\nPREP-2 body"))
  restored:ready_for_input()
  ok("restore preparation: ready_for_input opened a new header",
    restored.builder.state.current_header_line ~= nil)
  vim.api.nvim_buf_set_lines(restored.bufnr, -1, -1, false, { "PREP-3 new draft" })
  requests = mock_transport(restored)
  submit_safely(restored, {})
  eq("restore preparation: exactly one request", 1, #requests)
  eq("restore preparation: only the new draft is submitted",
    "PREP-3 new draft", last_message_content(requests[1]))
  ok("restore preparation: chat idle after completion", wait_idle(restored))

  -- 3. Restored conversation with multiple historical turns: the
  -- immediate submit is refused, and preparation then submits only
  -- the new draft -- earlier turns are never absorbed.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "MULTI-1 first" })
  add_second_turn(chat, { "MULTI-2 second" })
  chat:add_buf_message({ role = "llm", content = "MULTI-3 reply" })
  saved = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
  restored = restore_chat(saved, restored_history("MULTI-2 second"))
  requests = mock_transport(restored)
  submit_safely(restored, {})
  eq("restored multiple turns: immediate submit zero requests", 0, #requests)
  eq("restored multiple turns: no history mutation", 2, #restored.messages)
  -- The buffer ends in an assistant turn, so there is no current
  -- draft; even pointing header_line at the last genuine user
  -- header must be refused.
  last_header_row = nil
  for i, line in ipairs(saved) do
    if line == "## " .. USER_ROLE then last_header_row = i end
  end
  requests = mock_transport(restored)
  restored.header_line = last_header_row
  submit_safely(restored, {})
  eq("restored multiple turns: last user header refused when buffer ends in assistant turn", 0, #requests)
  eq("restored multiple turns: no history mutation after refusal", 2, #restored.messages)
  ok("restored multiple turns: chat not busy after refusal", restored.current_request == nil and not restored._turn_in_progress)
  ok("restored multiple turns: no historical content absorbed",
    not (type(requests[1]) == "table"
      and (payload_contains(requests[1], "MULTI-1 first") or payload_contains(requests[1], "MULTI-2 second"))),
    vim.inspect(requests[1] and last_message_content(requests[1])))

  -- 4. Restored draft containing legitimate unfenced headings
  -- identical to conversation-role headings. Without builder
  -- metadata, the embedded user heading is indistinguishable from a
  -- stale earlier header (the embedded assistant-role heading looks
  -- like a genuine LLM turn), so the boundary cannot be established
  -- safely: the submission is refused and extraction returns nil.
  -- The complete draft is only recoverable with authoritative
  -- builder state, as covered by the live-chat boundary tests.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "ROLEHD-1 intro", "", "## " .. USER_ROLE, "", "ROLEHD-2 body",
    "", "## " .. LLM_ROLE, "", "ROLEHD-3 end" })
  saved = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
  restored = restore_chat(saved, restored_history("ROLEHD-1 intro"))
  last_header_row = nil
  for i, line in ipairs(saved) do
    if line == "## " .. USER_ROLE then last_header_row = i end
  end
  eq("restored role-like headings: trailing user header is the embedded role heading", true, last_header_row ~= nil)
  requests = mock_transport(restored)
  restored.header_line = last_header_row
  submit_safely(restored, {})
  eq("restored role-like headings: zero requests", 0, #requests)
  eq("restored role-like headings: no history mutation", 2, #restored.messages)
  ok("restored role-like headings: chat not busy", restored.current_request == nil and not restored._turn_in_progress)
  eq("restored role-like headings: extraction rejected for ambiguous boundary", nil,
    parser.messages(restored, last_header_row))

  -- 5. Restored chat whose saved lines end in a user draft but whose
  -- header_line points at an assistant header: extraction from the
  -- assistant header is nil, but the guard recovers the trailing
  -- user header and the draft submits exactly once.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "RESTA-1 first" })
  saved = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
  restored = restore_chat(saved, restored_history("RESTA-1 first"))
  local assistant_row
  for i, line in ipairs(saved) do
    if line == "## " .. LLM_ROLE then assistant_row = i; break end
  end
  ok("restored assistant header: row found", assistant_row ~= nil)
  eq("restored assistant header: parser returns nil", nil, parser.messages(restored, assistant_row))
  requests = mock_transport(restored)
  restored.header_line = assistant_row
  submit_safely(restored, {})
  eq("restored assistant header: recovery dispatches exactly one request", 1, #requests)
  eq("restored assistant header: recovery submits the trailing draft",
    "RESTA-1 first", last_message_content(requests[1]))
  ok("restored assistant header: chat idle after recovery submit", wait_idle(restored))

  -- 6. Ordinary drafts with authoritative builder state are
  -- unaffected: a live chat's current draft still submits completely.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "LIVE-1 intro", "", "# SECTION", "", "LIVE-2 body" })
  requests = mock_transport(chat)
  submit_safely(chat, {})
  eq("live chat after restored checks: exactly one request", 1, #requests)
  eq("live chat after restored checks: full content in payload",
    "LIVE-1 intro\n\n# SECTION\n\nLIVE-2 body", last_message_content(requests[1]))

  -- 7. Restored chat whose saved buffer ends in a user draft: the
  -- guarded `ready_for_input` opens a fresh input boundary through
  -- the prompt's `start_next_message`, so a new draft typed at the
  -- end of the buffer is not concatenated with the historical draft.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "BOUND-1 first", "", "BOUND-2 body" })
  saved = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
  restored = restore_chat(saved, restored_history("BOUND-1 first\n\nBOUND-2 body"))
  restored:ready_for_input()
  ok("restored draft pending: ready_for_input opened a new header",
    restored.builder.state.current_header_line ~= nil)
  vim.api.nvim_buf_set_lines(restored.bufnr, -1, -1, false, { "BOUND-3 new draft" })
  requests = mock_transport(restored)
  submit_safely(restored, {})
  eq("restored draft pending: exactly one request", 1, #requests)
  eq("restored draft pending: only the new draft is submitted",
    "BOUND-3 new draft", last_message_content(requests[1]))
  ok("restored draft pending: chat idle after completion", wait_idle(restored))

  -- 8. A restored chat whose saved buffer ends in an assistant turn
  -- is not given a spurious boundary: the guard leaves the builder
  -- record unset, and `ready_for_input` does not invent a header.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "ENDS-1 first" })
  chat:add_buf_message({ role = "llm", content = "ENDS-2 reply" })
  saved = vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false)
  restored = restore_chat(saved, restored_history("ENDS-1 first"))
  restored:ready_for_input()
  eq("restored assistant-ended buffer: no builder record invented",
    nil, restored.builder.state.current_header_line)
end

-- ---------------------------------------------------------------------
-- Phase 9: restored-conversation usability, end to end
-- ---------------------------------------------------------------------
--
-- Real installed session mechanisms throughout: `sessions.save` writes
-- the three-file session, `sessions.load` restores it into a new
-- chat. The user continues through normal prompt interaction: a new
-- draft is typed under a new header opened by the builder (the path
-- `ready_for_input` / `start_next_message` take after a completed
-- turn), submitted through the real `Chat:submit`, completed through
-- the mocked transport lifecycle, and submitted again. No internal
-- header state is set by the test.

---Count occurrences of `needle` in `text` (plain substring search).
local function count_occurrences(text, needle)
  if type(text) ~= "string" or needle == "" then
    return 0
  end
  local count, start = 0, 1
  while true do
    local found = text:find(needle, start, true)
    if not found then
      return count
    end
    count = count + 1
    start = found + #needle
  end
end

local function phase_restored_usability()
  print("== restored-conversation usability (end to end) ==")

  -- Phase 8 ends with the wrapper installed; keep it for this phase.
  ok("usability phase: wrapper installed", compat.is_active())
  ok("usability phase: guard active", compat.guard_active())

  -- Isolate session storage under a per-run temporary directory so
  -- no real session files are created or read.
  local save_dir = vim.fn.tempname()
  config.interactions.chat.sessions.save_dir = save_dir
  session_storage.ensure_dir()
  session_storage.invalidate()

  -- 1. Create a conversation with multiple completed turns, each
  -- submitted through the real Chat:submit with a mocked response
  -- completing the turn.
  local chat = fresh_chat()
  add_response(chat, CLOSED, { "USE-1 intro", "", "# SECTION", "", "USE-2 body" })
  local requests = mock_transport_with_response(chat, "USE-A1 reply")
  submit_safely(chat, {})
  eq("usability setup: first turn dispatched once", 1, #requests)
  ok("usability setup: first turn idle", wait_idle(chat))
  add_response(chat, CLOSED, { "USE-3 follow-up" })
  requests = mock_transport_with_response(chat, "USE-A2 reply")
  submit_safely(chat, {})
  eq("usability setup: second turn dispatched once", 1, #requests)
  ok("usability setup: second turn idle", wait_idle(chat))

  local history_snapshot = vim.deepcopy(chat.messages)
  -- Realistic completion records both assistant replies, so the
  -- history is the full five-message sequence: system prompt, first
  -- user turn, first assistant response, second user turn, second
  -- assistant response -- verified by role and content, not count.
  eq("usability setup: history holds both turns",
    vim.inspect({
      { role = "system", content = "default system prompt" },
      { role = "user", content = "USE-1 intro\n\n# SECTION\n\nUSE-2 body" },
      { role = "llm", content = "USE-A1 reply" },
      { role = "user", content = "USE-3 follow-up" },
      { role = "llm", content = "USE-A2 reply" },
    }),
    vim.inspect(vim.tbl_map(function(m)
      return { role = m.role, content = m.content }
    end, history_snapshot)))

  -- 2. Save and restore through the real installed session mechanisms.
  sessions.save(chat, { title = "usability" })
  local listed = sessions.list()
  ok("usability: session listed after save", type(listed) == "table" and #listed >= 1)
  local stem = listed[1].stem
  local restored = sessions.load(stem, { buffer_context = { bufnr = 1, filetype = "lua" } })
  ok("usability: session restored", restored ~= nil)
  if not restored then
    fail("usability: aborted without restored chat", "")
    return
  end
  open_chats[#open_chats + 1] = restored
  eq("usability: restored history intact",
    vim.inspect(vim.tbl_map(function(m)
      return { role = m.role, content = m.content }
    end, history_snapshot)),
    vim.inspect(vim.tbl_map(function(m)
      return { role = m.role, content = m.content }
    end, restored.messages)))
  eq("usability: no builder record after restore", nil, restored.builder.state.current_header_line)

  -- 3. Enter a new legitimate user draft through the normal prompt
  -- interface: complete the restored turn's lifecycle, then type
  -- under the new header the guarded `ready_for_input` opened.
  restored:ready_for_input()
  ok("usability: preparation opened a new header", restored.builder.state.current_header_line ~= nil)
  vim.api.nvim_buf_set_lines(restored.bufnr, -1, -1, false,
    { "USE-4 new draft", "", "# NEW SECTION", "", "USE-5 body" })

  -- 4. Submit through the real Chat:submit implementation.
  requests = mock_transport_with_response(restored, "USE-A3 reply")
  submit_safely(restored, {})
  eq("usability: exactly one mocked HTTP request", 1, #requests)
  eq("usability: complete new draft in payload",
    "USE-4 new draft\n\n# NEW SECTION\n\nUSE-5 body", last_message_content(requests[1]))

  -- 5. Prior conversation history remains intact; no historical
  -- content is duplicated into the new user message.
  local payload_text = vim.inspect(requests[1].messages)
  eq("usability: new draft present exactly once", 1,
    count_occurrences(last_message_content(requests[1]), "USE-4 new draft"))
  ok("usability: first turn present in payload history",
    payload_text:find("USE-1 intro", 1, true) ~= nil)
  ok("usability: second turn present in payload history",
    payload_text:find("USE-3 follow-up", 1, true) ~= nil)
  eq("usability: history grew by exactly one message", #history_snapshot + 1, #restored.messages)
  eq("usability: new message is the new draft", "USE-4 new draft\n\n# NEW SECTION\n\nUSE-5 body",
    restored.messages[#restored.messages].content)

  -- 6. Complete the mocked response, then submit another legitimate
  -- user draft successfully.
  ok("usability: chat idle after completion", wait_idle(restored))
  ok("usability: second turn opened a new header", restored.builder.state.current_header_line ~= nil)
  vim.api.nvim_buf_set_lines(restored.bufnr, -1, -1, false, { "USE-6 second draft" })
  requests = mock_transport_with_response(restored, "USE-A4 reply")
  submit_safely(restored, {})
  eq("usability: second submission dispatches exactly once", 1, #requests)
  eq("usability: second submission payload is the second draft",
    "USE-6 second draft", last_message_content(requests[1]))
  ok("usability: second submission idle", wait_idle(restored))

  -- Clean up the isolated session files.
  for _, entry in ipairs(sessions.list()) do
    pcall(session_storage.delete, entry.stem)
  end
  session_storage.invalidate()
  pcall(vim.fn.delete, save_dir, "rf")
end

-- ---------------------------------------------------------------------
-- Phase 10: restored unsent draft (regression)
-- ---------------------------------------------------------------------
--
-- Reuses the Phase 9 session restoration infrastructure: real
-- `sessions.save` / `sessions.load`, the mocked transport, and the
-- real `Chat:submit`. A multiline Markdown draft typed but never
-- submitted must survive save/restore, accept appended text, and be
-- submitted exactly once -- the outgoing user message contains the
-- complete original draft and the appended text, each exactly once.

local function phase_unsent_draft()
  print("== restored unsent draft (regression) ==")

  ok("unsent draft: wrapper installed", compat.is_active())
  ok("unsent draft: guard active", compat.guard_active())

  -- Isolate session storage under a per-run temporary directory so
  -- no real session files are created or read.
  local save_dir = vim.fn.tempname()
  config.interactions.chat.sessions.save_dir = save_dir
  session_storage.ensure_dir()
  session_storage.invalidate()

  local function cleanup()
    for _, entry in ipairs(sessions.list()) do
      pcall(session_storage.delete, entry.stem)
    end
    session_storage.invalidate()
    pcall(vim.fn.delete, save_dir, "rf")
  end

  -- 1. Complete two conversation turns.
  local chat = fresh_chat()
  add_response(chat, CLOSED, { "UNSENT-1 intro", "", "# SECTION", "", "UNSENT-2 body" })
  local requests = mock_transport_with_response(chat, "UNSENT-A1 reply")
  submit_safely(chat, {})
  eq("unsent draft setup: first turn dispatched once", 1, #requests)
  ok("unsent draft setup: first turn idle", wait_idle(chat))
  add_response(chat, CLOSED, { "UNSENT-3 follow-up" })
  requests = mock_transport_with_response(chat, "UNSENT-A2 reply")
  submit_safely(chat, {})
  eq("unsent draft setup: second turn dispatched once", 1, #requests)
  ok("unsent draft setup: second turn idle", wait_idle(chat))

  -- 2. Type a multiline Markdown draft without submitting.
  vim.api.nvim_buf_set_lines(chat.bufnr, -1, -1, false,
    { "UNSENT-4 draft intro", "", "# DRAFT SECTION", "", "UNSENT-5 draft body", "", "- draft item one" })

  -- 3. Save and restore through the real installed session mechanisms.
  sessions.save(chat, { title = "unsent-draft" })
  local listed = sessions.list()
  ok("unsent draft: session listed after save", type(listed) == "table" and #listed >= 1)
  local stem = type(listed) == "table" and listed[1] and listed[1].stem or nil
  local restored = stem and sessions.load(stem, { buffer_context = { bufnr = 1, filetype = "lua" } })
  ok("unsent draft: session restored", restored ~= nil)
  if not restored then
    fail("unsent draft: aborted without restored chat", "")
    cleanup()
    return
  end
  open_chats[#open_chats + 1] = restored
  local restored_text = table.concat(vim.api.nvim_buf_get_lines(restored.bufnr, 0, -1, false), "\n")
  eq("unsent draft: draft present exactly once after restore", 1,
    count_occurrences(restored_text, "UNSENT-4 draft intro"))

  -- 4. Append additional text to the restored draft. Appending at
  -- the buffer end extends the trailing user draft; no
  -- `ready_for_input` call, which would open a separate header.
  vim.api.nvim_buf_set_lines(restored.bufnr, -1, -1, false, { "", "UNSENT-6 appended line" })

  -- 5. Submit through the mocked transport.
  requests = mock_transport(restored)
  submit_safely(restored, {})
  eq("unsent draft: exactly one request", 1, #requests)
  eq("unsent draft: outgoing message is complete draft plus appended text",
    "UNSENT-4 draft intro\n\n# DRAFT SECTION\n\nUNSENT-5 draft body\n\n- draft item one\n\nUNSENT-6 appended line",
    last_message_content(requests[1]))
  eq("unsent draft: original draft present exactly once", 1,
    count_occurrences(last_message_content(requests[1]), "UNSENT-4 draft intro"))
  eq("unsent draft: draft body present exactly once", 1,
    count_occurrences(last_message_content(requests[1]), "UNSENT-5 draft body"))
  eq("unsent draft: appended text present exactly once", 1,
    count_occurrences(last_message_content(requests[1]), "UNSENT-6 appended line"))
  ok("unsent draft: chat idle after completion", wait_idle(restored))

  cleanup()
end

-- ---------------------------------------------------------------------
-- Phase 11: restored unsent draft with rendered assistant responses
-- ---------------------------------------------------------------------
--
-- Phase 10's mock only invokes `actions.done`, so no assistant
-- response is ever rendered and the saved buffer has no
-- `## <llm-role>` header. This phase completes both turns through
-- `mock_transport_with_response`, which renders real assistant
-- content into the buffer, then types an unsent draft and restores
-- it. It determines whether the historical-prefix defect is
-- specific to the no-assistant-output fixture or also occurs
-- during realistic conversation restoration.

local function phase_unsent_draft_realistic()
  print("== restored unsent draft (realistic assistant responses) ==")

  ok("realistic unsent draft: wrapper installed", compat.is_active())
  ok("realistic unsent draft: guard active", compat.guard_active())

  local save_dir = vim.fn.tempname()
  config.interactions.chat.sessions.save_dir = save_dir
  session_storage.ensure_dir()
  session_storage.invalidate()

  local function cleanup()
    for _, entry in ipairs(sessions.list()) do
      pcall(session_storage.delete, entry.stem)
    end
    session_storage.invalidate()
    pcall(vim.fn.delete, save_dir, "rf")
  end

  local chat = fresh_chat()
  add_response(chat, CLOSED, { "REAL-1 intro", "", "# SECTION", "", "REAL-2 body" })
  local requests = mock_transport_with_response(chat, "REAL-A1 reply")
  submit_safely(chat, {})
  eq("realistic unsent draft setup: first turn dispatched once", 1, #requests)
  ok("realistic unsent draft setup: first turn idle", wait_idle(chat))
  ok("realistic unsent draft setup: assistant reply rendered in buffer",
    table.concat(vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false), "\n"):find("REAL-A1 reply", 1, true) ~= nil)
  chat:finish()
  add_response(chat, CLOSED, { "REAL-3 follow-up" })
  requests = mock_transport_with_response(chat, "REAL-A2 reply")
  submit_safely(chat, {})
  eq("realistic unsent draft setup: second turn dispatched once", 1, #requests)
  ok("realistic unsent draft setup: second turn idle", wait_idle(chat))
  ok("realistic unsent draft setup: second assistant reply rendered in buffer",
    table.concat(vim.api.nvim_buf_get_lines(chat.bufnr, 0, -1, false), "\n"):find("REAL-A2 reply", 1, true) ~= nil)
  chat:finish()

  vim.api.nvim_buf_set_lines(chat.bufnr, -1, -1, false,
    { "REAL-4 draft intro", "", "# DRAFT SECTION", "", "REAL-5 draft body", "", "- draft item one" })

  sessions.save(chat, { title = "unsent-draft-realistic" })
  local listed = sessions.list()
  ok("realistic unsent draft: session listed after save", type(listed) == "table" and #listed >= 1)
  local stem = type(listed) == "table" and listed[1] and listed[1].stem or nil
  local restored = stem and sessions.load(stem, { buffer_context = { bufnr = 1, filetype = "lua" } })
  ok("realistic unsent draft: session restored", restored ~= nil)
  if not restored then
    fail("realistic unsent draft: aborted without restored chat", "")
    cleanup()
    return
  end
  open_chats[#open_chats + 1] = restored
  local restored_text = table.concat(vim.api.nvim_buf_get_lines(restored.bufnr, 0, -1, false), "\n")
  eq("realistic unsent draft: draft present exactly once after restore", 1,
    count_occurrences(restored_text, "REAL-4 draft intro"))
  ok("realistic unsent draft: assistant headers present after restore",
    restored_text:find("## " .. LLM_ROLE, 1, true) ~= nil)

  vim.api.nvim_buf_set_lines(restored.bufnr, -1, -1, false, { "", "REAL-6 appended line" })

  requests = mock_transport(restored)
  submit_safely(restored, {})
  eq("realistic unsent draft: exactly one request", 1, #requests)
  eq("realistic unsent draft: outgoing message is complete draft plus appended text",
    "REAL-4 draft intro\n\n# DRAFT SECTION\n\nREAL-5 draft body\n\n- draft item one\n\nREAL-6 appended line",
    last_message_content(requests[1]))
  eq("realistic unsent draft: original draft present exactly once", 1,
    count_occurrences(last_message_content(requests[1]), "REAL-4 draft intro"))
  eq("realistic unsent draft: appended text present exactly once", 1,
    count_occurrences(last_message_content(requests[1]), "REAL-6 appended line"))
  ok("realistic unsent draft: chat idle after completion", wait_idle(restored))

  cleanup()
end

-- ---------------------------------------------------------------------
-- Phase 12: restored unsent draft identical to a submitted message
-- ---------------------------------------------------------------------
--
-- The unsent draft's text is identical to the first submitted user
-- message. Identity must not be decided by content equality alone:
-- the draft is a new, unsent turn, and the outgoing user message
-- must contain it exactly once while the submitted history stays
-- intact and in its original positions.

local function phase_unsent_draft_identical()
  print("== restored unsent draft identical to a submitted message ==")

  ok("identical unsent draft: wrapper installed", compat.is_active())
  ok("identical unsent draft: guard active", compat.guard_active())

  local save_dir = vim.fn.tempname()
  config.interactions.chat.sessions.save_dir = save_dir
  session_storage.ensure_dir()
  session_storage.invalidate()

  local function cleanup()
    for _, entry in ipairs(sessions.list()) do
      pcall(session_storage.delete, entry.stem)
    end
    session_storage.invalidate()
    pcall(vim.fn.delete, save_dir, "rf")
  end

  local chat = fresh_chat()
  add_response(chat, CLOSED, { "IDENT-1 shared text", "", "# SHARED SECTION", "", "IDENT-2 shared body" })
  local requests = mock_transport_with_response(chat, "IDENT-A1 reply")
  submit_safely(chat, {})
  eq("identical unsent draft setup: first turn dispatched once", 1, #requests)
  ok("identical unsent draft setup: first turn idle", wait_idle(chat))
  chat:finish()

  -- Type an unsent draft whose text is identical to the submitted
  -- first turn, then restore and submit it.
  vim.api.nvim_buf_set_lines(chat.bufnr, -1, -1, false,
    { "IDENT-1 shared text", "", "# SHARED SECTION", "", "IDENT-2 shared body" })

  sessions.save(chat, { title = "unsent-draft-identical" })
  local listed = sessions.list()
  ok("identical unsent draft: session listed after save", type(listed) == "table" and #listed >= 1)
  local stem = type(listed) == "table" and listed[1] and listed[1].stem or nil
  local restored = stem and sessions.load(stem, { buffer_context = { bufnr = 1, filetype = "lua" } })
  ok("identical unsent draft: session restored", restored ~= nil)
  if not restored then
    fail("identical unsent draft: aborted without restored chat", "")
    cleanup()
    return
  end
  open_chats[#open_chats + 1] = restored
  local history_snapshot = vim.deepcopy(restored.messages)

  vim.api.nvim_buf_set_lines(restored.bufnr, -1, -1, false, { "", "IDENT-3 appended line" })

  requests = mock_transport(restored)
  submit_safely(restored, {})
  eq("identical unsent draft: exactly one request", 1, #requests)
  eq("identical unsent draft: outgoing message is the draft plus appended text",
    "IDENT-1 shared text\n\n# SHARED SECTION\n\nIDENT-2 shared body\n\nIDENT-3 appended line",
    last_message_content(requests[1]))
  eq("identical unsent draft: shared text present exactly once", 1,
    count_occurrences(last_message_content(requests[1]), "IDENT-1 shared text"))
  eq("identical unsent draft: history grew by exactly one message",
    #history_snapshot + 1, #restored.messages)
  local prior = {}
  for i = 1, #history_snapshot do
    prior[i] = restored.messages[i]
  end
  ok("identical unsent draft: prior history unchanged in position",
    vim.inspect(vim.tbl_map(function(m) return { role = m.role, content = m.content } end, history_snapshot))
    == vim.inspect(vim.tbl_map(function(m) return { role = m.role, content = m.content } end, prior)))
  ok("identical unsent draft: chat idle after completion", wait_idle(restored))

  cleanup()
end

-- ---------------------------------------------------------------------
-- Phase 13: content integrity with role-like headings
-- ---------------------------------------------------------------------
--
-- User-authored Markdown may contain headings exactly equal to the
-- configured conversation role headings. The correction must never
-- silently drop the beginning or end of such a draft:
--
-- * With an authoritative builder boundary (live chat, or a restored
--   chat after `ready_for_input`), the draft is extracted verbatim
--   from the current header to the buffer end, preserving every
--   legitimate heading -- inside fences, outside fences, and
--   interleaved with distinctive identifiers.
-- * With a restored boundary that is genuinely ambiguous (the
--   structural evidence cannot uniquely identify the unsent draft),
--   submission is refused outright: zero requests, no history
--   mutation, and no truncated or merged draft dispatched.
--
-- Role names come from the active configuration, never hardcoded.
-- Distinctive identifiers (MINT-*) bracket every role-like heading
-- so an exact-equality failure shows precisely which part was
-- dropped or merged.

local function phase_markdown_integrity()
  print("== content integrity: role-like headings ==")

  ok("integrity: wrapper installed", compat.is_active())
  ok("integrity: guard active", compat.guard_active())

  local UH, LH = "## " .. USER_ROLE, "## " .. LLM_ROLE
  local fence = "````lua" -- four backticks, as upstream renders CLOSED

  -- 1. Live chat, authoritative builder state: both role headings
  -- outside a fence, with identifiers before, between and after.
  local chat = fresh_chat()
  add_response(chat, CLOSED, {
    "MINT-1 live before",
    "", UH, "", "MINT-2 live user-heading body",
    "", LH, "", "MINT-3 live assistant-heading body",
    "", "MINT-4 live after",
  })
  local requests = mock_transport(chat)
  submit_safely(chat, {})
  eq("integrity live: exactly one request", 1, #requests)
  eq("integrity live: exact outgoing message",
    "MINT-1 live before\n\n" .. UH .. "\n\nMINT-2 live user-heading body\n\n" .. LH
      .. "\n\nMINT-3 live assistant-heading body\n\nMINT-4 live after",
    last_message_content(requests[1]))
  ok("integrity live: chat idle", wait_idle(chat))

  -- 2. Restored unsent multiline draft, both role headings inside a
  -- fenced code block. The fence makes the headings content, not
  -- boundaries, so the draft is uniquely identifiable and must be
  -- submitted in full.
  local save_dir = vim.fn.tempname()
  config.interactions.chat.sessions.save_dir = save_dir
  session_storage.ensure_dir()
  session_storage.invalidate()
  local function cleanup()
    for _, entry in ipairs(sessions.list()) do
      pcall(session_storage.delete, entry.stem)
    end
    session_storage.invalidate()
    pcall(vim.fn.delete, save_dir, "rf")
  end

  chat = fresh_chat()
  add_response(chat, CLOSED, { "MINT-10 history intro", "", "# SECTION", "", "MINT-11 history body" })
  requests = mock_transport_with_response(chat, "MINT-A10 reply")
  submit_safely(chat, {})
  eq("integrity fenced setup: first turn dispatched once", 1, #requests)
  ok("integrity fenced setup: first turn idle", wait_idle(chat))
  vim.api.nvim_buf_set_lines(chat.bufnr, -1, -1, false, {
    "MINT-12 fenced draft intro",
    "", fence, UH, "", "MINT-13 fenced user heading", "", LH, "", "MINT-14 fenced assistant heading",
    "", fence, "", "MINT-15 fenced draft after",
  })
  sessions.save(chat, { title = "integrity-fenced" })
  local listed = sessions.list()
  ok("integrity fenced: session listed after save", type(listed) == "table" and #listed >= 1)
  local stem = type(listed) == "table" and listed[1] and listed[1].stem or nil
  local restored = stem and sessions.load(stem, { buffer_context = { bufnr = 1, filetype = "lua" } })
  ok("integrity fenced: session restored", restored ~= nil)
  if restored then
    open_chats[#open_chats + 1] = restored
    vim.api.nvim_buf_set_lines(restored.bufnr, -1, -1, false, { "", "MINT-16 fenced appended" })
    requests = mock_transport(restored)
    submit_safely(restored, {})
    eq("integrity fenced: exactly one request", 1, #requests)
    eq("integrity fenced: exact outgoing message",
      "MINT-12 fenced draft intro\n\n" .. fence .. "\n" .. UH .. "\n\nMINT-13 fenced user heading\n\n" .. LH
        .. "\n\nMINT-14 fenced assistant heading\n\n" .. fence .. "\n\nMINT-15 fenced draft after"
        .. "\n\nMINT-16 fenced appended",
      last_message_content(requests[1]))
    ok("integrity fenced: chat idle", wait_idle(restored))
  else
    fail("integrity fenced: aborted without restored chat", "")
  end

  -- 3. Restored unsent multiline draft, both role headings outside
  -- a fence. The draft's headings are unfenced and role-like, so the
  -- structural evidence cannot uniquely identify the unsent draft:
  -- submission must be refused rather than silently submitting a
  -- truncated or merged draft. Recovery through `ready_for_input`
  -- then opens an authoritative boundary and submits exactly once.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "MINT-20 history intro" })
  requests = mock_transport_with_response(chat, "MINT-A20 reply")
  submit_safely(chat, {})
  eq("integrity unfenced setup: first turn dispatched once", 1, #requests)
  ok("integrity unfenced setup: first turn idle", wait_idle(chat))
  vim.api.nvim_buf_set_lines(chat.bufnr, -1, -1, false, {
    "MINT-21 unfenced draft before",
    "", UH, "", "MINT-22 unfenced user-heading body",
    "", LH, "", "MINT-23 unfenced assistant-heading body",
    "", "MINT-24 unfenced draft after",
  })
  sessions.save(chat, { title = "integrity-unfenced" })
  listed = sessions.list()
  ok("integrity unfenced: session listed after save", type(listed) == "table" and #listed >= 1)
  stem = type(listed) == "table" and listed[1] and listed[1].stem or nil
  restored = stem and sessions.load(stem, { buffer_context = { bufnr = 1, filetype = "lua" } })
  ok("integrity unfenced: session restored", restored ~= nil)
  if restored then
    open_chats[#open_chats + 1] = restored
    local history_len = #restored.messages
    requests = mock_transport(restored)
    submit_safely(restored, {})
    eq("integrity unfenced: ambiguous boundary refused (zero requests)", 0, #requests)
    eq("integrity unfenced: refusal leaves history unchanged", history_len, #restored.messages)
    ok("integrity unfenced: refusal leaves chat not busy",
      restored.current_request == nil and not restored._turn_in_progress)
    -- The boundary is genuinely ambiguous: `ready_for_input` must
    -- not invent an authoritative header that would let a truncated
    -- or merged draft be submitted. Refusal is the safe terminal
    -- state for this buffer; a user starts a new message instead.
    restored:ready_for_input()
    eq("integrity unfenced: ready_for_input invents no builder record",
      nil, restored.builder.state.current_header_line)
    requests = mock_transport(restored)
    submit_safely(restored, {})
    eq("integrity unfenced: still refused after ready_for_input", 0, #requests)
    eq("integrity unfenced: history still unchanged", history_len, #restored.messages)
  else
    fail("integrity unfenced: aborted without restored chat", "")
  end

  -- 4. Restored conversation with multiple historical turns and an
  -- unfenced role-like draft: the boundary is ambiguous, so the
  -- immediate submit is refused and no historical content is
  -- absorbed into a truncated or merged draft.
  chat = fresh_chat()
  add_response(chat, CLOSED, { "MINT-30 first turn" })
  add_second_turn(chat, { "MINT-31 second turn" })
  requests = mock_transport_with_response(chat, "MINT-A31 reply")
  submit_safely(chat, {})
  eq("integrity multi setup: second turn dispatched once", 1, #requests)
  ok("integrity multi setup: second turn idle", wait_idle(chat))
  vim.api.nvim_buf_set_lines(chat.bufnr, -1, -1, false, {
    "MINT-32 multi draft before",
    "", UH, "", "MINT-33 multi user-heading body",
    "", LH, "", "MINT-34 multi assistant-heading body",
    "", "MINT-35 multi draft after",
  })
  sessions.save(chat, { title = "integrity-multi" })
  listed = sessions.list()
  ok("integrity multi: session listed after save", type(listed) == "table" and #listed >= 1)
  stem = type(listed) == "table" and listed[1] and listed[1].stem or nil
  restored = stem and sessions.load(stem, { buffer_context = { bufnr = 1, filetype = "lua" } })
  ok("integrity multi: session restored", restored ~= nil)
  if restored then
    open_chats[#open_chats + 1] = restored
    history_len = #restored.messages
    requests = mock_transport(restored)
    submit_safely(restored, {})
    eq("integrity multi: ambiguous boundary refused (zero requests)", 0, #requests)
    eq("integrity multi: refusal leaves history unchanged", history_len, #restored.messages)
    ok("integrity multi: refusal leaves chat not busy",
      restored.current_request == nil and not restored._turn_in_progress)
    ok("integrity multi: no historical content dispatched",
      not (requests[1] and (payload_contains(requests[1], "MINT-30 first turn")
        or payload_contains(requests[1], "MINT-31 second turn"))))
  else
    fail("integrity multi: aborted without restored chat", "")
  end

  cleanup()
end

-- ---------------------------------------------------------------------
-- Run
-- ---------------------------------------------------------------------

local function main()
  phase_original()
  phase_install()
  phase_markdown()
  phase_boundaries()
  phase_context()
  phase_upgrade()
  phase_submit()
  phase_restored()
  phase_restored_usability()
  phase_unsent_draft()
  phase_unsent_draft_realistic()
  phase_unsent_draft_identical()
  phase_markdown_integrity()
  print(("== %d checks, %d failures =="):format(checks, failures))
  if failures > 0 then
    vim.cmd("cquit 1")
  end
  vim.cmd("qa!")
end

local ok_main, err = pcall(main)
close_all_chats()
if not ok_main then
  print("HARNESS-ERROR: " .. tostring(err))
  vim.cmd("cquit 2")
end
