local capture = require("keycoach.nvim.capture")

local M = {}

local MAX_SAFE_INTEGER = 9007199254740991

local function safe_positive_integer(value)
  return type(value) == "number"
    and value >= 1
    and value <= MAX_SAFE_INTEGER
    and value == math.floor(value)
end

local function content_bearing_buffer(context)
  return context.buffer_kind == "prompt" or context.buffer_kind == "terminal"
end

local function exact_context(context)
  if content_bearing_buffer(context) then
    return false
  end

  local mode = context.mode
  if type(mode) ~= "string" or mode == "search" then
    return false
  end

  return mode == "normal"
    or mode == "visual"
    or mode == "select"
    or mode == "operator_pending"
    or mode == "V"
    or mode == "S"
    or mode == "\22"
    or mode == "\19"
    or mode:sub(1, 2) == "no"
    or mode:sub(1, 1) == "n"
    or mode:sub(1, 1) == "v"
    or mode:sub(1, 1) == "s"
end

local function context_key(context)
  return table.concat({
    context.mode or "",
    context.buffer or "",
    context.filetype or "",
    context.buffer_kind or "",
    context.plugin_context or "",
  }, "\0")
end

local MOUSE_BUTTON_NAMES = {
  Left = "left",
  Middle = "middle",
  Right = "right",
  X1 = "x1",
  X2 = "x2",
}

local SCROLL_NAMES = {
  Down = "down",
  Left = "left",
  Right = "right",
  Up = "up",
}

local function mouse_signal(key)
  local direction = key:match("^<ScrollWheel(%a+)>$")
  if SCROLL_NAMES[direction] then
    return { kind = "mouse", scroll = SCROLL_NAMES[direction] }
  end

  local token = key:match("^<(.+)>$")
  if not token then
    return nil
  end

  local double_click = token:sub(1, 2) == "2-"
  if double_click then
    token = token:sub(3)
  end

  for name, button in pairs(MOUSE_BUTTON_NAMES) do
    if token == name .. "Mouse" then
      return {
        kind = "mouse",
        button = button,
        phase = double_click and "double_click" or "click",
      }
    end
    if not double_click and token == name .. "Drag" then
      return { kind = "mouse", button = button, phase = "drag" }
    end
    if not double_click and token == name .. "Release" then
      return { kind = "mouse", button = button, phase = "release" }
    end
  end

  return nil
end

local function neovim_hooks()
  local uv = vim.uv or vim.loop

  return {
    typed_commands_only = true,
    create_namespace = function(name)
      return vim.api.nvim_create_namespace(name)
    end,
    on_key = function(callback, namespace)
      vim.on_key(callback, namespace)
    end,
    create_augroup = function(name)
      return vim.api.nvim_create_augroup(name, { clear = true })
    end,
    create_autocmd = function(events, options)
      vim.api.nvim_create_autocmd(events, options)
    end,
    delete_augroup = function(group)
      pcall(vim.api.nvim_del_augroup_by_id, group)
    end,
    context = function()
      local buffer = vim.api.nvim_get_current_buf()
      local buffer_options = vim.bo[buffer]
      local buffer_kind = buffer_options.buftype
      if buffer_kind == "" then
        buffer_kind = "file"
      end

      return {
        buffer = buffer,
        mode = vim.api.nvim_get_mode().mode,
        filetype = buffer_options.filetype,
        buffer_kind = buffer_kind,
        plugin_context = "none",
      }
    end,
    now_ms = function()
      return math.floor(uv.hrtime() / 1000000)
    end,
    keytrans = function(key)
      return vim.fn.keytrans(key)
    end,
    strchars = function(value)
      return vim.fn.strchars(value)
    end,
    parse_command = function(line)
      local ok, parsed = pcall(vim.api.nvim_parse_cmd, line, {})
      if ok and type(parsed) == "table" then
        return parsed
      end
      return nil
    end,
    cmdline_context = function()
      return {
        cmdtype = vim.v.event.cmdtype,
        abort = vim.v.event.abort == true,
        line = vim.fn.getcmdline() or "",
      }
    end,
  }
end

