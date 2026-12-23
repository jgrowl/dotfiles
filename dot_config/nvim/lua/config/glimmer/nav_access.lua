-- ~/.config/nvim/lua/config/glimmer/nav_access.lua
--
-- Shared foundation of the Glimmer navigation tools: trusted roots,
-- the Glimmer-only and project-root checks, path containment, the
-- read_file approval policy applied to every source read (context),
-- source loading from buffers or disk, and the output budget.
-- Used by config.glimmer_navigation, nav_source and nav_lsp.

-----------------------------------------------------------------------
-- Trusted projects for automatic language-server initialization
-----------------------------------------------------------------------

-- Opening a Rust buffer can cause rust-analyzer to execute build
-- scripts and procedural macros. Only add trusted project roots here.
--
-- Additional projects can be enabled by adding their absolute paths.
-- Nested Cargo workspaces inside a trusted project are supported.
local trusted_rust_roots = {
  [vim.fn.expand '~/Code/github/sawfan/mnemosyne_rs'] = true,
}

-- LuaLS initialization runs no build scripts, but loading Lua buffers
-- still executes FileType configuration, so Lua auto-attach is
-- limited to this trusted tree. The tree is the chezmoi source's
-- deployed Neovim config; chats may be rooted at the parent chezmoi
-- repository, so containment is checked against this canonical tree
-- rather than ctx.root.
local trusted_lua_roots = {
  [vim.uv.fs_realpath(vim.fn.expand '~/.local/share/chezmoi/dot_config/nvim') or ''] = true,
}

-----------------------------------------------------------------------
-- Glimmer semantic navigation
-----------------------------------------------------------------------

local M = {}

local nav_roots = setmetatable({}, { __mode = 'k' })

function M.allowed_adapter(chat)
  return chat and chat.adapter and chat.adapter.name == 'glimmer'
end

-- Internal alias for the navigation code moved with this module.
local allowed_adapter = M.allowed_adapter

local function root_dir()
  local uv = vim.uv
  local cwd = uv.fs_realpath(vim.fn.getcwd())

  if not cwd or cwd == '/' or cwd == uv.fs_realpath(vim.fn.expand '~') or cwd ~= uv.fs_realpath(uv.cwd()) or cwd ~= uv.fs_realpath(vim.fn.getcwd(-1, -1)) then
    return nil
  end

  return cwd
end

---Canonical project root for navigation (the global cwd), or nil when
---the cwd is too broad (/, home) or window/tab-local directories differ.
M.root = root_dir

