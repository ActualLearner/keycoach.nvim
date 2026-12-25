local M = {}

local function writable(path, directory)
  local kind = vim.fn.getftype(path)
  if kind ~= "" then
    return kind == (directory and "dir" or "file")
      and vim.fn.filewritable(path) == (directory and 2 or 1)
  end
  local parent = vim.fn.fnamemodify(path, ":h")
  return parent ~= path and writable(parent, true)
end

function M.check()
  vim.health.start("keycoach")
  if vim.fn.has("nvim-0.10") == 1 then
    vim.health.ok("Neovim " .. tostring(vim.version()))
  else
    vim.health.error("Neovim 0.10 or newer is required", "Update Neovim")
  end

  local directory = vim.g.keycoach_data_dir or (vim.fn.stdpath("data") .. "/keycoach")
  if writable(directory, true) then
    vim.health.ok("Data directory is writable: " .. vim.fn.fnamemodify(directory, ":~"))
  else
    vim.health.error(
      "Data directory is not writable: " .. vim.fn.fnamemodify(directory, ":~"),
      "Check permissions under stdpath('data')"
    )
  end

  local plugin = package.loaded.keycoach
  local current = plugin and plugin.inspect()
  local path = current and current.settings.mapping_file
    or (vim.fn.stdpath("config") .. "/lua/keycoach_mappings.lua")
  if path:sub(-4) == ".lua" and writable(path, false) then
    vim.health.ok("Mappings file location is writable: " .. vim.fn.fnamemodify(path, ":~"))
  else
    vim.health.warn(
      "Mappings file is not writable as Lua: " .. vim.fn.fnamemodify(path, ":~"),
      "Pick a writable .lua file in setup()"
    )
  end

  if not current or not current.settings.mapping_file then
    vim.health.info("KeyCoach is not loaded. Tracking starts by default when the plugin loads.")
  elseif current.status.tracking == "tracking" then
    vim.health.ok("Tracking active. Use :KeyCoachPause to pause.")
  elseif current.status.tracking == "paused" then
    vim.health.info("Tracking paused. Use :KeyCoachResume to resume.")
  else
    vim.health.info("Tracking disabled. Use :KeyCoachEnable to turn it on.")
  end
  vim.health.ok("Observations stay on this machine; nothing is ever sent anywhere")
end

return M
