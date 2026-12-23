-- Glimmer-only tool approval policy for CodeCompanion (written for v19.27).
--
-- CodeCompanion lets a tool's `require_approval_before` be a function that is
-- called for every tool call with (tool, tools). `approval_hook` builds such
-- functions: for chats whose adapter is not Glimmer they return the tool's
-- original setting unchanged; for Glimmer chats they skip the approval prompt
-- only when the specific call is read-only and stays inside the workspace.
--
-- Everything not recognised as safe falls back to the normal prompt. File
-- edits, file creation and deletion keep their own approval paths and are not
-- touched here. config.glimmer.trust adds two rules: exact commands the user
-- trusted for a project run without a prompt, and once a chat has taken in
-- external content (web, MCP) its commands and network tools always ask.

local M = {}

M.ADAPTER = 'glimmer'

---------------------------------------------------------------------------
-- Workspace and path checks
---------------------------------------------------------------------------

---Realpath of Neovim's cwd, or nil when it is too broad to auto-allow.
---run_command executes in the process cwd while the native tools use
---getcwd(), which may be window- or tab-local; if they differ, allow nothing.
---@return string|nil
function M.workspace_root()
  local cwd = vim.uv.fs_realpath(vim.uv.cwd())
  if not cwd or vim.uv.fs_realpath(vim.fn.getcwd()) ~= cwd then
    return nil
  end
  local home = vim.uv.fs_realpath(vim.env.HOME or '') or vim.env.HOME
  if cwd == '/' or cwd == home then
    return nil
  end
  return cwd
end

-- Lua patterns matched against each path segment (case-insensitive).
-- stylua: ignore start
local SENSITIVE_SEGMENTS = {
  '^%.env$', '^%.env%.', '^%.envrc$',
  '%.pem$', '%.key$', '%.p12$', '%.pfx$', '%.jks$', '%.kdbx$', '%.keystore$',
  '^id_rsa', '^id_dsa', '^id_ecdsa', '^id_ed25519',
  '^%.netrc$', '^%.git%-credentials$', '^%.npmrc$', '^%.pypirc$', '^%.htpasswd$',
  '%.tfvars$', '%.tfstate',
  'credential', 'secret',
  '^%.ssh$', '^%.gnupg$', '^%.aws$', '^%.docker$', '^%.kube$', '^%.password%-store$',
}
-- stylua: ignore end

---@param rel string path relative to the workspace (or as written)
---@return boolean
function M.is_sensitive(rel)
  local lower = rel:lower()
  if lower:find '%.git/config$' or lower == '.git/config' then
    return true
  end
  -- ':' also separates segments so git object names like HEAD:.env are caught.
  for segment in lower:gmatch '[^/:]+' do
    for _, pat in ipairs(SENSITIVE_SEGMENTS) do
      if segment:find(pat) then
        return true
      end
    end
  end
  return false
end

---Resolve symlinks for an existing path, or for its nearest existing parent.
---@param abs string
---@return string
local function resolve(abs)
  local real = vim.uv.fs_realpath(abs)
  if real then
    return real
  end
  local parent = vim.fs.dirname(abs)
  if parent == abs then
    return abs
  end
  return vim.fs.joinpath(resolve(parent), vim.fs.basename(abs))
end

