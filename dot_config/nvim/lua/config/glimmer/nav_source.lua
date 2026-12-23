-- ~/.config/nvim/lua/config/glimmer/nav_source.lua
--
-- Numbered source tools: read_numbered (exact 1-based line ranges) and
-- grep_numbered (ripgrep matches with 1-based line numbers). Both read
-- only through nav_access, which applies the Glimmer read policy.

local access = require 'config.glimmer.nav_access'

local local_path = access.local_path
local relative = access.relative
local shorten = access.shorten
local source = access.source
local NAV_OUTPUT_LIMIT = access.NAV_OUTPUT_LIMIT

-- Report where the source came from, using the actual
-- modified state of the buffer that supplied it. An
-- unchanged loaded buffer is not a modified buffer, and
-- no new buffer is loaded solely to determine this.
local function origin_of(doc)
  if not doc.buf then
    return 'disk file'
  end

  return vim.bo[doc.buf].modified and 'modified Neovim buffer' or 'Neovim buffer'
end

-----------------------------------------------------------------------
-- Numbered source reads
-----------------------------------------------------------------------

-- Accept only genuine integers. CodeCompanion JSON may deliver
-- numbers as Lua integers or floats; strings, booleans and NaN
-- are rejected rather than coerced.
local function line_number(value)
  if type(value) == 'number' and value == math.floor(value) and value > 0 and value < 10000000 then
    return math.floor(value)
  end
end

