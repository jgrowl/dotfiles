-- Offline source-citation checker for Glimmer answers.
--
--   nvim -l scripts/glimmer-eval/check-citations.lua ANSWER_FILE [PROJECT_ROOT]
--
-- Reads a saved model answer (Markdown) and verifies every file:line
-- citation against the files tracked by git in PROJECT_ROOT (default:
-- the current directory). Makes no model requests and writes nothing.
--
-- Recognized citation forms (path may be wrapped in backticks):
--   path:48   path:241-247   path:L48   path#L241-L247
--   path line 48   path lines 241-247   path, lines 241–247
--
-- A path resolves when it equals, or is a unique path-suffix of, exactly
-- one tracked file, so basename citations such as glimmer_stats.lua:48
-- are checked when unambiguous. Untracked files are never opened.
--
-- Each citation is classified:
--   ok           an anchor (see below) occurs inside the cited lines
--   offset       the anchor occurs only elsewhere; nearest offset shown
--   anchor_miss  the anchor text does not occur in the file at all
--   in_range     no usable anchor; the cited lines exist
--   out_of_range a cited line is beyond the end of the file
--   unresolved   no tracked file matches, or the match is ambiguous
--
-- Anchors are the inline code spans on the citation's own line, and the
-- first non-blank line of a fenced code block that starts on the next
-- non-blank line. Spans shorter than 4 characters, spans that are the
-- citation itself, and spans that look like paths are ignored.
-- Whitespace runs are collapsed before comparing.
--
-- Exit status: 0 when no citation is offset, anchor_miss, out_of_range
-- or unresolved; 1 otherwise; 2 on usage or I/O errors.

local answer_path, root = arg[1], arg[2] or vim.fn.getcwd()

if not answer_path then
  io.stderr:write 'usage: nvim -l check-citations.lua ANSWER_FILE [PROJECT_ROOT]\n'
  os.exit(2)
end

root = vim.fs.normalize(vim.fn.fnamemodify(root, ':p')):gsub('/$', '')

local answer_ok, answer = pcall(vim.fn.readfile, answer_path)

if not answer_ok then
  io.stderr:write('cannot read ' .. answer_path .. '\n')
  os.exit(2)
end

local listed = vim.system({ 'git', '-C', root, 'ls-files', '-z' }, { text = true }):wait()

if listed.code ~= 0 then
  io.stderr:write('git ls-files failed in ' .. root .. '\n')
  os.exit(2)
end

local tracked = vim.split(listed.stdout, '\0', { trimempty = true })

-----------------------------------------------------------------------
-- Path resolution and file cache
-----------------------------------------------------------------------

