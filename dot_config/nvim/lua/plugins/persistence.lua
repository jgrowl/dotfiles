-- Saves the open buffers and windows per directory when Neovim exits.
-- Nothing is restored automatically; use the keys below.
return {
  'folke/persistence.nvim',
  event = 'BufReadPre',
  opts = {},
  keys = {
    { '<leader>pr', function() require('persistence').load() end, desc = 'Restore session (this directory)' },
    { '<leader>pl', function() require('persistence').load { last = true } end, desc = 'Restore last session' },
    { '<leader>ps', function() require('persistence').select() end, desc = 'Select a session' },
    { '<leader>pd', function() require('persistence').stop() end, desc = "Don't save this session" },
  },
}
