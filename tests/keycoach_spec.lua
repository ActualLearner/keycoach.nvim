local h = require("tests.harness")

local function temporary_path(name)
  local root = vim.fn.tempname()
  vim.fn.mkdir(root, "p")
  return root .. "/" .. name
end

local function read_file(path)
  local file = assert(io.open(path, "rb"))
  local contents = assert(file:read("*a"))
  assert(file:close())
  return contents
end

local function empty_inventory()
  return {
    snapshot = function()
      return {
        revision = "inventory-1",
        complete = true,
        conventions = {
          leader = "<leader>",
          localleader = "<localleader>",
          prefixes = {},
        },
        mappings = {},
      }
    end,
  }
end

local function stub_collector()
  local captured = {}
  return {
    captured = captured,
    start = function(options)
      captured.session = options.session
      captured.emit = options.emit
      captured.now_ms = options.now_ms
      captured.resolve_mapping = options.resolve_mapping
      return {
        stop = function()
          captured.stopped = true
        end,
      }
    end,
  }
end

local function observations_for(action_id, count)
  local observations = {}
  for ordinal = 1, count or 10 do
    local session = math.floor((ordinal - 1) / 4) + 1
    observations[ordinal] = {
      id = string.format("%d:%d", session, ordinal),
      session = session,
      ordinal = ordinal,
      at_ms = ordinal * 100,
      kind = "action",
      action_id = action_id,
      mode = "n",
      source = "command",
      bindable = true,
      cost = 5,
      context = {
        filetype = "lua",
        buffer_kind = "file",
        plugin_context = "none",
      },
    }
  end
  return observations
end

local function mapping_sequence(action_id)
  local observations = observations_for("command:write", 12)
  for index = 1, #observations, 2 do
    local observation = observations[index]
    observation.source = "mapping"
    observation.action_id = action_id
    observation.lhs = "gx"
  end
  return observations
end

local function conflict_after_snapshot_inventory()
  local taken = false
  return {
    take = function()
      taken = true
    end,
    snapshot = function()
      if taken then
        return {
          revision = "inventory-2",
          complete = true,
          conventions = {
            leader = "<leader>",
            localleader = "<localleader>",
            prefixes = {},
          },
          mappings = {
            {
              mode = "n",
              lhs = "<leader>e",
              action_id = "command:Other",
              desc = "taken",
              buffer = false,
            },
          },
        }
      end
      return {
        revision = "inventory-1",
        complete = true,
        conventions = {
          leader = "<leader>",
          localleader = "<localleader>",
          prefixes = {},
        },
        mappings = {},
      }
    end,
  }
end

