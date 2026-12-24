-- Disable default macro recording key
vim.keymap.set('n', 'q', '<nop>', { desc = 'Disable accidental macro recording' })

-- Remap macro recording to Q
vim.keymap.set('n', 'Q', 'q', { desc = 'Start macro recording' })

-- lazygit in a floating terminal. Pressing `e` on a file in lazygit closes the
-- float and opens the file here (lazygit's nvim-remote editor preset).
vim.keymap.set('n', '<leader>gg', function()
  if vim.fn.executable 'lazygit' == 0 then
    vim.notify('lazygit is not installed', vim.log.levels.WARN)
    return
  end
  local width = math.floor(vim.o.columns * 0.9)
  local height = math.floor(vim.o.lines * 0.9)
  local buf = vim.api.nvim_create_buf(false, true)
  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'editor',
    width = width,
    height = height,
    col = math.floor((vim.o.columns - width) / 2),
    row = math.floor((vim.o.lines - height) / 2),
    style = 'minimal',
    border = 'rounded',
  })
  -- Start in the current file's directory so lazygit finds its repository.
  local dir = vim.fn.expand '%:p:h'
  vim.fn.jobstart({ 'lazygit' }, {
    term = true,
    cwd = vim.fn.isdirectory(dir) == 1 and dir or nil,
    on_exit = function()
      if vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_close(win, true)
      end
      if vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
    end,
  })
  vim.cmd.startinsert()
end, { desc = '[G]it: lazy[g]it' })
