-- ~/.config/nvim/lua/config/glimmer/nav_lsp.lua
--
-- Language-server navigation for code_nav: server selection, exact
-- identifier resolution, location filtering, queries, and on-demand
-- lua_ls and rust-analyzer start-up in trusted projects. Source access
-- goes through nav_access.

local access = require 'config.glimmer.nav_access'
local rust_structure = require('config.glimmer.nav_structure').rust_structure

local root_dir = access.root_dir
local local_path = access.local_path
local relative = access.relative
local shorten = access.shorten
local number = access.number
local source = access.source
local trusted_rust_roots = access.trusted_rust_roots
local trusted_lua_roots = access.trusted_lua_roots

-----------------------------------------------------------------------
-- Language-server methods
-----------------------------------------------------------------------

local methods = {
  definition = 'textDocument/definition',
  references = 'textDocument/references',
  implementation = 'textDocument/implementation',
  type_definition = 'textDocument/typeDefinition',
  hover = 'textDocument/hover',
  document_symbols = 'textDocument/documentSymbol',
  incoming = 'textDocument/prepareCallHierarchy',
  outgoing = 'textDocument/prepareCallHierarchy',
  workspace = 'workspace/symbol',
}

-----------------------------------------------------------------------
-- Select the best matching language server
-----------------------------------------------------------------------

local function lsp_client(ctx, doc, method)
  local best, score = nil, -1

  for _, c in ipairs(vim.lsp.get_clients()) do
    local root = c.root_dir or (c.config and c.config.root_dir)

    root = root and vim.uv.fs_realpath(root)

    -- StyLua is a formatter, not a semantic server; never select it
    -- for navigation queries even when it is attached.
    if c.name ~= 'stylua' and root and (root == ctx.root or relative(ctx.root, root)) and relative(root, doc.path) and c:supports_method(method, doc.buf) then
      local attached = doc.buf and vim.lsp.buf_is_attached(doc.buf, c.id)

      local rust = doc.rel:match '%.rs$' and (c.name == 'rust_analyzer' or c.name == 'rust-analyzer')

      if attached or rust then
        local rank = #root + (attached and 10000 or 0) + (rust and 20000 or 0)

        if rank > score then
          best, score = c, rank
        end
      end
    end
  end

  return best
end

-----------------------------------------------------------------------
-- Exact identifier resolution
-----------------------------------------------------------------------

