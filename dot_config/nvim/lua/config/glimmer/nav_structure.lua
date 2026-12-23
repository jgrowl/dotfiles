-- ~/.config/nvim/lua/config/glimmer/nav_structure.lua
--
-- rust_structure: Tree-sitter outlines and bodies of Rust items with
-- 1-based line spans, without a language server. Used by the
-- rust_structure tool, code_nav and the navigation check.

local access = require 'config.glimmer.nav_access'

local shorten = access.shorten
local number = access.number
local source = access.source

-----------------------------------------------------------------------
-- Tree-sitter Rust navigation
-----------------------------------------------------------------------

local rust_items = {
  function_item = true,
  function_signature_item = true,
  struct_item = true,
  enum_item = true,
  trait_item = true,
  impl_item = true,
  type_item = true,
  mod_item = true,
  const_item = true,
  static_item = true,
  macro_definition = true,
  union_item = true,
  associated_type = true,
}

local function rust_structure(ctx, args)
  local doc, why = source(ctx, args.path)

  if not doc then
    return why
  end

  if not doc.rel:match '%.rs$' then
    return 'Use code_nav document_symbols for other languages.'
  end

  local text = table.concat(doc.rows, '\n')

  local ok, parser = pcall(vim.treesitter.get_string_parser, text, 'rust')

  if not ok or not parser then
    return 'Rust Tree-sitter parser unavailable.'
  end

  local trees = parser:parse()

  if not trees or not trees[1] then
    return 'Rust parse incomplete.'
  end

  local out = {}
  local count = 0
  local start = number(args.start, 1) or 1
  local target_line = number(args.line)

  local function visit(node)
    if #out >= 81 then
      return
    end

    local kind = node:type()

    if rust_items[kind] then
      local id = node:field('name')[1]

      if kind == 'impl_item' then
        id = node:field('type')[1]
      end

      local name = id and vim.treesitter.get_node_text(id, text) or ''

      local first, _, last, col = node:range()

      first = first + 1
      last = last + (col > 0 and 1 or 0)

      if (not args.symbol or args.symbol == '' or args.symbol == name) and (not target_line or first == target_line) then
        count = count + 1

        if count >= start then
          out[#out + 1] = ('%d-%d %s %s'):format(first, last, kind, shorten(name, 140))

          if args.body == true and args.symbol == name and name ~= '' then
            out[#out] = out[#out] .. '\n' .. shorten(vim.treesitter.get_node_text(node, text), 7000)
          end
        end
      end

      if kind ~= 'impl_item' and kind ~= 'trait_item' and kind ~= 'mod_item' then
        return
      end
    end

    for child in node:iter_children() do
      if #out >= 81 then
        break
      end

      if child:named() then
        visit(child)
      end
    end
  end

  visit(trees[1]:root())

  if #out == 81 then
    out[81] = 'More results. Next start=' .. (start + 80)
  end

  if #out == 0 then
    return 'No matching Rust items in this page.'
  end

  return doc.rel .. ' (1-based lines)\n' .. table.concat(out, '\n')
end

return {
  rust_structure = rust_structure,
}