local function read_numbered(ctx, args)
  local start = line_number(args.start_line)
  local stop = line_number(args.end_line)

  if not start or not stop or stop < start then
    return 'Invalid range. Supply positive 1-based integer start_line and end_line with end_line >= start_line.'
  end

  -- Validate the range before any source access: rejected requests
  -- must not read buffers or disk. source() then applies the same
  -- read-file approval, containment, sensitive-file, symlink and
  -- size protections as every other navigation read, and never
  -- initializes a language server.
  local doc, why = source(ctx, args.path)

  if not doc then
    return why
  end

  local total = #doc.rows
  local origin = origin_of(doc)

  -- Requests that return no lines must not report a line range.
  if total == 0 or start > total then
    local reason = 'start_line ' .. start .. ' is beyond EOF. Last line is ' .. total .. '.'

    if total == 0 then
      reason = 'the file is empty.'
    end

    return 'Source: ' .. doc.rel .. '\nLines: none of ' .. total .. ' (1-based)\nOrigin: ' .. origin .. '\n\nNo lines returned: ' .. reason
  end

  local last = math.min(stop, total)

  -- Build the header and line body within the navigation output
  -- budget, counting as we go so oversized ranges are never
  -- materialized in full. Headers are never truncated.
  local out = {
    'Source: ' .. doc.rel,
    'Lines ' .. start .. '-' .. last .. ' of ' .. total .. ' (1-based)',
    'Origin: ' .. origin,
    '',
  }

  local used = 0
  for _, line in ipairs(out) do
    used = used + #line + 1
  end

  -- Reserve space for the continuation notice before emitting any
  -- line, so the notice itself is never cut by execute()'s shorten().
  -- The reserved template is at least as long as the actual notice.
  local notice_template = '[truncated: returned lines ' .. start .. '-' .. last .. '; next unread line is ' .. (last + 1) .. ']'
  local budget = NAV_OUTPUT_LIMIT - used - #notice_template - 1

  local body_used = 0
  local returned_last = start - 1

  for i = start, last do
    local prefix = i .. ' | '
    local body = doc.rows[i]
    local text

    -- Source lines are never shown partially. A line that could not
    -- fit even as the only line of this response is replaced by an
    -- explicit notice and counted as returned, so every call makes
    -- progress and continuation cannot repeat the same line. Neovim
    -- represents NUL bytes as newlines in line lists; emitting them
    -- would create unnumbered output lines.
    if body:find('\n', 1, true) then
      text = prefix .. '[line ' .. i .. ' not displayed: contains NUL bytes (' .. #body .. ' bytes)]'
    elseif #prefix + #body + 1 > budget then
      text = prefix .. '[line ' .. i .. ' not displayed: too large (' .. #body .. ' bytes)]'
    else
      text = prefix .. body
    end

    if body_used + #text + 1 > budget then
      break
    end

    out[#out + 1] = text
    body_used = body_used + #text + 1
    returned_last = i
  end

  -- The first line always fits (as source or notice), so at least one
  -- line is returned. The header reports the actual returned range.
  if returned_last < last then
    out[2] = 'Lines ' .. start .. '-' .. returned_last .. ' of ' .. total .. ' (1-based)'
    out[#out + 1] = '[truncated: returned lines ' .. start .. '-' .. returned_last .. '; next unread line is ' .. (returned_last + 1) .. ']'
  end

  return table.concat(out, '\n')
end

-----------------------------------------------------------------------
-- Numbered text search
-----------------------------------------------------------------------

-- ripgrep stops after this many matches per file; output also stops at
-- the navigation budget. Displayed match lines are cut, with an explicit
-- marker, at SEARCH_LINE_BYTES.
local SEARCH_PER_FILE = 20
local SEARCH_LINE_BYTES = 400

local function buffer_modified(path)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_name(b) == path then
      return vim.bo[b].modified
    end
  end

  return false
end

-- Cut at a UTF-8 boundary and say so; never present a partial line silently.
local function search_line(text)
  if #text <= SEARCH_LINE_BYTES then
    return text
  end

  local stop = SEARCH_LINE_BYTES + 1

  while stop > 1 and text:byte(stop) >= 128 and text:byte(stop) < 192 do
    stop = stop - 1
  end

  return text:sub(1, stop - 1) .. ' [... line cut at ' .. (stop - 1) .. ' of ' .. #text .. ' bytes; use read_numbered]'
end

-- Search project text with ripgrep and return matching lines with
-- 1-based numbers. Text is shown only for files that ctx.file() allows,
-- the same check read_numbered applies; matches in other files are
-- counted, never shown. ripgrep defaults apply: ignored, hidden and
-- binary files are not searched and links are not followed.
-- Regular-expression syntax in a query searched literally.
local REGEX_SYNTAX = '[|*+?()%[%]{}^$\\]'

local function grep_numbered(ctx, args, retried)
  local query = args.query

  if type(query) ~= 'string' or query == '' or #query > 500 or query:find '[\r\n]' then
    return 'Invalid query. Supply a non-empty single-line query of at most 500 bytes.'
  end

  local rel = args.path == nil and '.' or args.path
  local target = local_path(ctx.root, rel, 'directory') or ctx.file(rel)

  if not target then
    return 'Path refused. Use a project-relative directory or an allowed file.'
  end

  if vim.fn.executable 'rg' ~= 1 then
    return 'Search unavailable: ripgrep (rg) is not installed.'
  end

  local cmd = { 'rg', '--json', '--no-config', '--sort', 'path', '--max-count', tostring(SEARCH_PER_FILE), '--max-filesize', '2M' }

  if args.regex ~= true then
    cmd[#cmd + 1] = '--fixed-strings'
  end

  if args.ignore_case == true then
    cmd[#cmd + 1] = '--ignore-case'
  end

  vim.list_extend(cmd, { '--regexp', query, '--', target })

  local r = vim.system(cmd, { cwd = ctx.root, text = true }):wait(10000)

  if r.signal and r.signal ~= 0 then
    return 'Search timed out or was interrupted. Narrow the path or query.'
  end

  -- Exit 1 means no match; exit 2 means an error, possibly with partial
  -- results, so it is reported unless matches were found.
  local files, order = {}, {}
  local total, shown_possible, withheld, withheld_files = 0, 0, 0, 0

  for line in (r.stdout or ''):gmatch '[^\n]+' do
    if line:find('{"type":"match"', 1, true) == 1 then
      local ok, event = pcall(vim.json.decode, line)
      local data = ok and type(event) == 'table' and event.data

      if type(data) == 'table' and type(data.path) == 'table' and type(data.path.text) == 'string' and type(data.line_number) == 'number' then
        local abs = data.path.text
        local file = files[abs]

        if not file then
          local file_rel = relative(ctx.root, abs)

          file = {
            rel = file_rel,
            allowed = file_rel ~= nil and ctx.file(file_rel) ~= nil,
            matches = {},
          }

          files[abs] = file

          if file.allowed then
            order[#order + 1] = abs
          else
            withheld_files = withheld_files + 1
          end
        end

        total = total + 1

        if file.allowed then
          local lines = type(data.lines) == 'table' and data.lines or {}
          local text = type(lines.text) == 'string' and lines.text:gsub('\r?\n$', '') or nil

          file.matches[#file.matches + 1] = {
            n = data.line_number,
            text = text and search_line(text) or '[line not displayed: not valid UTF-8]',
          }

          shown_possible = shown_possible + 1
        else
          withheld = withheld + 1
        end
      end
    end
  end

  if total == 0 then
    if r.code == 1 then
      local text = 'No matches for '
        .. vim.inspect(query)
        .. ' in '
        .. rel
        .. '. ripgrep skips ignored, hidden and binary files; no match does not prove absence.'

      -- A literal search for regex syntax (seen in every benchmark run:
      -- "a|b" meant as alternation) finds nothing. Told so, the model
      -- still did not retry, and fell back to location-only grep_search
      -- or whole-file reads; so retry as a regex once, labelled.
      if args.regex ~= true and query:find(REGEX_SYNTAX) then
        local again = grep_numbered(ctx, vim.tbl_extend('force', args, { regex = true }), true)

        if not again:find '^No matches' and not again:find '^Search failed' then
          return again
        end

        text = text .. ' The query was matched literally; it contains regular-expression syntax, so set regex = true if that was intended.'
      end

      return text
    end

    local err = (r.stderr or ''):match '[^\n]+' or ('exit ' .. tostring(r.code))

    return 'Search failed: ' .. shorten(err, 300)
  end

  -- Body within budget, complete match lines only, grouped by file.
  local reserve = 760
  local body, used, shown, capped = {}, 0, 0, false

  for _, abs in ipairs(order) do
    local file = files[abs]
    local heading = file.rel

    if buffer_modified(abs) then
      heading = heading .. '  (disk contents; the Neovim buffer has unsaved changes)'
    end

    if #file.matches >= SEARCH_PER_FILE then
      capped = true
    end

    if used + #heading + 2 > NAV_OUTPUT_LIMIT - reserve then
      break
    end

    body[#body + 1] = (#body > 0 and '\n' or '') .. heading
    used = used + #heading + 2

    local complete = true

    for _, m in ipairs(file.matches) do
      local entry = m.n .. ' | ' .. m.text

      if used + #entry + 1 > NAV_OUTPUT_LIMIT - reserve then
        complete = false
        break
      end

      body[#body + 1] = entry
      used = used + #entry + 1
      shown = shown + 1
    end

    if not complete then
      break
    end
  end

  local out = {
    'Search: '
      .. (args.regex == true and 'regex ' or 'text ')
      .. vim.inspect(query)
      .. (args.ignore_case == true and ' (ignore case)' or '')
      .. ' in '
      .. rel
      .. (retried and ' (no literal match, so searched as a regex)' or ''),
    'Matches: ' .. shown .. ' shown of ' .. total .. ' (1-based line numbers; disk contents; ignored, hidden and binary files not searched)',
    '',
  }

  if #body > 0 then
    out[#out + 1] = table.concat(body, '\n')
  end

  if shown < shown_possible then
    out[#out + 1] = '[truncated: ' .. (shown_possible - shown) .. ' further readable matches not shown; narrow the query or path]'
  end

  if capped then
    out[#out + 1] = '[some files reached the ' .. SEARCH_PER_FILE .. '-match per-file limit; later matches in them are not counted]'
  end

  if withheld > 0 then
    out[#out + 1] = '[' .. withheld .. ' matches in ' .. withheld_files .. ' files not readable through navigation were omitted]'
  end

  if r.code == 2 then
    out[#out + 1] = '[ripgrep reported errors for some files; results may be incomplete]'
  end

  return table.concat(out, '\n')
end

return {
  read_numbered = read_numbered,
  grep_numbered = grep_numbered,
}