---True when `path` (absolute, or relative to the workspace) stays inside the
---workspace after resolving `..` and symlinks, and is not sensitive.
---@param path string
---@param root? string
---@return boolean
function M.path_ok(path, root)
  root = root or M.workspace_root()
  if not root or type(path) ~= 'string' or path:sub(1, 1) == '~' then
    return false
  end
  if path == '' then
    return true
  end
  if M.is_sensitive(path) then
    return false
  end
  local abs = path:sub(1, 1) == '/' and path or (root .. '/' .. path)
  local real = resolve(vim.fs.normalize(abs))
  if real ~= root and real:sub(1, #root + 1) ~= root .. '/' then
    return false
  end
  return not M.is_sensitive(real:sub(#root + 2))
end

---------------------------------------------------------------------------
-- Shell command analysis (commands run as `sh -c`, which is dash here)
---------------------------------------------------------------------------

local SH_IS_DASH = (vim.uv.fs_realpath '/bin/sh' or ''):match 'dash$' ~= nil

---Split a command line into simple commands. Returns nil for any construct
---the policy does not model (substitutions, variables, subshells, ...).
---@param s string
---@return table[]|nil commands, string|nil reason
function M.parse(s)
  if type(s) ~= 'string' or s:find '[\n\r]' then
    return nil, 'multi-line or missing command'
  end

  local commands, current = {}, { words = {} }
  local word, quoted_any, glob, in_word = '', false, false, false
  local i, n = 1, #s

  local function end_word()
    if in_word then
      table.insert(current.words, { text = word, glob = glob, quoted = quoted_any })
    end
    word, quoted_any, glob, in_word = '', false, false, false
  end
  local function end_command()
    end_word()
    if #current.words == 0 then
      return false
    end
    table.insert(commands, current)
    current = { words = {} }
    return true
  end

  while i <= n do
    local c = s:sub(i, i)
    if c == ' ' or c == '\t' then
      end_word()
      i = i + 1
    elseif c == "'" then
      local j = s:find("'", i + 1, true)
      if not j then
        return nil, 'unterminated quote'
      end
      word, in_word, quoted_any = word .. s:sub(i + 1, j - 1), true, true
      i = j + 1
    elseif c == '"' then
      local j = s:find('"', i + 1, true)
      if not j then
        return nil, 'unterminated quote'
      end
      local inner = s:sub(i + 1, j - 1)
      if inner:find '[%$`\\]' then
        return nil, 'expansion inside double quotes'
      end
      word, in_word, quoted_any = word .. inner, true, true
      i = j + 1
    elseif c == '|' or c == ';' or c == '&' then
      local two = s:sub(i, i + 1)
      if two == '||' or two == '&&' then
        i = i + 2
      elseif c == '|' or c == ';' then
        i = i + 1
      else
        return nil, 'background or unsupported & operator'
      end
      if s:sub(i, i) == '&' then
        return nil, 'unsupported |& operator'
      end
      if not end_command() then
        return nil, 'empty command'
      end
    elseif c == '>' or c == '<' then
      -- A preceding all-digit unquoted word is the redirected fd.
      local fd = (in_word and not quoted_any and word:match '^%d+$') and word or nil
      if fd then
        word, in_word = '', false
      else
        end_word()
      end
      local op = c
      i = i + 1
      while s:sub(i, i):match '[<>&|]' do
        op = op .. s:sub(i, i)
        i = i + 1
      end
      while s:sub(i, i):match '[ \t]' do
        i = i + 1
      end
      local j = i
      while j <= n and not s:sub(j, j):match '[%s|;&<>\'"]' do
        j = j + 1
      end
      local target = s:sub(i, j - 1)
      i = j
      local ok = (op == '>' or op == '>>' or op == '>|') and target == '/dev/null' or (op == '>&' and (target == '1' or target == '2'))
      if not ok then
        return nil, 'redirection other than to /dev/null or 2>&1'
      end
    elseif c == '\\' or c == '$' or c == '`' or c == '(' or c == ')' then
      return nil, 'escape, expansion or subshell'
    elseif c == '#' and not in_word then
      return nil, 'comment'
    elseif c == '~' and not in_word then
      return nil, 'tilde expansion'
    elseif (c == '{' or c == '}') and not SH_IS_DASH then
      return nil, 'brace expansion'
    else
      if c == '*' or c == '?' or c == '[' then
        glob = true
      end
      word, in_word = word .. c, true
      i = i + 1
    end
  end
  end_word()
  if #current.words > 0 then
    table.insert(commands, current)
  elseif #commands > 0 then
    return nil, 'trailing operator'
  end
  if #commands == 0 then
    return nil, 'empty command'
  end
  for _, cmd in ipairs(commands) do
    local first = cmd.words[1]
    if first.text == '{' or first.text == '}' or first.text == '!' then
      return nil, 'grouping'
    end
    if first.text:find '=' then
      return nil, 'variable assignment'
    end
  end
  return commands
end

---Check a word that may name a path, expanding unquoted globs as dash would.
---@param w { text: string, glob: boolean }
---@param root string
---@return boolean
local function word_paths_ok(w, root)
  if not M.path_ok(w.text, root) then
    return false
  end
  if w.glob then
    for _, match in ipairs(vim.fn.glob(root .. '/' .. w.text, false, true)) do
      if not M.path_ok(match, root) then
        return false
      end
    end
  end
  return true
end

local function is_flag(t)
  return t:sub(1, 1) == '-' and t ~= '-'
end

---Generic argument validation for allowlisted commands.
---@param words table[] argv words (words[1] is the command)
---@param spec table
---@param root string
---@return boolean, string|nil, table info { flags = set, paths = list, after_dashdash = list }
local function check_args(words, spec, root)
  local positional = 0
  local skip_next, value_next, pattern_given = false, false, false
  local info = { flags = {}, paths = {}, after_dashdash = {} }
  local dashdash = false
  -- Modes such as `rg --files` take no pattern: every positional is a path.
  for idx = 2, #words do
    if spec.no_pattern_flags and spec.no_pattern_flags[words[idx].text] then
      pattern_given = true
    end
  end
  for idx = 2, #words do
    local w = words[idx]
    local t = w.text
    if skip_next then
      skip_next = false -- value of -e/--regexp: a search pattern, not a path
    elseif value_next then
      value_next = false -- value of an option such as -g/--glob: check it, not positional
      if not word_paths_ok(w, root) then
        return false, 'option value outside workspace or sensitive: ' .. t
      end
    elseif t == '--' then
      dashdash = true
    elseif is_flag(t) and not dashdash then
      info.flags[t:match '^(%-%-[^=]+)=' or t] = true
      if spec.value_flags and spec.value_flags[t] then
        value_next = true
      end
      local long, value = t:match '^(%-%-[^=]+)=(.*)$'
      long = long or (t:sub(1, 2) == '--' and t or nil)
      if long then
        for _, bad in ipairs(spec.deny_long or {}) do
          -- Exact match; a trailing * marks a prefix (e.g. --no-ignore*).
          local prefix = bad:sub(-1) == '*' and bad:sub(1, -2)
          if long == bad or (prefix and vim.startswith(long, prefix)) then
            return false, 'flag ' .. long
          end
        end
        if value and value ~= '' and not word_paths_ok({ text = value, glob = false }, root) then
          return false, 'flag value outside workspace'
        end
      else
        local letters = t:sub(2)
        for ch in (spec.deny_short or ''):gmatch '.' do
          if letters:find(ch, 1, true) then
            return false, 'flag -' .. ch
          end
        end
        for _, bad in ipairs(spec.deny_word or {}) do
          if t == bad then
            return false, 'flag ' .. t
          end
        end
      end
      if spec.pattern_flags and spec.pattern_flags[t] then
        skip_next, pattern_given = true, true
      end
    else
      for _, bad in ipairs(spec.deny_word or {}) do
        if t == bad then
          return false, 'argument ' .. t
        end
      end
      positional = positional + 1
      local is_pattern = spec.first_positional_is_pattern and positional == 1 and not pattern_given and not dashdash
      if not is_pattern then
        if not word_paths_ok(w, root) then
          return false, 'path outside workspace or sensitive: ' .. t
        end
        table.insert(dashdash and info.after_dashdash or info.paths, t)
      end
    end
  end
  if spec.max_positional and positional > spec.max_positional then
    return false, 'too many arguments'
  end
  return true, nil, info
end

-- stylua: ignore start
local SPECS = {
  -- Report-only checkers; CHECKERS below restricts their flags and
  -- requires explicit files.
  luac = {}, stylua = {},
  shellcheck = { value_flags = { ['-s'] = true, ['-S'] = true, ['-e'] = true, ['-i'] = true, ['-f'] = true } },
  cat = {}, head = {}, nl = {}, ls = {}, cut = {}, tr = {}, tac = {}, rev = {},
  pwd = {}, echo = {}, printf = {}, ['true'] = {}, basename = {}, dirname = {}, stat = {},
  tail = { deny_short = 'fF', deny_long = { '--follow', '--pid', '--retry' } },
  wc = { deny_long = { '--files0-from' } },
  sort = {
    deny_short = 'oT',
    deny_long = { '--output', '--compress-program', '--temporary-directory', '--files0-from', '--random-source' },
  },
  uniq = { max_positional = 1 },
  tree = { deny_short = 'o', deny_long = { '--output', '--fromfile' } },
  grep = {
    -- R follows symlinks; f reads patterns from a (possibly outside) file
    deny_short = 'Rf', deny_long = { '--dereference-recursive', '--file' },
    pattern_flags = { ['-e'] = true, ['--regexp'] = true }, first_positional_is_pattern = true,
    value_flags = {
      ['-m'] = true, ['-A'] = true, ['-B'] = true, ['-C'] = true, ['-d'] = true, ['-D'] = true,
      ['--include'] = true, ['--exclude'] = true, ['--exclude-dir'] = true,
    },
  },
  rg = {
    -- L follow symlinks, z run decompressors, u/. search ignored and hidden
    -- files, f read patterns from a file
    deny_short = 'Lzu.f',
    deny_long = {
      '--pre*', '--search-zip', '--follow', '--hostname-bin', '--hidden',
      '--no-ignore*', '--unrestricted', '--file', '--ignore-file',
    },
    pattern_flags = { ['-e'] = true, ['--regexp'] = true }, first_positional_is_pattern = true,
    no_pattern_flags = { ['--files'] = true, ['--type-list'] = true },
    value_flags = {
      ['-g'] = true, ['--glob'] = true, ['--iglob'] = true, ['-t'] = true, ['--type'] = true,
      ['-T'] = true, ['--type-not'] = true, ['-A'] = true, ['-B'] = true, ['-C'] = true,
      ['-m'] = true, ['--max-count'] = true, ['-M'] = true, ['-d'] = true, ['--max-depth'] = true,
      ['-E'] = true, ['-j'] = true, ['-r'] = true, ['--replace'] = true, ['--sort'] = true, ['--sortr'] = true,
    },
  },
  fdfind = {
    deny_short = 'xXLHIu',
    deny_long = { '--exec*', '--follow', '--hidden', '--no-ignore*', '--unrestricted' },
    first_positional_is_pattern = true,
  },
  find = {
    deny_word = {
      '-exec', '-execdir', '-ok', '-okdir', '-delete', '-fprint', '-fprint0',
      '-fprintf', '-fls', '-L', '-follow',
    },
  },
}
-- stylua: ignore end
SPECS.egrep, SPECS.fgrep, SPECS.fd = SPECS.grep, SPECS.grep, SPECS.fdfind

---sed: only print/quit scripts such as `10,40p`, `/re/p`, `5q`; no -i/-f.
local function check_sed(words, root)
  local scripts, files, expect_script = {}, {}, false
  for idx = 2, #words do
    local t = words[idx].text
    if expect_script then
      table.insert(scripts, t)
      expect_script = false
    elseif t == '-e' or t == '--expression' then
      expect_script = true
    elseif t == '-n' or t == '-E' or t == '-r' or t == '--quiet' or t == '--silent' or t == '-s' or t == '-u' then
      -- read-only flags
    elseif is_flag(t) then
      return false, 'sed flag ' .. t
    elseif #scripts == 0 then
      table.insert(scripts, t)
    else
      table.insert(files, words[idx])
    end
  end
  if #scripts == 0 then
    return false, 'sed without script'
  end
  local addr = { '^%d+', '^%$', '^/[^/]*/' }
  local function strip_addr(str)
    for _, p in ipairs(addr) do
      local a, b = str:find(p)
      if a then
        return str:sub(b + 1), true
      end
    end
    return str, false
  end
  for _, script in ipairs(scripts) do
    for piece in (script .. ';'):gmatch '([^;]*);' do
      local rest, had = strip_addr(vim.trim(piece))
      if had and rest:sub(1, 1) == ',' then
        rest = strip_addr(rest:sub(2))
      end
      if not (rest == 'p' or rest == 'q' or rest == 'Q' or rest == '=' or rest == 'l' or rest == 'd' or rest == '') then
        return false, 'sed command ' .. piece
      end
    end
  end
  for _, w in ipairs(files) do
    if not word_paths_ok(w, root) then
      return false, 'path outside workspace or sensitive: ' .. w.text
    end
  end
  return true
end

---------------------------------------------------------------------------
-- Content exposure: commands that print file contents across a scope must
-- not reach sensitive files. Scopes are listed with the same tools and
-- ignore rules the command would use; any failure means "ask".
---------------------------------------------------------------------------

---Run a listing command in the workspace.
---@return string[]|nil lines, integer|nil code
local function list(cmd, root)
  local ok, res = pcall(function()
    return vim.system(cmd, { cwd = root, text = true, timeout = 3000 }):wait()
  end)
  if not ok or not res then
    return nil
  end
  local lines = vim.split(res.stdout or '', '\n', { trimempty = true })
  -- rg --files exits 1 when the scope is empty.
  if res.code == 0 or (res.code == 1 and #lines == 0 and cmd[1] == 'rg') then
    return lines, res.code
  end
  return nil, res.code
end

---@return string|nil reason when any listed path is sensitive or listing failed
local function sensitive_in(cmd, root)
  local files = list(cmd, root)
  if not files then
    return 'could not list ' .. table.concat(cmd, ' ', 1, 2)
  end
  for _, f in ipairs(files) do
    if M.is_sensitive(f) then
      return 'scope includes sensitive file ' .. f
    end
  end
end

---Search scope: the given paths, or the whole workspace when none are given
---or any is missing (a mis-parsed option value must not narrow the scope).
local function scope(paths, root)
  if #paths == 0 then
    return { '.' }
  end
  for _, p in ipairs(paths) do
    if not vim.uv.fs_stat(p:sub(1, 1) == '/' and p or (root .. '/' .. p)) then
      return { '.' }
    end
  end
  return paths
end

---Do any short-flag clusters contain one of `letters`?
local function short_has(flags, letters)
  for f in pairs(flags) do
    if f:match '^%-[^-]' and f:sub(2):find('[' .. letters .. ']') then
      return true
    end
  end
  return false
end

---Are all short clusters made of known boolean flags, with one listing flag?
local function list_only(flags, long_list, booleans, listing)
  for _, l in ipairs(long_list) do
    if flags[l] then
      return true
    end
  end
  for f in pairs(flags) do
    local letters = f:match '^%-([^-].*)$'
    if letters and not letters:find('[^' .. booleans .. ']') and letters:find('[' .. listing .. ']') then
      return true
    end
  end
  return false
end

local RG_LIST = { '--files', '--type-list', '--files-with-matches', '--files-without-match', '--count', '--count-matches', '--quiet' }
local GREP_LIST = { '--files-with-matches', '--files-without-match', '--count', '--quiet', '--silent' }

---rg prints matching lines of every non-ignored, non-hidden file in scope.
local function rg_exposure(info, root)
  if list_only(info.flags, RG_LIST, 'inNwxvsSFlcqH', 'lcq') then
    return nil
  end
  return sensitive_in(vim.list_extend({ 'rg', '--files', '--' }, scope(info.paths, root)), root)
end

---Recursive grep ignores .gitignore and includes hidden files.
local function grep_exposure(info, root)
  local recursive = info.flags['--recursive'] or info.flags['--directories'] or short_has(info.flags, 'rd')
  if not recursive or list_only(info.flags, GREP_LIST, 'rinwxvsHhIlLcqEFG', 'lLcq') then
    return nil
  end
  return sensitive_in(vim.list_extend({ 'rg', '--files', '--hidden', '--no-ignore', '--glob', '!.git', '--' }, scope(info.paths, root)), root)
end

---Git output that includes file contents, across tracked files and history.
local GIT_PATCH_FLAGS = { '-p', '--patch', '-u', '--word-diff', '--full-diff' }
-- stylua: ignore start
local GIT_SUMMARY_FLAGS = {
  '--stat', '--numstat', '--shortstat', '--dirstat', '--name-only', '--name-status',
  '--summary', '--compact-summary', '--quiet', '--exit-code', '--no-patch', '-s',
}
-- stylua: ignore end
---For diff, show and log: list exactly the files whose content the
---command would print, by running it with --name-only, and report a
---sensitive one. Only when every revision argument is a commit (or a
---range of commits) or an existing path, so the listing has the same
---meaning; blobs, trees, stashes and line-range logs keep the
---conservative check. Renames are listed as both paths. Returns
---handled, reason.
---@return boolean handled, string|nil reason
local function shown_files(sub, info, root, rest)
  if (sub ~= 'diff' and sub ~= 'show' and sub ~= 'log') or info.flags['--no-index'] then
    return false
  end

  for f in pairs(info.flags) do
    if f:match '^%-L' then
      return false
    end
  end

  -- Options taking a separate value; the value is not a revision or path.
  -- stylua: ignore start
  local takes_value = {
    ['-n'] = true, ['--max-count'] = true, ['--skip'] = true, ['--since'] = true, ['--until'] = true,
    ['--after'] = true, ['--before'] = true, ['--author'] = true, ['--committer'] = true, ['--grep'] = true,
  }
  -- stylua: ignore end

  -- git requires options before revisions and paths, so the listing
  -- options go just before the first of those (after the user's own
  -- options, so that --no-renames overrides -M).
  local at = #rest + 1

  for k = 2, #rest do
    local t = rest[k].text

    if t == '--' then
      at = math.min(at, k)
      break
    end

    if not is_flag(t) and not takes_value[rest[k - 1].text] then
      at = math.min(at, k)

      local is_path = vim.uv.fs_stat(t:sub(1, 1) == '/' and t or (root .. '/' .. t)) ~= nil

      if not is_path then
        for _, rev in ipairs(vim.split(t, '%.%.%.?')) do
          if rev ~= '' and not list({ 'git', 'rev-parse', '--verify', '--quiet', '--end-of-options', rev .. '^{commit}' }, root) then
            return false
          end
        end
      end
    end
  end

  local cmd = { 'git', sub }

  for k = 2, at - 1 do
    cmd[#cmd + 1] = rest[k].text
  end

  vim.list_extend(cmd, { '--name-only', '--no-renames', '--no-ext-diff', '--no-textconv' })

  if sub ~= 'diff' then
    cmd[#cmd + 1] = '--format='
  end

  for k = at, #rest do
    cmd[#cmd + 1] = rest[k].text
  end

  local files = list(cmd, root)

  if not files then
    return true, 'could not list the files git ' .. sub .. ' would show'
  end

  for _, f in ipairs(files) do
    if M.is_sensitive(f) then
      return true, 'shows sensitive file ' .. f
    end
  end

  return true, nil
end

local function git_exposure(sub, info, root, rest)
  local patch = false
  for _, f in ipairs(GIT_PATCH_FLAGS) do
    patch = patch or info.flags[f]
  end
  for f in pairs(info.flags) do
    patch = patch or f:match '^%-U' or f:match '^%-%-unified' or f:match '^%-L' or f:match '^%-%-word%-diff'
  end
  local content = sub == 'grep' or sub == 'cat-file' or ((sub == 'log' or sub == 'stash') and patch)
  if sub == 'diff' or sub == 'show' then
    -- Summary-only output (names, counts) is not content unless a patch is also requested.
    local summary = false
    for _, f in ipairs(GIT_SUMMARY_FLAGS) do
      summary = summary or info.flags[f]
    end
    content = patch or not summary
  end
  if not content then
    return nil
  end
  if sub == 'grep' then
    if info.flags['--untracked'] or info.flags['--no-index'] then
      return 'git grep outside tracked files'
    end
    if list_only(info.flags, { '--name-only', '--files-with-matches', '--files-without-match', '--count', '--quiet' }, 'inwvlLcqEFG', 'lLcq') then
      return nil
    end
  end
  local handled, reason = shown_files(sub, info, root, rest)
  if handled then
    return reason
  end
  local spec = info.after_dashdash
  return sensitive_in(vim.list_extend({ 'git', 'ls-files', '--' }, vim.deepcopy(spec)), root)
    or sensitive_in(vim.list_extend({ 'git', 'log', '--all', '--format=', '--name-only', '--' }, vim.deepcopy(spec)), root)
end

---get_changed_files shows staged, unstaged and conflicted diffs.
---@return boolean safe
function M.changed_files_ok(root)
  local unstaged, code = list({ 'git', 'diff', '--name-only' }, root)
  if not unstaged then
    return code == 128 -- not a repository: the tool reports an error, nothing is shown
  end
  local staged = list({ 'git', 'diff', '--cached', '--name-only' }, root)
  if not staged then
    return false
  end
  for _, f in ipairs(vim.list_extend(unstaged, staged)) do
    if M.is_sensitive(f) then
      return false
    end
  end
  return true
end

-- stylua: ignore start
local GIT_READ = {
  status = true, diff = true, log = true, show = true, ['ls-files'] = true,
  ['ls-tree'] = true, grep = true, blame = true, ['rev-parse'] = true,
  describe = true, shortlog = true, ['show-ref'] = true, ['merge-base'] = true,
  ['cat-file'] = true, branch = true, tag = true, stash = true,
}
local GIT_BRANCH_LIST = {
  ['--list'] = true, ['-l'] = true, ['-a'] = true, ['--all'] = true, ['-r'] = true,
  ['--remotes'] = true, ['-v'] = true, ['-vv'] = true, ['--verbose'] = true,
  ['--show-current'] = true, ['--no-color'] = true,
}
-- stylua: ignore end

---git: read-only subcommands, no global options except --no-pager.
local function check_git(words, root)
  local idx = 2
  while words[idx] and is_flag(words[idx].text) do
    if words[idx].text ~= '--no-pager' then
      return false, 'git global option ' .. words[idx].text
    end
    idx = idx + 1
  end
  local sub = words[idx] and words[idx].text
  if not sub or not GIT_READ[sub] then
    return false, 'git subcommand ' .. tostring(sub)
  end
  local rest = { words[1] }
  for k = idx + 1, #words do
    table.insert(rest, words[k])
  end
  if sub == 'branch' then
    for k = 2, #rest do
      if not GIT_BRANCH_LIST[rest[k].text] then
        return false, 'git branch ' .. rest[k].text
      end
    end
    return true
  elseif sub == 'tag' then
    if #rest > 1 and rest[2].text ~= '-l' and rest[2].text ~= '--list' then
      return false, 'git tag without --list'
    end
  elseif sub == 'stash' then
    local action = rest[2] and rest[2].text
    if action ~= 'list' and action ~= 'show' then
      return false, 'git stash ' .. tostring(action)
    end
    table.remove(rest, 2)
  end
  local ok, why, info = check_args(rest, {
    deny_short = sub == 'grep' and 'O' or nil,
    deny_long = { '--output*', '--ext-diff', '--open-files-in-pager', '--exec*' },
    pattern_flags = { ['-e'] = true, ['-S'] = true, ['-G'] = true },
    first_positional_is_pattern = sub == 'grep',
  }, root)
  if not ok then
    return false, why
  end
  local exposed = git_exposure(sub, info, root, rest)
  if exposed then
    return false, exposed
  end
  return true
end

-- Linters and parsers that only report on the files they are given. Only
-- the listed flags are accepted: stylua and luac write files without
-- --check and -p, and shellcheck -x / --source-path would follow sourced
-- files outside the workspace and print their lines.
-- stylua: ignore start
local CHECKERS = {
  luac = { required = '-p', flags = { ['-p'] = true } },
  stylua = {
    required = '--check',
    flags = { ['--check'] = true, ['--verify'] = true, ['--color'] = true, ['--output-format'] = true },
  },
  shellcheck = {
    flags = {
      ['-s'] = true, ['--shell'] = true, ['-S'] = true, ['--severity'] = true, ['-e'] = true, ['--exclude'] = true,
      ['-i'] = true, ['--include'] = true, ['-f'] = true, ['--format'] = true, ['--color'] = true,
    },
  },
}
-- stylua: ignore end

---Explicit workspace files only (directories could reach sensitive files
---that the path checks never saw), and only the allowed flags.
---@return string|nil reason
local function checker_exposure(name, info, root)
  local spec = CHECKERS[name]
  if spec.required and not info.flags[spec.required] then
    return name .. ' only with ' .. spec.required
  end
  for f in pairs(info.flags) do
    if not spec.flags[f] then
      return name .. ' flag ' .. f
    end
  end
  local files = vim.list_extend(vim.deepcopy(info.paths), info.after_dashdash)
  if #files == 0 then
    return name .. ' without explicit files'
  end
  for _, f in ipairs(files) do
    local stat = vim.uv.fs_stat(f:sub(1, 1) == '/' and f or (root .. '/' .. f))
    if not stat or stat.type ~= 'file' then
      return name .. ' on a non-file: ' .. f
    end
  end
end

---Is this shell command read-only and confined to the workspace?
---@param cmd string
---@param root? string
---@return boolean ok, string|nil reason
function M.command_ok(cmd, root)
  root = root or M.workspace_root()
  if not root then
    return false, 'workspace is $HOME or /'
  end
  local commands, reason = M.parse(cmd)
  if not commands then
    return false, reason
  end
  for _, c in ipairs(commands) do
    local name = c.words[1].text
    local ok, why
    if name == 'sed' then
      ok, why = check_sed(c.words, root)
    elseif name == 'git' then
      ok, why = check_git(c.words, root)
    elseif SPECS[name] then
      local info
      ok, why, info = check_args(c.words, SPECS[name], root)
      if ok and name == 'rg' then
        why = rg_exposure(info, root)
      elseif ok and SPECS[name] == SPECS.grep then
        why = grep_exposure(info, root)
      elseif ok and CHECKERS[name] then
        why = checker_exposure(name, info, root)
      end
      ok = ok and why == nil
    else
      ok, why = false, 'command not allowlisted: ' .. name
    end
    if not ok then
      return false, why
    end
  end
  return true
end

---------------------------------------------------------------------------
-- Per-tool decisions and the CodeCompanion hook
---------------------------------------------------------------------------

---Should this Glimmer tool call skip the approval prompt?
---@param tool_name string
---@param args table
---@return boolean
function M.auto_allow(tool_name, args)
  args = args or {}
  local root = M.workspace_root()
  if not root then
    return false
  end
  if tool_name == 'read_file' or tool_name == 'get_diagnostics' then
    return M.path_ok(args.filepath or '', root) and (args.filepath or '') ~= ''
  elseif tool_name == 'grep_search' then
    -- Returns only `path:line` locations (never line text), rooted at the cwd.
    local glob = args.include_pattern
    return glob == nil or glob == '' or (not glob:find '%.%.' and not M.is_sensitive(glob))
  elseif tool_name == 'file_search' then
    return true -- file names only
  elseif tool_name == 'get_changed_files' then
    return M.changed_files_ok(root) -- diffs: ask if a sensitive file changed
  elseif tool_name == 'run_command' then
    return (M.command_ok(args.cmd or '', root))
  end
  return false
end

---Build a `require_approval_before` function for `tool_name`. For MCP
---tools, which are named per server, `tool_name` is a placeholder and the
---decision uses the tool's own name.
---@param tool_name string
---@param original boolean|nil the tool's previous setting, kept for other adapters
---@return fun(tool: table, tools: table): boolean
function M.approval_hook(tool_name, original)
  return function(tool, tools)
    local chat = tools and tools.chat
    local adapter = chat and chat.adapter
    if not adapter or adapter.name ~= M.ADAPTER then
      return original == true
    end
    local trust = require 'config.glimmer.trust'
    local untrusted = trust.is_untrusted(chat)
    -- After external content (see config.glimmer.trust), commands and
    -- network tools always ask, so a hijacked chat cannot act unseen.
    if untrusted and (tool_name == 'run_command' or trust.is_network_tool(tool)) then
      return true
    end
    if trust.WEB_TOOLS[tool_name] or (tool and trust.is_external_tool(tool.name)) then
      return original == true -- web and MCP tools keep their own setting until then
    end
    if M.auto_allow(tool_name, tool and tool.args) then
      return false
    end
    if tool_name == 'run_command' and trust.is_trusted_command(M.workspace_root(), tool and tool.args and tool.args.cmd) then
      return false -- an exact command the user trusted for this project
    end
    -- Outside the safe set: always ask in Glimmer chats, even for tools that
    -- had no approval setting (for example get_diagnostics outside the workspace).
    return true
  end
end

-- Chat buffers whose approval mode this module set for Glimmer.
local glimmer_chats = {}

---Handler for the CodeCompanionChatAdapter event, which fires when a chat is
---created, when its adapter is switched, and (with no adapter) when it closes.
---Approval modes are stored per chat buffer, so without this a chat switched
---to Glimmer would keep the previous adapter's mode; in the global `auto` mode
---file creation and edits would then apply without the diff review. Glimmer
---chats always start in `ask`; switching back restores the global default.
---@param args { data?: { bufnr?: integer, adapter?: { name?: string } } }
function M.on_chat_adapter(args)
  local data = args and args.data or {}
  local bufnr = data.bufnr
  if not bufnr then
    return
  end
  local approvals = require 'codecompanion.interactions.chat.tools.approvals'
  local name = data.adapter and data.adapter.name
  if name == M.ADAPTER then
    if not glimmer_chats[bufnr] then
      approvals:reset(bufnr) -- drop modes and "always" approvals from another adapter
      glimmer_chats[bufnr] = true
    end
    approvals:set_mode(bufnr, { mode = 'ask' })
  elseif glimmer_chats[bufnr] then
    approvals:reset(bufnr) -- back to the global default; drop Glimmer-era approvals
    glimmer_chats[bufnr] = nil
  end
end

---Glimmer-only system prompt addition, from ai/codecompanion/glimmer.md.
---@return string
function M.instructions()
  local path = vim.fn.expand '~/.config/nvim/ai/codecompanion/glimmer.md'
  local ok, lines = pcall(vim.fn.readfile, path)
  return ok and table.concat(lines, '\n') or ''
end

return M
