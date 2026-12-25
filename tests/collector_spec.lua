local collector = require("keycoach.nvim.collector")
local h = require("tests.harness")

local fake_hooks = h.fake_hooks

h.describe("Neovim collector", function()
  h.it("distinguishes native prefixes and text objects from private arguments", function()
    local hooks = fake_hooks({ typed_commands_only = true })
    local actions = {}
    local handle = collector.start({
      session = 1,
      emit = function(observation)
        table.insert(actions, observation.action_id)
      end,
    }, hooks)
    local function feed(keys, mode)
      hooks.context_value.mode = mode or "n"
      for key in keys:gmatch(".") do
        hooks.key_callback(key, key)
      end
    end
    for _, keys in ipairs({ "gt", "zt", "gf", "zf", "dit", "vat" }) do
      feed(keys:sub(1, 1))
      feed(keys:sub(2), ({ dit = "no", vat = "v" })[keys])
      feed(":")
      hooks.cmdline_value.line = "redraw"
      hooks.autocmds.CmdlineLeave()
      h.eq("command:redraw", actions[#actions], keys .. " swallowed the colon")
    end
    actions = {}
    feed("fx")
    feed("d")
    feed("fx", "no")
    feed('tx"ayyqa@a')
    feed("mgfx'mtx")
    handle.stop()
    h.falsy(vim.tbl_contains(actions, "key:x"))
    h.falsy(vim.tbl_contains(actions, "key:a"))
  end)

  h.it("keeps replacement text, register names and search targets out of observations", function()
    local emitted = {}
    local handle = collector.start({
      session = 1,
      emit = function(observation)
        table.insert(emitted, observation)
      end,
    })
    vim.cmd("enew!")
    local keys = 'iXYZ<Esc>0fY"zyw0ghQ<Esc>/J<Esc>:echo "P"<Esc>0dw'
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "xt", false)
    handle.stop()
    vim.cmd("enew!")

    local observed = vim.json.encode(emitted)
    for _, key in ipairs({ "X", "Y", "Z", "z", "Q", "J", "P" }) do
      h.falsy(observed:find("key:" .. key, 1, true), "unexpected key: " .. key)
    end
    local last = emitted[#emitted]
    h.eq("operator_pending", last.mode)
    h.eq("key:w", last.action_id)
  end)

  h.it("does not count replayed or mapped commands as typed commands", function()
    local commands = {}
    local handle = collector.start({
      session = 1,
      emit = function(observation)
        if observation.source == "command" then
          table.insert(commands, observation.action_id)
        end
      end,
    })
    vim.keymap.set("n", "gx", ":redraw<CR>")
    vim.fn.setreg("a", ":redraw\r")
    vim.api.nvim_feedkeys(":redraw\rgx@a", "xt", false)
    handle.stop()
    vim.keymap.del("n", "gx")
    h.eq({ "command:redraw" }, commands)
  end)

  h.it("contains errors and nested input without disabling later keys", function()
    local hooks = fake_hooks()
    local actions = {}
    local handle = collector.start({
      session = 1,
      emit = function(observation)
        if observation.lhs == "j" then
          hooks.key_callback("k", "k")
          error("observer failure")
        end
        table.insert(actions, observation.action_id)
      end,
    }, hooks)
    hooks.key_callback("j", "j")
    hooks.key_callback("w", "w")
    handle.stop()
    h.eq({ "key:w" }, actions)
  end)

  h.it("never turns arguments, registers or bang into a bare command mapping", function()
    local hooks = fake_hooks()
    local emitted = {}
    local handle = collector.start({
      session = 1,
      emit = function(observation)
        table.insert(emitted, observation)
      end,
    }, hooks)
    for _, line in ipairs({ "edit private", "delete a", "quit!", "write" }) do
      hooks.cmdline_value.line = line
      hooks.autocmds.CmdlineLeave()
    end
    handle.stop()
    h.falsy(vim.json.encode(emitted):find("private", 1, true))
    h.eq(
      { false, false, false, true },
      vim.tbl_map(function(item)
        return item.bindable
      end, emitted)
    )
  end)

  h.it("captures typed keys and removes every hook when stopped", function()
    local hooks = h.fake_hooks()
    local emitted = {}
    local handle = collector.start({
      session = 8,
      emit = function(observation)
        table.insert(emitted, observation)
      end,
    }, hooks)

    local key_callback = hooks.key_callback
    key_callback("mapped expansion", "")
    key_callback("j", "j")

    h.eq({
      {
        schema_version = 1,
        id = "8:1",
        session = 8,
        ordinal = 1,
        at_ms = 1000,
        kind = "action",
        action_id = "key:j",
        source = "keys",
        bindable = false,
        cost = 1,
        mode = "normal",
        lhs = "j",
        context = {
          filetype = "lua",
          buffer_kind = "file",
          plugin_context = "none",
        },
      },
    }, emitted)
    h.eq({ "j" }, hooks.translated)

    handle.stop()
    h.eq(nil, hooks.key_callback)
    h.eq(23, hooks.deleted_group)

    key_callback("k", "k")
    h.eq(1, #emitted)
  end)

  h.it("resolves a complete mapping lhs before capturing individual keys", function()
    local hooks = h.fake_hooks()
    local emitted = {}
    local candidates = {}
    local handle = collector.start({
      session = 9,
      emit = function(observation)
        table.insert(emitted, observation)
      end,
      resolve_mapping = function(lhs, context)
        table.insert(candidates, { lhs = lhs, mode = context.mode })
        if lhs == "g" then
          return { pending = true }
        end
        if lhs == "gd" then
          return {
            action_id = "command:vim.lsp.buf.definition",
            category = "navigation",
            bindable = true,
          }
        end
      end,
    }, hooks)

    hooks.key_callback("g", "g")
    hooks.key_callback("d", "d")
    hooks.key_callback("mapped d", "")
    hooks.key_callback("j", "j")

    h.eq({
      { lhs = "g", mode = "n" },
      { lhs = "gd", mode = "n" },
      { lhs = "j", mode = "n" },
    }, candidates)
    h.eq(2, #emitted)
    h.eq({
      action_id = "command:vim.lsp.buf.definition",
      source = "mapping",
      bindable = true,
      cost = 2,
      lhs = "gd",
      ordinal = 1,
    }, {
      action_id = emitted[1].action_id,
      source = emitted[1].source,
      bindable = emitted[1].bindable,
      cost = emitted[1].cost,
      lhs = emitted[1].lhs,
      ordinal = emitted[1].ordinal,
    })
    h.eq({ action_id = "key:j", ordinal = 2 }, {
      action_id = emitted[2].action_id,
      ordinal = emitted[2].ordinal,
    })

    handle.stop()
  end)

  h.it("normalizes mouse tokens and never persists content-bearing keys", function()
    local hooks = h.fake_hooks()
    local emitted = {}
    local handle = collector.start({
      session = 10,
      emit = function(observation)
        table.insert(emitted, observation)
      end,
    }, hooks)

    hooks.context_value.mode = "i"
    hooks.key_callback("secret", "secret")
    hooks.key_callback("left click", "<LeftMouse>")
    hooks.key_callback("left drag", "<LeftDrag>")
    hooks.key_callback("wheel", "<ScrollWheelDown>")
    hooks.context_value.mode = "c"
    hooks.key_callback("command argument", "private-command-argument")
    hooks.context_value.mode = "t"
    hooks.key_callback("terminal input", "private-shell-input")

    h.eq(
      {
        "category:insert_input",
        "mouse:left_click",
        "mouse:left_drag",
        "mouse:scroll_down",
        "category:command_line_input",
        "category:terminal_input",
      },
      vim.tbl_map(function(observation)
        return observation.action_id
      end, emitted)
    )
    for _, observation in ipairs(emitted) do
      h.falsy(observation.action_id:find("private", 1, true))
      if observation.source ~= "mouse" then
        h.eq(nil, observation.lhs)
      end
    end

    handle.stop()
  end)

  h.it("records an executed normal command identity without its arguments", function()
    local hooks = h.fake_hooks()
    local emitted = {}
    local handle = collector.start({
      session = 11,
      emit = function(observation)
        table.insert(emitted, observation)
      end,
    }, hooks)

    hooks.parse_override = {
      ["Telescope find_files cwd=/private/project"] = { cmd = "Telescope", range = {} },
    }
    hooks.cmdline_value = {
      cmdtype = ":",
      abort = false,
      line = "Telescope find_files cwd=/private/project",
    }
    hooks.autocmds.CmdlineLeave()

    h.eq(1, #emitted)
    local observation = emitted[1]
    h.eq("command:Telescope", observation.action_id)
    h.eq("command", observation.source)
    h.eq(true, observation.bindable)
    h.eq("normal", observation.mode)
    h.eq(nil, observation.lhs)
    h.eq(11, observation.session)
    h.eq(1, observation.ordinal)

    handle.stop()
  end)

  h.it("keeps the invoking mode when the live mode at CmdlineLeave is the cmdline", function()
    local hooks = h.fake_hooks()
    local emitted = {}
    local handle = collector.start({
      session = 14,
      emit = function(observation)
        table.insert(emitted, observation)
      end,
    }, hooks)

    hooks.key_callback(":", ":")
    hooks.context_value.mode = "c"
    hooks.parse_override = { Example = { cmd = "Example", range = {} } }
    hooks.cmdline_value = {
      cmdtype = ":",
      abort = false,
      line = "Example",
    }
    hooks.autocmds.CmdlineLeave()

    h.eq(2, #emitted)
    local command = emitted[2]
    h.eq("command:Example", command.action_id)
    h.eq("normal", command.mode)
    h.eq(true, command.bindable)
    h.eq(nil, command.lhs)
    h.eq(14, command.session)
    h.eq(2, command.ordinal)

    handle.stop()
  end)

  h.it("ignores abandoned, non-colon, and terminal command lines", function()
    local cases = {
      {
        name = "aborted",
        context = { mode = "n", filetype = "lua", buffer_kind = "file", plugin_context = "none" },
        cmdline = { cmdtype = ":", abort = true, line = "w" },
      },
      {
        name = "search",
        context = { mode = "n", filetype = "lua", buffer_kind = "file", plugin_context = "none" },
        cmdline = { cmdtype = "/", abort = false, line = "secret" },
      },
      {
        name = "expression",
        context = { mode = "n", filetype = "lua", buffer_kind = "file", plugin_context = "none" },
        cmdline = { cmdtype = "=", abort = false, line = "secret" },
      },
      {
        name = "terminal buffer",
        context = { mode = "n", filetype = "", buffer_kind = "terminal", plugin_context = "none" },
        cmdline = { cmdtype = ":", abort = false, line = "git status" },
      },
      {
        name = "prompt buffer",
        context = { mode = "n", filetype = "", buffer_kind = "prompt", plugin_context = "none" },
        cmdline = { cmdtype = ":", abort = false, line = "secret" },
      },
    }

    for _, case in ipairs(cases) do
      local hooks = h.fake_hooks()
      hooks.context_value = case.context
      hooks.cmdline_value = case.cmdline
      local emitted = {}
      local handle = collector.start({
        session = 12,
        emit = function(observation)
          table.insert(emitted, observation)
        end,
      }, hooks)

      hooks.autocmds.CmdlineLeave()
      h.eq(0, #emitted, case.name .. " must not record an Observation")
      handle.stop()
    end
  end)

  h.it("records canonical names for bang and alternate commands and ignores ranges", function()
    local cases = {
      { line = "w!", expect = "command:write" },
      { line = "e#", expect = "command:edit" },
      { line = "%s/foo/bar/g", expect = nil },
      { line = "'<,'>d", expect = nil },
      { line = "1,5d", expect = nil },
      { line = ".d", expect = nil },
    }

    for _, case in ipairs(cases) do
      local hooks = h.fake_hooks()
      hooks.cmdline_value = {
        cmdtype = ":",
        abort = false,
        line = case.line,
      }
      local emitted = {}
      local handle = collector.start({
        session = 15,
        emit = function(observation)
          table.insert(emitted, observation)
        end,
      }, hooks)

      hooks.autocmds.CmdlineLeave()

      if case.expect then
        h.eq(1, #emitted, case.line .. " must record one command identity")
        h.eq(case.expect, emitted[1].action_id, case.line)
        h.eq(nil, emitted[1].lhs, case.line)
      else
        h.eq(0, #emitted, case.line .. " must not record an Observation")
      end
      handle.stop()
    end
  end)

  h.it("skips command modifiers and global filter forms", function()
    local cases = {
      { line = "silent w", expect = "command:write" },
      { line = "silent! write", expect = "command:write" },
      { line = "sil w", expect = "command:write" },
      { line = "tab split", expect = "command:split" },
      { line = "vertical resize 10", expect = "command:resize" },
      { line = "keepjumps w", expect = "command:write" },
      { line = "g/pattern/d", expect = nil },
      { line = "v/pattern/d", expect = nil },
      { line = "g?pattern?d", expect = nil },
    }

    for _, case in ipairs(cases) do
      local hooks = h.fake_hooks()
      hooks.cmdline_value = {
        cmdtype = ":",
        abort = false,
        line = case.line,
      }
      local emitted = {}
      local handle = collector.start({
        session = 19,
        emit = function(observation)
          table.insert(emitted, observation)
        end,
      }, hooks)

      hooks.autocmds.CmdlineLeave()

      if case.expect then
        h.eq(1, #emitted, case.line .. " must record one command identity")
        h.eq(case.expect, emitted[1].action_id, case.line)
      else
        h.eq(0, #emitted, case.line .. " must not record an Observation")
      end
      handle.stop()
    end
  end)

  h.it("keeps user-defined commands that the real parser recognizes", function()
    vim.cmd("command! -bar KeyCoachExistenceCheck")
    local hooks = h.fake_hooks()
    local emitted = {}
    local handle = collector.start({
      session = 20,
      emit = function(observation)
        table.insert(emitted, observation)
      end,
    }, hooks)

    hooks.cmdline_value = { cmdtype = ":", abort = false, line = "KeyCoachExistenceCheck" }
    hooks.autocmds.CmdlineLeave()
    hooks.cmdline_value = { cmdtype = ":", abort = false, line = "Telescoop" }
    hooks.autocmds.CmdlineLeave()

    h.eq(1, #emitted)
    h.eq("command:KeyCoachExistenceCheck", emitted[1].action_id)

    handle.stop()
    pcall(vim.cmd, "delcommand KeyCoachExistenceCheck")
  end)

  h.it("does not record an unknown command that would error as E492", function()
    local hooks = h.fake_hooks()
    hooks.cmdline_value = { cmdtype = ":", abort = false, line = "Telescoop" }
    local emitted = {}
    local handle = collector.start({
      session = 16,
      emit = function(observation)
        table.insert(emitted, observation)
      end,
    }, hooks)

    hooks.autocmds.CmdlineLeave()
    h.eq(0, #emitted, "unknown commands must not enter the evidence pool")

    hooks.cmdline_value = { cmdtype = ":", abort = false, line = "write" }
    hooks.autocmds.CmdlineLeave()
    h.eq(1, #emitted)
    h.eq("command:write", emitted[1].action_id)

    handle.stop()
  end)

  h.it("degrades to a category count when no invoking key context exists", function()
    local hooks = h.fake_hooks()
    hooks.context_value.mode = "c"
    hooks.parse_override = { Example = { cmd = "Example", range = {} } }
    hooks.cmdline_value = { cmdtype = ":", abort = false, line = "Example" }
    local emitted = {}
    local handle = collector.start({
      session = 17,
      emit = function(observation)
        table.insert(emitted, observation)
      end,
    }, hooks)

    hooks.autocmds.CmdlineLeave()
    h.eq(1, #emitted)
    h.eq("category:command", emitted[1].action_id)
    h.eq("command_line", emitted[1].mode)
    h.eq(false, emitted[1].bindable)
    h.eq(nil, emitted[1].lhs)

    handle.stop()
  end)

  h.it("stops observing commands when the collector is stopped", function()
    local hooks = h.fake_hooks()
    local emitted = {}
    local handle = collector.start({
      session = 13,
      emit = function(observation)
        table.insert(emitted, observation)
      end,
    }, hooks)

    h.truthy(hooks.autocmds.CmdlineLeave)

    handle.stop()
    h.eq({}, hooks.autocmds)
    h.eq(23, hooks.deleted_group)

    hooks.cmdline_value = { cmdtype = ":", abort = false, line = "write" }
    h.eq(0, #emitted)
  end)
end)
