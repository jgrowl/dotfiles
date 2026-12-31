-- dev-podman: loader for Neovim instances started inside the container
-- without the launcher (for example from `dev shell`). The logic lives in the
-- read-only image; `dev` itself loads it with --cmd before init.lua (and
-- only then can LLM credentials be supplied). Installed by the entrypoint
-- into stdpath("data")/site/plugin, which lazy.nvim keeps on 'runtimepath'.

if vim.env.DEVPOD_PROJECT == nil or vim.g.devpod_overlay then
  return
end

local ok, devpod = pcall(dofile, '/opt/dev-podman/lua/devpod.lua')
if ok then
  devpod.setup {}
  -- VimEnter has not fired yet when plugins load, so the overlay's own
  -- VimEnter handler still runs.
end
