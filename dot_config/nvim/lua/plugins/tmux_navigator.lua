-- Ctrl+h/j/k/l moves between Neovim windows and, at the edge, on into the
-- neighbouring tmux pane. The tmux half is in ~/.tmux.conf. Outside tmux these
-- keys just move between windows.
return {
  'christoomey/vim-tmux-navigator',
  cmd = { 'TmuxNavigateLeft', 'TmuxNavigateDown', 'TmuxNavigateUp', 'TmuxNavigateRight', 'TmuxNavigatePrevious' },
  keys = {
    { '<C-h>', '<cmd>TmuxNavigateLeft<cr>', desc = 'Move to the left window/pane' },
    { '<C-j>', '<cmd>TmuxNavigateDown<cr>', desc = 'Move to the lower window/pane' },
    { '<C-k>', '<cmd>TmuxNavigateUp<cr>', desc = 'Move to the upper window/pane' },
    { '<C-l>', '<cmd>TmuxNavigateRight<cr>', desc = 'Move to the right window/pane' },
  },
}