local function locate(doc, args, encoding)
  local line = number(args.line)
  local symbol = args.symbol

  if not line or not doc.rows[line] or type(symbol) ~= 'string' or #symbol < 1 or #symbol > 160 then
    return nil, 'Specify a 1-based line and exact identifier.'
  end

  local row = doc.rows[line]
  local from = 1
  local hits = {}

  while true do
    local a, b = row:find(symbol, from, true)

    if not a then
      break
    end

    if (a == 1 or not row:sub(a - 1, a - 1):match '[%w_]') and not row:sub(b + 1, b + 1):match '[%w_]' then
      hits[#hits + 1] = a
    end

    from = b + 1
  end

  if #hits > 1 and not args.occurrence then
    return nil, 'Ambiguous. Supply 1-based occurrence on this line.'
  end

  local index = hits[number(args.occurrence, 1) or 0]

  if not index then
    return nil, 'No exact identifier there. Check the outline or read the line.'
  end

  return {
    line = line - 1,
    character = vim.str_utfindex(row, encoding, index - 1, false),
  }
end

-----------------------------------------------------------------------
-- Filter and normalize language-server locations
-----------------------------------------------------------------------

-- document_symbols filter: a dotted query matches only the exact
-- qualified name; a bare query matches the exact unqualified name
-- or the final qualified component, never a longer name such as
-- 'recorded' or 'recorder'.
local function symbol_matches(name, query)
  if type(name) ~= 'string' or type(query) ~= 'string' or query == '' then
    return false
  end

  if query:find('.', 1, true) then
    return name == query
  end

  if name == query then
    return true
  end

  return name:match '%.([^%.]+)$' == query
end

local function locations(ctx, doc, op, items, args)
  if items.uri or items.targetUri or items.name then
    items = { items }
  end

  local out = {}
  local seen = {}
  local skipped = 0

  local function add(loc, label)
    if type(loc) ~= 'table' then
      return
    end

    local uri = loc.targetUri or loc.uri

    local range = loc.targetSelectionRange or loc.selectionRange or loc.range

    if type(uri) ~= 'string' or not uri:match '^file://' or not range then
      skipped = skipped + 1
      return
    end

    local rel = relative(ctx.root, vim.uri_to_fname(uri))

    if not rel or not ctx.file(rel) then
      skipped = skipped + 1
      return
    end

    -- Deduplicate by location, not by line: distinct hits on the same
    -- line at different columns are different results.
    local key = rel .. ':' .. (range.start.line + 1) .. ':' .. tostring(range.start.character or 0)

    if not seen[key] then
      seen[key] = true
      out[#out + 1] = rel .. ':' .. (range.start.line + 1) .. (label and (' ' .. label) or '')
    end
  end

  local visited = 0
  local truncated = false

  local function walk(list)
    for _, item in ipairs(list) do
      if #out >= 80 or visited >= 2500 then
        truncated = true
        break
      end

      visited = visited + 1

      if op == 'incoming' or op == 'outgoing' then
        local target = op == 'incoming' and item.from or item.to

        if target then
          add(target, target.name)
        end
      elseif op == 'document_symbols' or op == 'workspace' then
        -- Filter before add() so non-matching items never consume the
        -- 80-result allowance; recursion below is unconditional so a
        -- matching child is found under a non-matching parent.
        local keep

        if op == 'workspace' then
          keep = args.exact == false or item.name == args.symbol
        else
          keep = type(args.symbol) ~= 'string' or args.symbol == '' or symbol_matches(item.name, args.symbol)
        end

        if keep then
          add(item.location or {
            uri = vim.uri_from_fname(doc.path),
            range = item.selectionRange or item.range,
          }, item.name)
        end

        if type(item.children) == 'table' then
          walk(item.children)
        end
      else
        add(item, item.name)
      end
    end
  end

  walk(items)

  if #out == 0 then
    out[1] = 'No visible results. Index coverage may be incomplete.'
  end

  if truncated then
    out[#out + 1] = '[result limit reached]'
  end

  if skipped > 0 then
    out[#out + 1] = '[filtered or unresolved locations omitted]'
  end

  return table.concat(out, '\n')
end

-----------------------------------------------------------------------
-- Language-server queries
-----------------------------------------------------------------------

local function query_lsp(ctx, args)
  local op = args.action
  local method = methods[op]

  if not method then
    return 'Unknown LSP action.'
  end

  local doc, why = source(ctx, args.path)

  if not doc then
    return why
  end

  ---------------------------------------------------------------------
  -- Multi-workspace Rust references and implementations
  ---------------------------------------------------------------------

  if doc.rel:match '%.rs$' and (op == 'implementation' or op == 'references') then
    local jobs = {}

    for _, client in ipairs(vim.lsp.get_clients()) do
      local root = client.root_dir and vim.uv.fs_realpath(client.root_dir)

      local rel = root and relative(ctx.root, root)

      if
        (client.name == 'rust_analyzer' or client.name == 'rust-analyzer')
        and (root == ctx.root or (rel and local_path(ctx.root, rel, 'directory')))
        and client:supports_method(method, doc.buf)
      then
        local pos, err = locate(doc, args, client.offset_encoding or 'utf-16')

        if not pos then
          return err
        end

        jobs[#jobs + 1] = {
          client = client,
          pos = pos,
          label = rel or '.',
        }
      end
    end

    if #jobs > 1 then
      local pending = #jobs

      -- Dispatch requests concurrently.
      for _, job in ipairs(jobs) do
        local p = {
          textDocument = {
            uri = vim.uri_from_fname(doc.path),
          },
          position = job.pos,
        }

        if op == 'references' then
          p.context = {
            includeDeclaration = true,
          }
        end

        local function done(err, result)
          if job.status then
            return
          end

          pending = pending - 1

          local hits = type(result) == 'table' and result or {}

          if hits.uri or hits.targetUri then
            hits = { hits }
          end

          job.hits = err and {} or hits
          job.status = err and 'error' or tostring(#job.hits)
        end

        local ok, sent, id = pcall(job.client.request, job.client, method, p, done, doc.buf)

        if ok and sent then
          job.id = id
        else
          done(true)
        end
      end

      -- All clients share a single timeout.
      if pending > 0 then
        vim.wait(3500, function()
          return pending == 0
        end, 10)
      end

      local summary = {}
      local merged = {}
      local longest = 0

      for _, job in ipairs(jobs) do
        if not job.status then
          job.status = 'timeout/interrupted'
          job.hits = {}

          if job.id then
            pcall(job.client.cancel_request, job.client, job.id)
          end
        end

        summary[#summary + 1] = job.label .. '=' .. job.status

        longest = math.max(longest, #job.hits)
      end

      -- Interleave results so an individual workspace cannot consume
      -- the entire result budget before other workspaces contribute.
      for i = 1, longest do
        for _, job in ipairs(jobs) do
          if job.hits[i] then
            merged[#merged + 1] = job.hits[i]
          end
        end

        if #merged >= 2500 then
          break
        end
      end

      return 'rust_analyzer '
        .. op
        .. ' (1-based lines, active roots only, raw counts): '
        .. table.concat(summary, ', ')
        .. '\n'
        .. locations(ctx, doc, op, merged, args)
    end
  end

  ---------------------------------------------------------------------
  -- Single-client navigation
  ---------------------------------------------------------------------

  local c = lsp_client(ctx, doc, method)

  if not c then
    return 'No matching client. Open the source in Neovim and wait for indexing.'
  end

  local function request(m, params)
    local reply = c:request_sync(m, params, 3500, doc.buf)

    if not reply then
      return nil, 'LSP timed out or stopped.'
    end

    if reply.err then
      -- LSP error codes are not retried: -32802 is ServerCancelled
      -- (not ServerNotInitialized, -32002), and blindly retrying a
      -- cancelled request can duplicate or resurrect cancelled work.
      return nil, 'LSP request failed. Check client support and indexing.'
    end

    -- Only an explicit vim.NIL identity, Lua nil, or an empty table
    -- is a server-empty result (null or []). Arbitrary userdata
    -- (e.g. io.stdout) is not vim.NIL and must not be misclassified.
    -- A missing reply or an explicit err above stays distinct from
    -- this error-free empty answer.
    if reply.result == vim.NIL or reply.result == nil or (type(reply.result) == 'table' and next(reply.result) == nil) then
      return nil, 'No LSP result. This does not prove absence.'
    end

    -- Validate the type before callers access table fields.
    if type(reply.result) ~= 'table' then
      return nil, 'Unexpected LSP result. This does not prove absence.'
    end

    return reply.result
  end

  local params = {
    textDocument = {
      uri = vim.uri_from_fname(doc.path),
    },
  }

  if op == 'workspace' then
    if type(args.symbol) ~= 'string' or #args.symbol == 0 or #args.symbol > 160 then
      return 'Supply a symbol to search.'
    end

    params = {
      query = args.symbol,
    }
  elseif op ~= 'document_symbols' then
    params.position, why = locate(doc, args, c.offset_encoding or 'utf-16')

    if not params.position then
      return why
    end

    if op == 'references' then
      params.context = {
        includeDeclaration = true,
      }
    end
  end

  local items, err = request(method, params)

  if not items then
    return err
  end

  if op == 'hover' then
    local lines = vim.lsp.util.convert_input_to_markdown_lines(items.contents or {})

    return shorten(table.concat(lines, '\n'), 3600)
  end

  if op == 'incoming' or op == 'outgoing' then
    if #items ~= 1 then
      return 'Call hierarchy needs an unambiguous symbol.'
    end

    local origin = items[1]

    -- The server may legitimately resolve a use site to a declaration
    -- in another file (trait method, re-export). Use the origin item
    -- as returned; only refuse when it is not a usable item.
    if type(origin) ~= 'table' or type(origin.uri) ~= 'string' or type(origin.range) ~= 'table' then
      return 'Call hierarchy needs an unambiguous symbol.'
    end

    items, err = request('callHierarchy/' .. op .. 'Calls', { item = origin })

    if not items then
      return err
    end
  end

  return c.name .. ' ' .. op .. ' (1-based lines)\n' .. locations(ctx, doc, op, items, args)
end

-----------------------------------------------------------------------
-- On-demand Rust language-server initialization
-----------------------------------------------------------------------

local function ready(ctx, buf)
  for _, c in ipairs(vim.lsp.get_clients { bufnr = buf }) do
    local root = c.root_dir and vim.uv.fs_realpath(c.root_dir)

    if (c.name == 'rust_analyzer' or c.name == 'rust-analyzer') and c.initialized and root and (root == ctx.root or relative(ctx.root, root)) then
      return true
    end
  end

  return false
end

local function lua_ready(ctx, buf, method)
  for _, c in ipairs(vim.lsp.get_clients { bufnr = buf }) do
    if c.name == 'lua_ls' and c.initialized and c:supports_method(method, buf) then
      return true
    end
  end

  return false
end

local function attach_lua(ctx, args)
  local method = methods[args.action]

  -- The resolved absolute path must be canonically inside a trusted
  -- Lua tree and pass the same read-policy, symlink and size checks
  -- as every other read. source() enforces all of them before any
  -- buffer is loaded.
  local doc, why = source(ctx, args.path)

  if not doc then
    return why
  end

  local canonical = vim.uv.fs_realpath(doc.path)

  local trusted = false

  if canonical then
    for root in pairs(trusted_lua_roots) do
      if root ~= '' and (canonical == root or relative(root, canonical)) then
        trusted = true
        break
      end
    end
  end

  if not trusted then
    return 'Lua auto-attach is restricted to trusted Lua trees.'
  end

  -- Reuse an existing buffer or load a hidden buffer. Neovim's
  -- existing FileType configuration starts LuaLS; no visible editor
  -- window is replaced and unsaved contents are preserved.
  local buf = doc.buf or vim.fn.bufadd(doc.path)

  if buf < 1 then
    return 'Could not register Lua buffer.'
  end

  if not doc.buf then
    -- This hidden buffer exists only so lua_ls can attach. With a swap
    -- file present (the file open in another Neovim, or a stale swap),
    -- bufload raised E325 ATTENTION and could leave a loaded but empty
    -- buffer that later reads preferred. Load without the swap check,
    -- then restore the user's 'swapfile' setting for the buffer.
    vim.bo[buf].swapfile = false

    local ok = pcall(vim.fn.bufload, buf)

    pcall(function()
      vim.bo[buf].swapfile = vim.go.swapfile
    end)

    if not ok or not vim.api.nvim_buf_is_loaded(buf) then
      -- Unload rather than delete: the buffer may be one the user had
      -- listed but not loaded.
      pcall(vim.api.nvim_buf_delete, buf, { unload = true })
      return 'Could not load Lua buffer.'
    end
  end

  if vim.bo[buf].filetype ~= 'lua' then
    return 'Expected Lua filetype. Check filetype detection.'
  end

  -- Wait for LuaLS to attach and initialize, with a bounded timeout.
  -- Initialization does not guarantee indexing is complete.
  if not lua_ready(ctx, buf, method) then
    vim.wait(5000, function()
      return not vim.api.nvim_buf_is_loaded(buf) or lua_ready(ctx, buf, method)
    end, 50)
  end

  if root_dir() ~= ctx.root or not vim.api.nvim_buf_is_loaded(buf) then
    return 'Project or buffer changed during startup.'
  end

  if not lua_ready(ctx, buf, method) then
    return 'No initialized lua_ls attached after 5s. Check :checkhealth vim.lsp or retry after startup.'
  end

  -- Re-read the live buffer after initialization.
  doc, why = source(ctx, args.path)

  if not doc then
    return why
  end

  if doc.buf ~= buf then
    return 'Lua buffer changed. Retry.'
  end

  return query_lsp(ctx, args)
end

local function lsp(ctx, args)
  if type(args.path) ~= 'string' or not methods[args.action] then
    return query_lsp(ctx, args)
  end

  if args.path:match '%.lua$' then
    return attach_lua(ctx, args)
  end

  -- Untrusted projects retain the existing behavior.
  -- Never automatically load source buffers outside trusted roots.
  if not trusted_rust_roots[ctx.root] or not args.path:match '%.rs$' then
    return query_lsp(ctx, args)
  end

  -- Apply the existing project and read policy before loading anything.
  local doc, why = source(ctx, args.path)

  if not doc then
    return why
  end

  -- Reuse an existing buffer or load a hidden buffer.
  -- Neovim's normal FileType configuration starts rust-analyzer.
  -- No visible editor window is replaced.
  local buf = doc.buf or vim.fn.bufadd(doc.path)

  if buf < 1 then
    return 'Could not register Rust buffer.'
  end

  if not doc.buf then
    local ok = pcall(vim.fn.bufload, buf)

    if not ok or not vim.api.nvim_buf_is_loaded(buf) then
      return 'Could not load Rust buffer.'
    end
  end

  if vim.bo[buf].filetype ~= 'rust' then
    return 'Expected Rust filetype. Check filetype detection.'
  end

  -- Wait for the configured language server to attach.
  -- Initialization does not guarantee indexing is complete.
  if not ready(ctx, buf) then
    vim.wait(5000, function()
      return not vim.api.nvim_buf_is_loaded(buf) or ready(ctx, buf)
    end, 50)
  end

  if root_dir() ~= ctx.root or not vim.api.nvim_buf_is_loaded(buf) then
    return 'Project or buffer changed during startup.'
  end

  if not ready(ctx, buf) then
    return 'No initialized rust-analyzer attached after 5s. Check :checkhealth vim.lsp or retry after startup.'
  end

  -- Re-read the live buffer after initialization.
  doc, why = source(ctx, args.path)

  if not doc then
    return why
  end

  if doc.buf ~= buf then
    return 'Rust buffer changed. Retry.'
  end

  ---------------------------------------------------------------------
  -- Automatic Tree-sitter recovery for call hierarchy anchors
  --
  -- Preserve valid use-site positions. If the supplied position is
  -- missing or invalid, recover only an unambiguous declaration.
  ---------------------------------------------------------------------

  if
    (args.action == 'incoming' or args.action == 'outgoing')
    and type(args.symbol) == 'string'
    and args.symbol ~= ''
    and not args.occurrence
    and not locate(doc, args, 'utf-16')
  then
    local outline = rust_structure(ctx, {
      path = args.path,
      symbol = args.symbol,
    })

    local lines = {}

    for line in outline:gmatch '\n(%d+)%-' do
      lines[#lines + 1] = line
    end

    if #lines == 0 then
      return 'Invalid call anchor. Check rust_structure.\n' .. outline
    end

    if #lines > 1 then
      return 'Ambiguous declaration. Choose a line from this outline.\n' .. outline
    end

    local fixed = vim.deepcopy(args)

    fixed.line = tonumber(lines[1])

    local pos, err = locate(doc, fixed, 'utf-16')

    if not pos then
      return err
    end

    return ('Tree-sitter selected %s:%d for %s (supplied line %s).\n'):format(doc.rel, fixed.line, fixed.symbol, tostring(args.line)) .. query_lsp(ctx, fixed)
  end

  return query_lsp(ctx, args)
end

return {
  methods = methods,
  lsp_client = lsp_client,
  lsp = lsp,
}
