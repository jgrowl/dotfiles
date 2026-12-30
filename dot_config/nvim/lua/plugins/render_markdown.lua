-- Render headings, lists, code blocks, tables and checkboxes in Markdown files.
-- Insert mode and the cursor line show the raw text. Only real Markdown files:
-- CodeCompanion chat buffers are left alone. Toggle with :RenderMarkdown toggle.
return {
  'MeanderingProgrammer/render-markdown.nvim',
  ft = 'markdown',
  dependencies = { 'nvim-treesitter/nvim-treesitter', 'nvim-tree/nvim-web-devicons' },
  opts = {
    file_types = { 'markdown' },
    latex = { enabled = false }, -- needs a LaTeX parser and converter; not used
  },
  keys = {
    { '<leader>tm', '<cmd>RenderMarkdown toggle<cr>', ft = 'markdown', desc = '[T]oggle [M]arkdown rendering' },
  },
}
