local h = require("tests.harness")

h.describe("checkhealth keycoach", function()
  local function collect()
    local health = vim.health
    local output = {}
    local function record(message)
      table.insert(output, message)
    end
    vim.health = { start = record, ok = record, warn = record, info = record, error = record }
    require("vim.health.keycoach").check()
    vim.health = health
    return table.concat(output, "\n")
  end

  h.it("is discoverable by :checkhealth keycoach", function()
    vim.cmd("checkhealth keycoach")
    local output = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    vim.cmd("bwipeout!")
    h.truthy(output:find("Observations stay on this machine", 1, true), output)
  end)

  h.it("reports live tracking and warns about an existing read-only mappings file", function()
    local path = vim.fn.tempname() .. ".lua"
    vim.fn.writefile({}, path)
    vim.fn.setfperm(path, "r--r--r--")
    local keycoach = require("keycoach")
    keycoach.setup({ data_dir = vim.fn.tempname(), mapping_file = path })
    keycoach.pause()
    local joined = collect()
    vim.fn.setfperm(path, "rw-------")
    h.truthy(joined:find("paused", 1, true), joined)
    h.truthy(joined:find("not writable", 1, true), joined)
    h.truthy(joined:find(vim.fn.fnamemodify(path, ":~"), 1, true), joined)
  end)

  h.it("reports a writable data directory and tracking status after setup", function()
    local root = vim.fn.tempname() .. "/keycoach-health"
    vim.fn.mkdir(root, "p")
    local keycoach = require("keycoach")
    keycoach.setup({ data_dir = root })
    local joined = collect()
    keycoach.pause()
    h.truthy(joined:find("Data directory is writable", 1, true))
    h.truthy(joined:find(vim.fn.fnamemodify(root, ":~"), 1, true))
    h.truthy(joined:find("Tracking active", 1, true))

    vim.g.keycoach_data_dir = nil
  end)

  h.it("flags an unwritable data directory as an error", function()
    vim.g.keycoach_data_dir = "/proc/keycoach-cannot-exist"

    h.truthy(collect():find("Data directory is not writable", 1, true))

    vim.g.keycoach_data_dir = nil
  end)

  h.it("stays informative before first setup", function()
    local root = vim.fn.tempname() .. "/keycoach-health-empty"
    vim.fn.mkdir(root, "p")
    vim.g.keycoach_data_dir = root

    package.loaded.keycoach = nil
    h.truthy(collect():find("Tracking starts by default", 1, true))

    vim.g.keycoach_data_dir = nil
  end)
end)