h.describe("KeyCoach public interface", function()
  h.it("carries described mapping evidence and feedback forward from v1.0.2", function()
    local engine = require("keycoach.engine")
    local root = temporary_path("")
    local cycle = {
      now_ms = 2000,
      inventory = empty_inventory().snapshot(),
      observations = mapping_sequence("mapping:find_files"),
      feedback = {},
    }
    local old = assert(engine.advance(nil, cycle))
    local pattern = old.recommendations[1].pattern_id
    cycle.observations = {}
    cycle.feedback = {
      { id = "ack", kind = "accepted", lhs = "gx", pattern_id = pattern, at_ms = 2000 },
      { id = "later", kind = "snoozed", pattern_id = pattern, at_ms = 2000 },
      { id = "hide", kind = "excluded", pattern_id = pattern, at_ms = 2000 },
    }
    local saved = assert(engine.advance(old.checkpoint, cycle)).checkpoint
    assert(require("keycoach.store").save(root .. "checkpoint.json", saved))
    vim.keymap.set("n", "gx", function() end, { desc = "Find files" })
    local collector = stub_collector()
    local keycoach = require("keycoach").setup({
      data_dir = root,
      collector = collector,
      now_ms = function()
        return 3000
      end,
    })
    local action = collector.captured.resolve_mapping("gx", { mode = "n" }).action_id
    vim.keymap.del("n", "gx")
    local checkpoint = keycoach.inspect().checkpoint
    cycle.observations = mapping_sequence(action)
    cycle.feedback = {}
    local current = assert(engine.advance(nil, cycle)).recommendations[1].pattern_id
    h.truthy(checkpoint.suppressions[current] and checkpoint.suppressions[current].excluded)
    h.eq(6, checkpoint.suppressions[current].snooze_evidence)
    h.eq("gx", checkpoint.accepted[current].lhs)
    h.eq(action, checkpoint.details[1].action_id)
    keycoach.data_export(root .. "export.json")
    h.falsy(read_file(root .. "export.json"):find("find_files", 1, true))
    h.eq(0, #assert(keycoach.flush()).recommendations)
    h.falsy(read_file(root .. "checkpoint.json"):find("find_files", 1, true))
  end)

  h.it("leaves corrupt aggregates untouched during mapping migration", function()
    local path = temporary_path("broken.json")
    local cycle =
      { now_ms = 2000, observations = {}, inventory = empty_inventory().snapshot(), feedback = {} }
    local checkpoint = assert(require("keycoach.engine").advance(nil, cycle)).checkpoint
    checkpoint.actions.broken = false
    assert(require("keycoach.store").save(path, checkpoint))
    local original = read_file(path)
    local keycoach = require("keycoach").setup({ state_path = path, collector = stub_collector() })
    local _, problem = keycoach.flush()
    h.eq("invalid_checkpoint", problem.code)
    h.eq(original, read_file(path))
  end)

  h.it("names described mappings on dashboard cards and in the weekly report", function()
    local collector = stub_collector()
    vim.keymap.set("n", "gx", function() end, { desc = "Find files" })
    local keycoach = require("keycoach").setup({
      data_dir = temporary_path("ui"),
      collector = collector,
      now_ms = function()
        return 3000
      end,
    })
    local action = collector.captured.resolve_mapping("gx", { mode = "n" }).action_id
    for _, observation in ipairs(mapping_sequence(action)) do
      collector.captured.emit(observation)
    end
    local function text(window)
      local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(window), 0, -1, false)
      vim.api.nvim_win_close(window, true)
      return table.concat(lines, "\n")
    end
    local dashboard = text(keycoach.open())
    local report = text(keycoach.report())
    vim.keymap.del("n", "gx")
    for _, output in ipairs({ dashboard, report }) do
      h.matches("Find files", output)
      h.falsy(output:find("opaque_", 1, true))
    end
  end)

  h.it("names broken mappings, confirms enable and shows the undone line", function()
    local path = temporary_path("mappings.lua")
    local line =
      'vim.keymap.set("n", "gx", "<Cmd>redraw<CR>", { desc = "KeyCoach: command:redraw" })'
    vim.fn.writefile({ 'error("mapping setup failed")' }, path)
    local notify, messages = vim.notify, {}
    vim.notify = function(message)
      table.insert(messages, message)
    end
    require("keycoach").setup({
      enabled = false,
      data_dir = temporary_path("messages"),
      mapping_file = path,
      collector = stub_collector(),
    })
    vim.cmd("KeyCoachEnable")
    vim.fn.writefile({ line }, path)
    vim.cmd("KeyCoachUndo")
    vim.cmd("KeyCoachUndo")
    vim.notify = notify
    h.truthy(messages[1]:find(vim.fn.fnamemodify(path, ":~"), 1, true))
    h.matches("mapping setup failed", messages[1])
    h.eq("KC on", messages[2])
    h.truthy(messages[3]:find(line, 1, true))
    h.matches("no KeyCoach mapping found", messages[4])
  end)

  h.it("confirms the append destination and explains invalid Lua in the dashboard", function()
    local path, collector = temporary_path("broken.lua"), stub_collector()
    local keycoach = require("keycoach").setup({
      data_dir = temporary_path("dashboard"),
      mapping_file = path,
      collector = collector,
      inventory = empty_inventory(),
    })
    for _, observation in ipairs(observations_for("command:Example")) do
      collector.captured.emit(observation)
    end
    local window = keycoach.open()
    vim.fn.writefile({ "local =" }, path)
    local notify, confirm = vim.notify, vim.fn.confirm
    local warning, prompt
    vim.notify = function(message)
      warning = message
    end
    vim.fn.confirm = function(message)
      prompt = message
      return 1
    end
    vim.fn.maparg("<CR>", "n", false, true).callback()
    vim.notify, vim.fn.confirm = notify, confirm
    vim.api.nvim_win_close(window, true)
    h.truthy(prompt:find(vim.fn.fnamemodify(path, ":~"), 1, true), prompt)
    h.matches("Lua", warning)
    h.falsy(warning:find("invalid_lua", 1, true))
  end)

  h.it("activates a new mapping without replaying hand-written configuration", function()
    package.loaded.keycoach = nil
    local keycoach = require("keycoach")
    local root = temporary_path("")
    local path = root .. "mappings.lua"
    vim.fn.writefile({ '{"consent":true}' }, root .. "settings.json")
    vim.fn.writefile({ "vim.g.keycoach_runs = vim.g.keycoach_runs + 1" }, path)
    vim.g.keycoach_runs = 0
    local collector = stub_collector()
    keycoach.setup({ data_dir = root, mapping_file = path, collector = collector })
    for _, observation in ipairs(observations_for("command:Example")) do
      collector.captured.emit(observation)
    end
    local card = assert(keycoach.flush()).recommendations[1]
    assert(keycoach.apply(card, { confirmed = true }))
    h.truthy(vim.fn.maparg(card.mapping.lhs, "n") ~= "")
    vim.keymap.del("n", card.mapping.lhs)
    h.eq(1, vim.g.keycoach_runs)
    vim.g.keycoach_runs = nil
  end)

  h.it("leaves incompatible checkpoints untouched until explicitly cleared", function()
    package.loaded.keycoach = nil
    local keycoach = require("keycoach")
    local path = temporary_path("old.json")
    local old = '{"version":0,"last_session":"old"}'
    vim.fn.writefile({ old }, path)
    keycoach.setup({ state_path = path, collector = stub_collector() })
    local _, problem = keycoach.flush()
    h.eq("invalid_checkpoint", problem.code)
    h.eq(old .. "\n", read_file(path))
    h.truthy(keycoach.clear({ confirmed = true }))
    h.truthy(keycoach.flush())
  end)

  h.it("closes the inspector without closing the editing window", function()
    package.loaded["keycoach"] = nil
    local keycoach = require("keycoach")
    keycoach.setup({ enabled = false, data_dir = temporary_path("inspect") })
    local original = vim.api.nvim_get_current_buf()
    local window = vim.api.nvim_get_current_win()
    keycoach.data_inspect()
    local scratch = vim.api.nvim_get_current_buf()
    vim.fn.maparg("q", "n", false, true).callback()
    h.eq(window, vim.api.nvim_get_current_win())
    h.eq(original, vim.api.nvim_get_current_buf())
    h.falsy(vim.api.nvim_buf_is_valid(scratch))
  end)

  h.it("does not truncate the export destination before the first checkpoint", function()
    package.loaded["keycoach"] = nil
    local keycoach = require("keycoach")
    keycoach.setup({ enabled = false, data_dir = temporary_path("empty") })
    local destination = temporary_path("existing.json")
    vim.fn.writefile({ "{}" }, destination)
    keycoach.data_export(destination)
    h.eq("{}\n", read_file(destination))
  end)

  h.it("fits a resized dashboard and ignores refresh after close", function()
    local columns, lines = vim.o.columns, vim.o.lines
    local model = {}
    local window = require("keycoach.dashboard").open(model)
    local buffer = vim.api.nvim_win_get_buf(window)
    vim.o.columns, vim.o.lines = 24, 9
    vim.api.nvim_exec_autocmds("VimResized", {})
    local config = vim.api.nvim_win_get_config(window)
    vim.api.nvim_win_close(window, true)
    vim.o.columns, vim.o.lines = columns, lines
    h.truthy(config.width + 2 <= 24 and config.height + 2 <= 9 - vim.o.cmdheight)
    h.falsy(vim.api.nvim_buf_is_valid(buffer))
    model.render()
  end)

  h.it("keeps explicit opt-out across reconfiguration and plugin startup", function()
    package.loaded["keycoach"] = nil
    local keycoach = require("keycoach")
    local collector = stub_collector()
    local root = temporary_path("setup")
    keycoach.setup({ data_dir = root, collector = collector })
    keycoach.setup({ data_dir = root, enabled = false })
    dofile("plugin/keycoach.lua")
    h.eq("disabled", keycoach.status().tracking)
    h.truthy(collector.captured.stopped)
  end)

  h.it("keeps both sides of an unflushed pause and the first key after idle", function()
    package.loaded["keycoach"] = nil
    local keycoach = require("keycoach")
    local current = 1000
    local hooks = h.fake_hooks()
    keycoach.setup({
      data_dir = temporary_path("sessions"),
      inventory = empty_inventory(),
      collector = {
        start = function(options)
          return require("keycoach.nvim.collector").start(options, hooks)
        end,
      },
      now_ms = function()
        return current
      end,
    })
    hooks.key_callback("j", "j")
    keycoach.pause()
    keycoach.resume()
    hooks.key_callback("k", "k")
    current = current + 31 * 60000
    hooks.key_callback("w", "w")
    hooks.key_callback("e", "e")
    local transition, problem = keycoach.flush()
    h.eq(nil, problem)
    local details = transition.checkpoint.details
    h.eq(4, #details)
    h.truthy(details[3].session > details[2].session)
    h.eq(details[3].session, details[4].session)
    assert(keycoach.clear({ confirmed = true }))
    hooks.key_callback("w", "w")
    current = current + 31 * 60000
    hooks.key_callback("e", "e")
    local fresh = assert(keycoach.flush()).checkpoint.details
    h.truthy(fresh[2].session > fresh[1].session)
  end)

  h.it("retries pending evidence after a failed checkpoint write", function()
    package.loaded["keycoach"] = nil
    local keycoach = require("keycoach")
    local collector = stub_collector()
    keycoach.setup({
      data_dir = temporary_path("retry"),
      collector = collector,
      now_ms = function()
        return 1000
      end,
    })
    collector.captured.emit(observations_for("command:Example")[1])
    local store = require("keycoach.store")
    local save = store.save
    store.save = function()
      return nil, { code = "write_failed" }
    end
    local _, problem = keycoach.flush()
    store.save = save
    h.eq("write_failed", problem.code)
    h.eq(1, keycoach.status().pending_count)
    h.eq(1, #keycoach.flush().checkpoint.details)
  end)

  h.it("does not replace truncated data or enable tracking with unreadable settings", function()
    package.loaded["keycoach"] = nil
    local keycoach = require("keycoach")
    local root = temporary_path("")
    local checkpoint = root .. "checkpoint.json"
    vim.fn.writefile({ '{"version":' }, checkpoint)
    keycoach.setup({ data_dir = root, collector = stub_collector() })
    keycoach.flush(true)
    h.eq('{"version":\n', read_file(checkpoint))
    vim.fn.writefile({ '{"consent":' }, root .. "settings.json")
    keycoach.setup({ data_dir = root, collector = stub_collector() })
    h.eq("disabled", keycoach.status().tracking)
    h.eq('{"consent":\n', read_file(root .. "settings.json"))
  end)

  h.it("preserves interleaved writers with colliding sessions and different clocks", function()
    local root = temporary_path("shared")
    local function instance(now)
      package.loaded["keycoach"] = nil
      local keycoach = require("keycoach")
      local collector = stub_collector()
      keycoach.setup({
        data_dir = root,
        collector = collector,
        inventory = empty_inventory(),
        now_ms = function()
          return now
        end,
      })
      collector.captured.emit(observations_for("command:Example")[1])
      return keycoach
    end
    local first, second = instance(3000), instance(2000)
    assert(first.flush())
    assert(second.flush())
    local merged = assert(first.flush(true)).checkpoint
    h.eq(2, #merged.details)
    h.eq(2, merged.last_session)
    h.eq(3000, merged.last_now_ms)
    assert(second.clear({ confirmed = true }))
    h.eq({}, first.flush(true).checkpoint.details)
  end)

  h.it("undo without an lhs retires the matching acceptance", function()
    package.loaded["keycoach"] = nil
    local keycoach = require("keycoach")
    local collector = stub_collector()
    keycoach.setup({
      data_dir = temporary_path("data"),
      mapping_file = temporary_path("mappings.lua"),
      inventory = empty_inventory(),
      collector = collector,
    })
    for _, observation in ipairs(observations_for("command:Example")) do
      collector.captured.emit(observation)
    end
    local card = keycoach.flush().recommendations[1]
    assert(keycoach.apply(card, { confirmed = true }))
    assert(keycoach.undo())
    vim.keymap.del("n", card.mapping.lhs)
    local checkpoint = keycoach.inspect().checkpoint
    h.eq(nil, checkpoint.accepted[card.pattern_id])
    h.truthy(checkpoint.suppressions[card.pattern_id].rejected_keys[card.mapping.lhs])
  end)

  h.it("reports disabled tracking when setup opts out", function()
    package.loaded["keycoach"] = nil

    local keycoach = require("keycoach")
    keycoach.setup({ enabled = false })

    h.eq({ tracking = "disabled", ready_count = 0, pending_count = 0 }, keycoach.status())
    h.eq("KC off", keycoach.statusline())
  end)

  h.it("pauses and resumes an enabled tracker", function()
    package.loaded["keycoach"] = nil

    local keycoach = require("keycoach")
    keycoach.setup({ enabled = true, collector = stub_collector() })

    h.eq(true, keycoach.pause())
    h.eq({ tracking = "paused", ready_count = 0, pending_count = 0 }, keycoach.status())
    h.eq("KC paused", keycoach.statusline())

    h.eq(true, keycoach.resume())
    h.eq({ tracking = "tracking", ready_count = 0, pending_count = 0 }, keycoach.status())
    h.eq("KC on", keycoach.statusline())
  end)

  h.it("resolves a mapping whose leader contains a percent sign", function()
    package.loaded["keycoach"] = nil

    local collector = stub_collector()
    local keycoach = require("keycoach")
    vim.g.mapleader = "%"
    keycoach.setup({
      enabled = true,
      inventory = {
        snapshot = function()
          return {
            revision = "inventory-1",
            complete = true,
            conventions = {
              leader = "<leader>",
              localleader = "<localleader>",
              prefixes = {},
            },
            mappings = {
              {
                mode = "n",
                lhs = "<leader>e",
                action_id = "command:Example",
                desc = "example",
                buffer = false,
              },
            },
          }
        end,
      },
      collector = collector,
      now_ms = function()
        return 2000
      end,
    })
    local resolved = collector.captured.resolve_mapping("<leader>e", { mode = "n" })
    vim.g.mapleader = nil

    h.truthy(resolved)
    h.eq(true, resolved.bindable)
  end)

  h.it("warns at setup when the mappings file cannot work", function()
    package.loaded["keycoach"] = nil
    local notifications = {}
    local real_notify = vim.notify
    vim.notify = function(msg, level, opts)
      table.insert(notifications, { message = tostring(msg), level = level })
      return real_notify(msg, level, opts)
    end

    require("keycoach").setup({ enabled = false, mapping_file = "/tmp" })
    vim.notify = real_notify

    local warned = false
    for _, notification in ipairs(notifications) do
      if
        notification.level == vim.log.levels.WARN
        and notification.message:find("/tmp", 1, true)
        and notification.message:find(".lua", 1, true)
        and notification.message:find("Applying recommendations will fail", 1, true)
      then
        warned = true
      end
    end
    h.truthy(warned, "a warning naming the unusable mappings file is shown")
  end)

  h.it("stays quiet at setup when the mappings file is usable", function()
    package.loaded["keycoach"] = nil
    local notifications = {}
    local real_notify = vim.notify
    vim.notify = function(msg, level, opts)
      table.insert(notifications, { message = tostring(msg), level = level })
      return real_notify(msg, level, opts)
    end

    local good = temporary_path("validation-ok") .. "/mappings.lua"
    require("keycoach").setup({ enabled = false, mapping_file = good })
    vim.notify = real_notify

    for _, notification in ipairs(notifications) do
      if notification.level == vim.log.levels.WARN then
        h.falsy(notification.message:find("mappings file", 1, true))
      end
    end
  end)

  h.it("registers its user commands during setup", function()
    package.loaded["keycoach"] = nil

    require("keycoach").setup({ enabled = false })
    local commands = vim.api.nvim_get_commands({ builtin = false })

    for _, name in ipairs({
      "KeyCoach",
      "KeyCoachClear",
      "KeyCoachEnable",
      "KeyCoachMappings",
      "KeyCoachPause",
      "KeyCoachResume",
      "KeyCoachStatus",
      "KeyCoachUndo",
      "KeyCoachReport",
      "KeyCoachData",
    }) do
      h.truthy(commands[name], "missing user command " .. name)
    end
  end)

  h.it("opens a quiet dashboard when there are no recommendations", function()
    package.loaded["keycoach"] = nil

    local keycoach = require("keycoach")
    keycoach.setup({ enabled = true })
    local window = keycoach.open()

    h.truthy(vim.api.nvim_win_is_valid(window))
    local buffer = vim.api.nvim_win_get_buf(window)
    local lines = vim.api.nvim_buf_get_lines(buffer, 0, -1, false)
    h.eq("KeyCoach", lines[1])
    h.eq("Tracking active", lines[3])
    h.eq("No recommendations yet", lines[5])

    vim.api.nvim_win_close(window, true)
  end)

  h.it("buffers live observations and exposes them as pending", function()
    package.loaded["keycoach"] = nil

    local state_path = temporary_path("pending/state.json")
    local collector = stub_collector()
    local keycoach = require("keycoach")
    keycoach.setup({
      enabled = true,
      state_path = state_path,
      inventory = empty_inventory(),
      collector = collector,
      now_ms = function()
        return 2000
      end,
    })

    collector.captured.emit(observations_for("command:Example")[1])
    collector.captured.emit(observations_for("command:Example")[2])

    h.eq(2, keycoach.status().pending_count)
    h.eq("KC on", keycoach.statusline())
  end)

  h.it("flushes recorded observations and reloads the durable checkpoint", function()
    package.loaded["keycoach"] = nil
    local state_path = temporary_path("flush/state.json")
    local collector = stub_collector()

    local keycoach = require("keycoach")
    keycoach.setup({
      enabled = true,
      state_path = state_path,
      inventory = empty_inventory(),
      collector = collector,
      now_ms = function()
        return 2000
      end,
    })
    collector.captured.emit({
      id = "1:1",
      session = 1,
      ordinal = 1,
      at_ms = 1000,
      kind = "action",
      action_id = "workspace.find_files",
      mode = "n",
      source = "command",
      bindable = true,
      cost = 5,
      context = { filetype = "lua", buffer_kind = "file", plugin_context = "none" },
    })
    local transition, problem = keycoach.flush()

    h.eq(nil, problem)
    h.eq(1, transition.checkpoint.actions["n|workspace.find_files|lua|file|none"].occurrences)
    h.eq(0, keycoach.status().pending_count)

    package.loaded["keycoach"] = nil
    keycoach = require("keycoach")
    keycoach.setup({
      enabled = false,
      state_path = state_path,
      inventory = empty_inventory(),
    })
    h.eq(
      1,
      keycoach.inspect().checkpoint.actions["n|workspace.find_files|lua|file|none"].occurrences
    )
  end)

  h.it("appends an accepted mapping candidate and retires it on the next cycle", function()
    package.loaded["keycoach"] = nil

    local state_path = temporary_path("apply/state.json")
    local mapping_file = temporary_path("apply/mappings.lua")
    local collector = stub_collector()
    local keycoach = require("keycoach")
    keycoach.setup({
      enabled = true,
      state_path = state_path,
      mapping_file = mapping_file,
      inventory = empty_inventory(),
      collector = collector,
      now_ms = function()
        return 2000
      end,
    })

    for _, observation in ipairs(observations_for("command:Example")) do
      collector.captured.emit(observation)
    end

    local transition, flush_problem = keycoach.flush()
    h.eq(nil, flush_problem)
    h.eq(1, #transition.recommendations)
    h.eq("mapping_candidate", transition.recommendations[1].kind)
    h.eq("KC 1", keycoach.statusline())

    local window = keycoach.open()
    local dashboard_lines =
      vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(window), 0, -1, false)
    local rendered = table.concat(dashboard_lines, "\n")
    h.truthy(rendered:find("Add mapping", 1, true), "dashboard should list the recommendation")
    h.truthy(rendered:find(transition.recommendations[1].mapping.lhs, 1, true))
    vim.api.nvim_win_close(window, true)

    local recommendation = transition.recommendations[1]
    local result, apply_problem = keycoach.apply(recommendation, { confirmed = true })

    h.eq(nil, apply_problem)
    h.eq(true, result.applied)
    local appended = read_file(mapping_file)
    h.truthy(appended:find("vim.keymap.set(", 1, true))
    h.truthy(appended:find(recommendation.mapping.lhs, 1, true))
    h.truthy(appended:find("<Cmd>Example<CR>", 1, true))

    local after_apply, after_problem = keycoach.flush(true)
    h.eq(nil, after_problem)
    h.eq(0, #after_apply.recommendations)
    h.eq("KC on", keycoach.statusline())

    pcall(vim.keymap.del, "n", recommendation.mapping.lhs)
  end)

  h.it("records a rejected key when an applied mapping is undone", function()
    package.loaded["keycoach"] = nil

    local state_path = temporary_path("undo-feedback/state.json")
    local mapping_file = temporary_path("undo-feedback/mappings.lua")
    local collector = stub_collector()
    local keycoach = require("keycoach")
    keycoach.setup({
      enabled = true,
      state_path = state_path,
      mapping_file = mapping_file,
      inventory = empty_inventory(),
      collector = collector,
      now_ms = function()
        return 2000
      end,
    })

    for _, observation in ipairs(observations_for("command:Example")) do
      collector.captured.emit(observation)
    end
    local transition, flush_problem = keycoach.flush()
    h.eq(nil, flush_problem)
    local recommendation = transition.recommendations[1]
    local result, apply_problem = keycoach.apply(recommendation, { confirmed = true })
    h.eq(nil, apply_problem)

    local undone, undo_problem = keycoach.undo(recommendation.mapping.lhs)
    h.eq(nil, undo_problem)
    h.truthy(undone.commented:find("keycoach undone", 1, true))

    local after, after_problem = keycoach.flush(true)
    h.eq(nil, after_problem)
    h.eq(1, #after.recommendations)
    h.falsy(
      after.recommendations[1].mapping.lhs == recommendation.mapping.lhs,
      "the undone key must not be re-proposed"
    )

    pcall(vim.keymap.del, "n", recommendation.mapping.lhs)
  end)

  h.it("regenerates a mapping candidate when its key is taken at apply time", function()
    package.loaded["keycoach"] = nil

    local state_path = temporary_path("regenerate/state.json")
    local mapping_file = temporary_path("regenerate/mappings.lua")
    local collector = stub_collector()
    local inventory = conflict_after_snapshot_inventory()
    local keycoach = require("keycoach")
    keycoach.setup({
      enabled = true,
      state_path = state_path,
      mapping_file = mapping_file,
      inventory = inventory,
      collector = collector,
      now_ms = function()
        return 2000
      end,
    })

    for _, observation in ipairs(observations_for("command:Example")) do
      collector.captured.emit(observation)
    end
    local transition, flush_problem = keycoach.flush()
    h.eq(nil, flush_problem)
    h.eq("<leader>e", transition.recommendations[1].mapping.lhs)

    inventory.take()
    local result, problem = keycoach.apply(transition.recommendations[1], { confirmed = true })
    h.eq(nil, problem)
    h.eq(true, result.regenerated)
    h.eq(0, vim.fn.filereadable(mapping_file))

    local regenerated, regenerate_problem = keycoach.flush(true)
    h.eq(nil, regenerate_problem)
    h.eq(1, #regenerated.recommendations)
    h.falsy(regenerated.recommendations[1].mapping.lhs == "<leader>e")
  end)

  h.it("clears stored evidence but keeps consent and the mappings file", function()
    package.loaded["keycoach"] = nil

    local state_path = temporary_path("clear/state.json")
    local mapping_file = temporary_path("clear/mappings.lua")
    local collector = stub_collector()
    local keycoach = require("keycoach")
    keycoach.setup({
      enabled = true,
      state_path = state_path,
      mapping_file = mapping_file,
      inventory = empty_inventory(),
      collector = collector,
      now_ms = function()
        return 2000
      end,
    })
    collector.captured.emit(observations_for("command:Example")[1])
    keycoach.flush()

    h.eq(true, keycoach.clear({ confirmed = true }))
    h.eq(0, vim.fn.filereadable(state_path))
    h.eq(nil, keycoach.inspect().checkpoint)
    h.eq("tracking", keycoach.status().tracking)

    package.loaded["keycoach"] = nil
    keycoach = require("keycoach")
    keycoach.setup({
      enabled = false,
      state_path = state_path,
      mapping_file = mapping_file,
    })
    h.eq(mapping_file, keycoach.inspect().settings.mapping_file)
  end)

  h.it("tracks by default and defaults the mappings file without setup options", function()
    package.loaded["keycoach"] = nil

    local state_path = temporary_path("default-on/state.json")
    local collector = stub_collector()
    local keycoach = require("keycoach")
    keycoach.setup({
      state_path = state_path,
      inventory = empty_inventory(),
      collector = collector,
      now_ms = function()
        return 2000
      end,
    })

    h.eq("tracking", keycoach.status().tracking)
    h.eq(true, keycoach.inspect().settings.consent)
    h.truthy(keycoach.inspect().settings.mapping_file:find("keycoach_mappings%.lua$"))
    h.eq(1, collector.captured.session)
  end)

  h.it("honors a stored consent refusal until the user re-enables", function()
    package.loaded["keycoach"] = nil

    local state_path = temporary_path("refusal/state.json")
    local settings_path = temporary_path("") .. "/settings.json"
    vim.fn.mkdir(vim.fn.fnamemodify(settings_path, ":h"), "p")
    local settings_file = io.open(settings_path, "w")
    settings_file:write('{"consent":false}')
    settings_file:close()

    local collector = stub_collector()
    local keycoach = require("keycoach")
    keycoach.setup({
      state_path = state_path,
      settings_path = settings_path,
      inventory = empty_inventory(),
      collector = collector,
      now_ms = function()
        return 2000
      end,
    })

    h.eq("disabled", keycoach.status().tracking)
    h.eq(nil, collector.captured.session)

    keycoach.enable()
    h.eq("tracking", keycoach.status().tracking)
    h.truthy(collector.captured.session ~= nil)
    h.eq(true, keycoach.inspect().settings.consent)
  end)

  h.it("records acknowledged feedback for existing mappings and native actions", function()
    package.loaded["keycoach"] = nil

    local state_path = temporary_path("ack/state.json")
    local collector = stub_collector()
    local keycoach = require("keycoach")
    keycoach.setup({
      enabled = true,
      state_path = state_path,
      inventory = empty_inventory(),
      collector = collector,
      now_ms = function()
        return 2000
      end,
    })

    local result, problem = keycoach.apply({
      id = "existing:x",
      pattern_id = "action:n:telescope.find_files",
      kind = "existing_mapping",
      mapping = { lhs = "<leader>ff" },
    })
    h.eq(nil, problem)
    h.eq(true, result.acknowledged)
    h.truthy(keycoach.inspect().checkpoint.accepted["action:n:telescope.find_files"])
  end)

  h.it("rolls over to a new session after the idle gap", function()
    package.loaded["keycoach"] = nil

    local state_path = temporary_path("rollover/state.json")
    local collector = stub_collector()
    local current = 1000
    local keycoach = require("keycoach")
    keycoach.setup({
      enabled = true,
      state_path = state_path,
      inventory = empty_inventory(),
      collector = collector,
      now_ms = function()
        return current
      end,
      session_idle_minutes = 30,
    })

    h.eq(1, collector.captured.session)

    collector.captured.emit({
      id = "1:1",
      session = 1,
      ordinal = 1,
      at_ms = 1000,
      kind = "action",
      action_id = "key:j",
      mode = "n",
      source = "keys",
      bindable = false,
      cost = 1,
      context = { filetype = "lua", buffer_kind = "file", plugin_context = "none" },
    })

    current = 1000 + 31 * 60000
    collector.captured.emit({
      id = "1:2",
      session = 1,
      ordinal = 2,
      at_ms = 1000 + 31 * 60000,
      kind = "action",
      action_id = "key:j",
      mode = "n",
      source = "keys",
      bindable = false,
      cost = 1,
      context = { filetype = "lua", buffer_kind = "file", plugin_context = "none" },
    })

    h.eq(2, keycoach.status().pending_count)
    local transition = assert(keycoach.flush())
    h.eq(2, transition.checkpoint.details[2].session)
  end)

  h.it("allocates a fresh session when resuming after the session was persisted", function()
    package.loaded["keycoach"] = nil

    local state_path = temporary_path("resume/state.json")
    local collector = stub_collector()
    local keycoach = require("keycoach")
    keycoach.setup({
      enabled = true,
      state_path = state_path,
      inventory = empty_inventory(),
      collector = collector,
      now_ms = function()
        return 2000
      end,
    })

    h.eq(1, collector.captured.session)
    collector.captured.emit(observations_for("command:Example")[1])
    local first_transition, first_problem = keycoach.flush()
    h.eq(nil, first_problem)
    h.eq(1, first_transition.checkpoint.last_session)

    keycoach.pause()
    keycoach.resume()

    h.eq(2, collector.captured.session)
    collector.captured.emit({
      id = "2:1",
      session = 2,
      ordinal = 1,
      at_ms = 2000,
      kind = "action",
      action_id = "command:Example",
      mode = "n",
      source = "command",
      bindable = true,
      cost = 5,
      context = {
        filetype = "lua",
        buffer_kind = "file",
        plugin_context = "none",
      },
    })
    local transition, problem = keycoach.flush(true)
    h.eq(nil, problem)
    h.eq(2, transition.checkpoint.last_session)
  end)

  h.it("drives pause, resume, and status through its user commands", function()
    package.loaded["keycoach"] = nil

    local keycoach = require("keycoach")
    keycoach.setup({ enabled = true, collector = stub_collector() })

    vim.cmd("KeyCoachPause")
    h.eq("paused", keycoach.status().tracking)

    vim.cmd("KeyCoachResume")
    h.eq("tracking", keycoach.status().tracking)
  end)

  h.it("opens the configured mappings file through its user command", function()
    package.loaded["keycoach"] = nil

    local mapping_file = temporary_path("mappings.lua")
    local keycoach = require("keycoach")
    keycoach.setup({ enabled = false, mapping_file = mapping_file })

    vim.cmd("KeyCoachMappings")
    h.eq(mapping_file, vim.fn.fnamemodify(vim.fn.expand("%:p"), ":p"))
  end)

  h.it("exports the durable checkpoint through the data command", function()
    package.loaded["keycoach"] = nil

    local state_path = temporary_path("export/state.json")
    local export_path = temporary_path("export/out.json")
    local collector = stub_collector()
    local keycoach = require("keycoach")
    keycoach.setup({
      enabled = true,
      state_path = state_path,
      inventory = empty_inventory(),
      collector = collector,
      now_ms = function()
        return 2000
      end,
    })
    collector.captured.emit(observations_for("command:Example")[1])
    keycoach.flush()

    keycoach.data({ action = "export", path = export_path })
    local json = read_file(export_path)
    h.eq(
      "command:Example",
      vim.json.decode(json).actions["n|command:Example|lua|file|none"].action_id
    )
  end)

  h.it("inspects the checkpoint as pretty-printed JSON in a scratch buffer", function()
    package.loaded["keycoach"] = nil

    local state_path = temporary_path("inspect/state.json")
    local collector = stub_collector()
    local keycoach = require("keycoach")
    keycoach.setup({
      enabled = true,
      state_path = state_path,
      inventory = empty_inventory(),
      collector = collector,
      now_ms = function()
        return 2000
      end,
    })
    collector.captured.emit(observations_for("command:Example")[1])
    keycoach.flush()

    keycoach.data({ action = "inspect" })
    local buffer = vim.api.nvim_get_current_buf()
    h.eq("json", vim.bo[buffer].filetype)
    h.eq("nofile", vim.bo[buffer].buftype)
    h.eq(false, vim.bo[buffer].modifiable)
    local lines = vim.api.nvim_buf_get_lines(buffer, 0, -1, false)
    h.eq("{", lines[1])
    h.truthy(table.concat(lines, "\n"):match('"n|command:Example|lua|file|none"'))
  end)
end)