local function native_prefix(prefix, key, mode)
  if prefix == "argument" then
    return nil, true
  end
  if prefix then
    if prefix == "g" and (key == "r" or key == "'" or key == "`") then
      return "argument"
    end
    if prefix == "\23" and key == "g" then
      return "g"
    end
    return nil
  end
  local text_object = mode == "operator_pending"
    or mode:sub(1, 2) == "no" and mode ~= "normal"
    or mode:sub(1, 1) == "v"
    or mode == "V"
    or mode == "\22"
  if key == "g" or key == "z" or key == "[" or key == "]" or key == "\23" then
    return key
  end
  if text_object and (key == "i" or key == "a") then
    return key
  end
  if key:match([[^[fFtTrm'`"@]$]]) or (key == "q" and vim.fn.reg_recording() == "") then
    return "argument"
  end
end

function M.start(options, hooks)
  options = options or {}
  assert(
    safe_positive_integer(options.session),
    "collector session must be a positive safe integer"
  )
  assert(type(options.emit) == "function", "collector emit must be a function")

  hooks = hooks or neovim_hooks()
  if type(options.now_ms) == "function" then
    hooks.now_ms = options.now_ms
  end

  local active = true
  local ordinal = 0
  local pending_keys = {}
  local pending_context
  local command_context
  local native_pending
  local namespace = hooks.create_namespace("keycoach.collector")
  local group = hooks.create_augroup("KeyCoachCollector")

  local function emit_signal(signal, context)
    if not active then
      return
    end

    ordinal = ordinal + 1
    signal.session_id = options.session
    signal.ordinal = ordinal
    local observation = capture.observe(signal, {
      context = function()
        return context or hooks.context()
      end,
      now_ms = hooks.now_ms,
      keytrans = function(value)
        return value
      end,
      strchars = hooks.strchars,
    })
    if observation then
      options.emit(observation)
    end
  end

  local function clear_pending()
    pending_keys = {}
    pending_context = nil
  end

  local function flush_pending()
    local keys = pending_keys
    local context = pending_context
    clear_pending()
    for _, key in ipairs(keys) do
      emit_signal({ kind = "key", key = key }, context)
    end
  end

  local function collect_key(translated, context)
    if type(options.resolve_mapping) ~= "function" or not exact_context(context) then
      flush_pending()
      emit_signal({ kind = "key", key = translated }, context)
      return
    end

    if pending_context and context_key(pending_context) ~= context_key(context) then
      flush_pending()
    end
    pending_context = pending_context or context
    table.insert(pending_keys, translated)

    local lhs = table.concat(pending_keys)
    local ok, resolution = pcall(options.resolve_mapping, lhs, context)
    if ok and type(resolution) == "table" and resolution.pending == true then
      return
    end

    if ok and type(resolution) == "table" and resolution.action_id then
      local cost = #pending_keys
      clear_pending()
      emit_signal({
        kind = "action",
        action_id = resolution.action_id,
        source = "mapping",
        category = resolution.category,
        bindable = resolution.bindable ~= false,
        cost = cost,
        lhs = resolution.lhs or lhs,
      }, context)
      return
    end

    flush_pending()
  end

  local function collect_command()
    local origin = command_context
    command_context = nil
    if hooks.typed_commands_only and not origin then
      return
    end

    local context = hooks.context()
    if content_bearing_buffer(context) then
      return
    end

    local cmdline = hooks.cmdline_context()
    if cmdline.cmdtype ~= ":" or cmdline.abort then
      return
    end

    local parsed = hooks.parse_command(cmdline.line)
    local name = parsed and parsed.cmd
    if type(name) ~= "string" or name == "" then
      return
    end
    if name == "global" or name == "vglobal" then
      return
    end
    if parsed.range and #parsed.range > 0 then
      return
    end

    emit_signal({
      kind = "action",
      action_id = "command:" .. name,
      source = "command",
      category = "command",
      bindable = not parsed.bang
        and not parsed.reg
        and not parsed.count
        and not (parsed.args and #parsed.args > 0)
        and (not parsed.nextcmd or parsed.nextcmd == ""),
      cost = #name + 2,
    }, origin or context)
  end

  local function collect_input(key, typed)
    local context = hooks.context()
    if exact_context(context) then
      local mode = context.mode
      if mode == "s" or mode == "S" or mode == "\19" or mode == "select" then
        native_pending = nil
        flush_pending()
        return
      end
      local effective = key or typed or ""
      local private
      native_pending, private = native_prefix(native_pending, effective, mode)
      if private then
        flush_pending()
        return
      end
      command_context = typed == ":" and effective == ":" and context or nil
    else
      native_pending = nil
    end
    if type(typed) ~= "string" or typed == "" then
      return
    end

    local translated = hooks.keytrans(typed)
    if type(translated) ~= "string" or translated == "" then
      return
    end

    local mouse = mouse_signal(translated)
    if mouse then
      flush_pending()
      emit_signal(mouse, context)
      return
    end

    collect_key(translated, context)
  end

  local busy = false
  local function guarded(callback)
    return function(...)
      if not active or busy then
        return
      end
      busy = true
      local ok = pcall(callback, ...)
      busy = false
      if not ok then
        clear_pending()
        command_context = nil
      end
    end
  end

  hooks.on_key(guarded(collect_input), namespace)

  hooks.create_autocmd("CmdlineLeave", {
    group = group,
    callback = guarded(collect_command),
  })

  local handle = {}

  function handle.stop()
    if not active then
      return
    end

    pcall(flush_pending)
    active = false
    hooks.on_key(nil, namespace)
    hooks.delete_augroup(group)
  end

  return handle
end

return M