local function resolve(path)
  path = path:gsub('^%./', '')

  local match

  for _, file in ipairs(tracked) do
    if file == path then
      return file
    end

    if file:sub(-#path - 1) == '/' .. path then
      if match then
        return nil, 'ambiguous'
      end

      match = file
    end
  end

  if match then
    return match
  end

  return nil, 'not tracked'
end

local files = {}

local function lines_of(rel)
  if files[rel] == nil then
    local ok, rows = pcall(vim.fn.readfile, root .. '/' .. rel)
    files[rel] = ok and rows or false
  end

  return files[rel] or nil
end

local function squash(s)
  return vim.trim((s:gsub('%s+', ' ')))
end

-----------------------------------------------------------------------
-- Citation extraction
-----------------------------------------------------------------------

-- Path: one or more path characters ending in .ext, not part of a URL.
local PATH = '([%w_%.%-/]+%.[%a][%w]*)'

local patterns = {
  PATH .. '`?:L?(%d+)%s*%-%s*L?(%d+)',
  PATH .. '`?#L(%d+)%-L(%d+)',
  PATH .. '`?,?%s+lines?%s+(%d+)%s*%-%s*(%d+)',
  PATH .. '`?:L?(%d+)',
  PATH .. '`?#L(%d+)',
  PATH .. '`?,?%s+lines?%s+(%d+)',
}

local function citations_in(line)
  local found, taken = {}, {}

  -- En and em dashes are multibyte; normalize them so ranges match.
  line = line:gsub('–', '-'):gsub('—', '-')

  for _, pat in ipairs(patterns) do
    local init = 1

    while true do
      local s, e, path, first, last = line:find(pat, init)

      if not s then
        break
      end

      init = e + 1

      local overlaps = false

      for _, span in ipairs(taken) do
        if s <= span[2] and e >= span[1] then
          overlaps = true
          break
        end
      end

      -- Skip URLs such as https://host/file.js:10.
      local url = path:find('//', 1, true) or line:sub(1, s - 1):find '%a+://[^%s]*$'

      if not overlaps and not url then
        taken[#taken + 1] = { s, e }
        found[#found + 1] = {
          pos = s,
          text = line:sub(s, e),
          path = path,
          first = tonumber(first),
          last = tonumber(last or first),
        }
      end
    end
  end

  table.sort(found, function(a, b)
    return a.pos < b.pos
  end)

  return found
end

---Inline code spans (CommonMark): a run of N backticks up to the next run
---of exactly N. One leading and trailing space is stripped, and a span
---written as `` `code` `` (backticks quoted inside) yields the code.
local function code_spans(line)
  local spans, pos = {}, 1

  while true do
    local s, e = line:find('`+', pos)

    if not s then
      break
    end

    local n, search, close_s, close_e = e - s + 1, e + 1, nil, nil

    while true do
      local a, b = line:find('`+', search)

      if not a then
        break
      end

      if b - a + 1 == n then
        close_s, close_e = a, b
        break
      end

      search = b + 1
    end

    if not close_s then
      -- An unmatched run is literal text.
      pos = e + 1
    else
      local text = line:sub(e + 1, close_s - 1)

      if text:match '^ .* $' and text:match '%S' then
        text = text:sub(2, -2)
      end

      local inner = text:match '^`([^`]*)`$'

      spans[#spans + 1] = inner or text
      pos = close_e + 1
    end
  end

  return spans
end

local function anchors_for(lines, i, cite_texts)
  local anchors = {}

  for _, span in ipairs(code_spans(lines[i])) do
    local text = squash(span)
    local is_cite = false

    for _, c in ipairs(cite_texts) do
      if c:find(span, 1, true) or span:find((c:gsub('`', '')), 1, true) then
        is_cite = true
      end
    end

    if #text >= 4 and not is_cite and not text:match '^[%w_%.%-/]+%.%a%w*$' then
      anchors[#anchors + 1] = text
    end
  end

  -- A fenced block starting on the next non-blank line.
  local j = i + 1

  while lines[j] and vim.trim(lines[j]) == '' do
    j = j + 1
  end

  if lines[j] and lines[j]:match '^%s*```' then
    local k = j + 1

    while lines[k] and vim.trim(lines[k]) == '' do
      k = k + 1
    end

    if lines[k] and not lines[k]:match '^%s*```' then
      local text = squash((lines[k]:gsub('^%s*%d+%s*|%s?', '')))

      if #text >= 4 then
        anchors[#anchors + 1] = text
      end
    end
  end

  return anchors
end

-----------------------------------------------------------------------
-- Classification
-----------------------------------------------------------------------

local function classify(c, anchors)
  local rel, why = resolve(c.path)

  if not rel then
    return 'unresolved', why
  end

  c.rel = rel

  local rows = lines_of(rel)

  if not rows then
    return 'unresolved', 'unreadable'
  end

  if c.first < 1 or c.last < c.first or c.last > #rows then
    return 'out_of_range', 'file has ' .. #rows .. ' lines'
  end

  if #anchors == 0 then
    return 'in_range'
  end

  local nearest, missing = nil, {}

  for _, anchor in ipairs(anchors) do
    local hit

    for n = c.first, c.last do
      if squash(rows[n]):find(anchor, 1, true) then
        hit = true
        break
      end
    end

    if hit then
      return 'ok', 'anchor `' .. anchor .. '`'
    end

    -- Code quoted across several cited lines on one line, possibly with
    -- an elision ("..." or "…"): every part, in order, in the cited
    -- lines joined by spaces.
    local joined = squash(table.concat(rows, ' ', c.first, c.last))
    local parts, pos = {}, 1

    for part in (anchor:gsub('…', '...') .. '...'):gmatch '(.-)%.%.%.' do
      part = vim.trim(part)

      if part ~= '' then
        parts[#parts + 1] = part
      end
    end

    local spans = #parts > 0 and (c.last > c.first or #parts > 1)

    for _, part in ipairs(spans and parts or {}) do
      local _, e = joined:find(part, pos, true)

      if not e then
        spans = false
        break
      end

      pos = e + 1
    end

    if spans then
      return 'ok', 'anchor `' .. anchor .. '` (across lines)'
    end

    local found_any = false

    for n, row in ipairs(rows) do
      if squash(row):find(anchor, 1, true) then
        found_any = true

        local delta = n < c.first and n - c.first or n - c.last

        if not nearest or math.abs(delta) < math.abs(nearest.delta) then
          nearest = { delta = delta, line = n, anchor = anchor }
        end
      end
    end

    if not found_any then
      missing[#missing + 1] = anchor
    end
  end

  if nearest then
    return 'offset', string.format('`%s` is at line %d (%+d)', nearest.anchor, nearest.line, nearest.delta)
  end

  return 'anchor_miss', '`' .. table.concat(missing, '`, `') .. '` not in file'
end

-----------------------------------------------------------------------
-- Report
-----------------------------------------------------------------------

local order = { 'ok', 'in_range', 'offset', 'anchor_miss', 'out_of_range', 'unresolved' }
local counts = {}

for _, k in ipairs(order) do
  counts[k] = 0
end

local out = {}

for i, line in ipairs(answer) do
  local cites = citations_in(line)

  if #cites > 0 then
    local texts = {}

    for _, c in ipairs(cites) do
      texts[#texts + 1] = c.text
    end

    local anchors = anchors_for(answer, i, texts)

    for _, c in ipairs(cites) do
      local verdict, detail = classify(c, anchors)

      counts[verdict] = counts[verdict] + 1

      out[#out + 1] = string.format(
        '%-12s answer:%d  %s:%d%s%s',
        verdict,
        i,
        c.rel or c.path,
        c.first,
        c.last ~= c.first and ('-' .. c.last) or '',
        detail and ('  ' .. detail) or ''
      )
    end
  end
end

local total, bad = 0, 0

for _, k in ipairs(order) do
  total = total + counts[k]
end

bad = counts.offset + counts.anchor_miss + counts.out_of_range + counts.unresolved

local summary = { 'citations=' .. total }

for _, k in ipairs(order) do
  summary[#summary + 1] = k .. '=' .. counts[k]
end

out[#out + 1] = table.concat(summary, ' ')

local checked = counts.ok + counts.offset + counts.anchor_miss

if checked > 0 then
  out[#out + 1] = string.format('anchored accuracy: %d/%d (%.0f%%)', counts.ok, checked, 100 * counts.ok / checked)
end

io.stdout:write(table.concat(out, '\n') .. '\n')
os.exit(bad == 0 and 0 or 1)