---Trusted roots for automatic language-server start, by language.
---@return { rust: string[], lua: string[] }
function M.trusted_roots()
  local out = { rust = {}, lua = {} }

  for path in pairs(trusted_rust_roots) do
    out.rust[#out.rust + 1] = path
  end

  for path in pairs(trusted_lua_roots) do
    if path ~= '' then
      out.lua[#out.lua + 1] = path
    end
  end

  table.sort(out.rust)
  table.sort(out.lua)

  return out
end

local function safe_part(s)
  local p = s:lower()

  return #s > 0
    and not p:match '^%.'
    and not p:find '[%c\\:]'
    and not p:find('secret', 1, true)
    and not p:find('credential', 1, true)
    and not p:find('password', 1, true)
    and not p:find('private_key', 1, true)
    and not p:find('api_key', 1, true)
    and not p:find 'api%-key'
    and not p:match '%.pem$'
    and not p:match '%.key$'
    and not p:match '^id_[er]'
    and p ~= 'target'
    and p ~= 'node_modules'
    and p ~= 'datasets'
    and p ~= 'dist'
end

-- Reject symlinks, including links pointing back inside the project.
local function local_path(root, rel, kind)
  if not root or type(rel) ~= 'string' or #rel > 1024 then
    return
  end

  if rel == '.' and kind == 'directory' then
    return root
  end

  if rel == '' or rel:match '^/' or rel:match '/$' or rel:find('//', 1, true) then
    return
  end

  local path, stat = root

  for part in rel:gmatch '[^/]+' do
    if not safe_part(part) then
      return
    end

    path = path .. '/' .. part
    stat = vim.uv.fs_lstat(path)

    if not stat or stat.type == 'link' then
      return
    end
  end

  if stat and stat.type == kind and vim.uv.fs_realpath(path) == path then
    return path, stat
  end
end

local function relative(root, path)
  if type(path) == 'string' and path:sub(1, #root + 1) == root .. '/' then
    return path:sub(#root + 2)
  end
end

-----------------------------------------------------------------------
-- Navigation access policy
-----------------------------------------------------------------------

local function context(tools)
  local chat = tools and tools.chat

  if not allowed_adapter(chat) then
    return nil, 'Navigation is restricted to Glimmer.'
  end

  local root = root_dir()

  if not root or nav_roots[chat] ~= root then
    return nil, 'Open a new Glimmer chat from the project root with <leader>mg.'
  end

  local policy = require('config.glimmer_tools').approval_hook('read_file', true)

  local ctx = {
    root = root,
  }

  function ctx.file(rel)
    local path, stat = local_path(root, rel, 'file')

    if not path or stat.size > 2 * 1024 * 1024 then
      return
    end

    local args = {
      filepath = path,
      path = path,
      file_path = path,
      file = path,
    }

    local ok, ask = pcall(policy, {
      name = 'read_file',
      args = args,
      opts = {},
    }, tools)

    if ok and ask == false then
      return path
    end
  end

  return ctx
end

-----------------------------------------------------------------------
-- Common utilities
-----------------------------------------------------------------------

-- Shared navigation output budget, applied by execute() and by
-- read_numbered (which truncates on complete line boundaries first).
local NAV_OUTPUT_LIMIT = 13500

local function shorten(s, n)
  if #s <= n then
    return s
  end

  local stop = n + 1

  while stop > 1 and s:byte(stop) >= 128 and s:byte(stop) < 192 do
    stop = stop - 1
  end

  return s:sub(1, stop - 1) .. '\n[truncated]'
end

local function number(n, default)
  n = tonumber(n) or default

  if n and n > 0 and n == math.floor(n) and n < 10000000 then
    return n
  end
end

-- Ordinary reads do not trigger language-server initialization.
-- Prefer live editor contents, including unsaved changes.
local function source(ctx, rel)
  local path = ctx.file(rel)

  if not path then
    return nil, 'Path or read policy refused. Try normal read_file.'
  end

  local rows, buf

  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_name(b) == path then
      if vim.bo[b].buftype ~= '' or vim.api.nvim_buf_get_offset(b, vim.api.nvim_buf_line_count(b)) > 2097152 then
        return nil, 'Non-file or large buffer.'
      end

      local ok, lines = pcall(vim.api.nvim_buf_get_lines, b, 0, -1, false)

      if not ok then
        return nil, 'Could not read buffer.'
      end

      -- An unmodified buffer should match the file. An empty one for a
      -- non-empty file is a failed load (for example an interrupted
      -- swap-file prompt), so read the file instead.
      local stat = vim.uv.fs_stat(path)
      local empty = #lines == 0 or (#lines == 1 and lines[1] == '')

      if not (empty and not vim.bo[b].modified and stat and stat.size > 0) then
        buf = b
        rows = lines
      end

      break
    end
  end

  if not rows then
    local ok, disk_rows = pcall(vim.fn.readfile, path)

    if not ok then
      return nil, 'Could not read file.'
    end

    rows = disk_rows
  end

  return {
    path = path,
    rel = rel,
    rows = rows,
    buf = buf,
  }
end

-- Shared with the other navigation modules.
M.root_dir = root_dir
M.safe_part = safe_part
M.local_path = local_path
M.relative = relative
M.context = context
M.nav_roots = nav_roots
M.NAV_OUTPUT_LIMIT = NAV_OUTPUT_LIMIT
M.shorten = shorten
M.number = number
M.source = source
M.trusted_rust_roots = trusted_rust_roots
M.trusted_lua_roots = trusted_lua_roots

return M
