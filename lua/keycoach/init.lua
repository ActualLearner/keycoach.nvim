local store

local uv = vim.uv or vim.loop

local M = {}

local active_timer
local collector_emit

local DEFAULT_RETENTION_DAYS = 30
local DEFAULT_SESSION_IDLE_MINUTES = 30
local CYCLE_MIN_INTERVAL_MS = 30000
local FAILSAFE_TIMER_MS = 5 * 60 * 1000
local MAX_BUFFERED_OBSERVATIONS = 10000

local state = {
  options = {},
  tracking = "disabled",
  ready_count = 0,
  checkpoint = nil,
  recommendations = {},
  feedback = {},
  feedback_seq = 0,
  pending = {},
  collector = nil,
  session = 0,
  consent = false,
  mapping_file = nil,
  data_dir = nil,
  settings_path = nil,
  state_path = nil,
  last_observation_ms = nil,
  last_cycle_ms = nil,
  now_fn = nil,
  wall_anchor_ms = 0,
  wall_anchor_hrtime = 0,
  mapping_index = {},
  mapping_labels = {},
  active_model = nil,
}

local function monotonic_ms()
  return math.floor(uv.hrtime() / 1000000)
end

local function now_ms()
  local now = state.now_fn and state.now_fn()
    or state.wall_anchor_ms + (monotonic_ms() - state.wall_anchor_hrtime)
  if state.checkpoint and state.checkpoint.last_now_ms then
    now = math.max(now, state.checkpoint.last_now_ms)
  end
  return now
end

local function mapping_path()
  return vim.fn.fnamemodify(state.mapping_file, ":~")
end

local function mapping_error(message)
  local path = state.mapping_file
  local text = tostring(message)
  if text:sub(1, #path) == path then
    return mapping_path() .. text:sub(#path + 1)
  end
  return mapping_path() .. ": " .. text
end

local function load_mapping_file()
  if type(state.mapping_file) ~= "string" or state.mapping_file == "" then
    return
  end
  if vim.fn.filereadable(state.mapping_file) == 0 then
    return
  end
  local ok, load_error = pcall(dofile, state.mapping_file)
  if not ok then
    vim.notify(
      "KeyCoach could not load " .. mapping_error(load_error),
      vim.log.levels.WARN,
      { title = "KeyCoach" }
    )
  end
end

local function warn_mapping_file_problems(path)
  if type(path) ~= "string" or path == "" then
    return
  end

  local problems = {}
  if path:sub(-4) ~= ".lua" then
    table.insert(problems, "does not end in .lua so mappings cannot be appended to it")
  end
  if vim.fn.isdirectory(path) == 1 then
    table.insert(problems, "is a directory")
  else
    local parent = vim.fn.fnamemodify(path, ":h")
    if vim.fn.isdirectory(parent) == 1 and vim.fn.filewritable(parent) ~= 2 then
      table.insert(problems, "directory is not writable")
    end
  end

  if #problems > 0 then
    vim.notify(
      "KeyCoach mappings file ("
        .. mapping_path()
        .. ") "
        .. table.concat(problems, "; ")
        .. ". Applying recommendations will fail until this is fixed.",
      vim.log.levels.WARN,
      { title = "KeyCoach" }
    )
  end
end

local function load_settings()
  local settings, problem = store.load(state.settings_path)
  if problem then
    vim.notify("KeyCoach could not read settings. Tracking is disabled.", vim.log.levels.WARN)
    return { consent = false }
  end
  return settings or {}
end

local function load_checkpoint()
  local checkpoint, problem = store.load(state.state_path)
  if checkpoint then
    local engine = require("keycoach.engine")
    problem = engine.validate_checkpoint(checkpoint)
    if problem then
      return nil, problem
    end
    local migrated = pcall(
      engine.migrate_mapping_ids,
      checkpoint,
      require("keycoach.nvim.inventory").description_id
    )
    if not migrated then
      return nil, { code = "invalid_checkpoint", message = "Invalid mapping evidence" }
    end
  end
  return checkpoint, problem
end

local function save_settings()
  store.save(state.settings_path, {
    consent = state.consent,
    mapping_file = state.mapping_file,
  })
end

local function next_session()
  local checkpoint_session = state.checkpoint and state.checkpoint.last_session or 0
  state.session = math.max(state.session, checkpoint_session) + 1
  return state.session
end

local function snapshot_inventory()
  if
    type(state.options.inventory) == "table"
    and type(state.options.inventory.snapshot) == "function"
  then
    return state.options.inventory.snapshot()
  end
  return require("keycoach.nvim.inventory").snapshot()
end

local function expand_leader(lhs)
  local leader = vim.g.mapleader or "\\"
  local localleader = vim.g.maplocalleader or "\\"
  return lhs
    :gsub("<[Ll][Ee][Aa][Dd][Ee][Rr]>", function()
      return leader
    end)
    :gsub("<[Ll][Oo][Cc][Aa][Ll][Ll][Ee][Aa][Dd][Ee][Rr]>", function()
      return localleader
    end)
end

local function canonical_lhs(lhs)
  if not lhs:find("<", 1, true) then
    return lhs
  end
  local ok, result = pcall(vim.api.nvim_replace_termcodes, expand_leader(lhs), true, true, true)
  return ok and result or expand_leader(lhs)
end

local function inventory_mode_for(raw_mode)
  if type(raw_mode) ~= "string" then
    return nil
  end
  if raw_mode == "operator_pending" or (raw_mode ~= "normal" and raw_mode:sub(1, 2) == "no") then
    return "o"
  end
  local first = raw_mode:sub(1, 1)
  if first == "n" then
    return "n"
  end
  if first == "v" or first == "V" or first == "\22" then
    return "x"
  end
  if first == "s" or first == "S" or first == "\19" then
    return "s"
  end
  return nil
end

local function index_mappings(snapshot)
  local index = { [false] = {} }
  state.mapping_labels = {}
  local pending = { pending = true }
  for _, mapping in ipairs(snapshot and snapshot.mappings or {}) do
    if mapping.action_id:match("^mapping:") then
      state.mapping_labels[mapping.action_id] = mapping.desc or ("Mapping " .. mapping.lhs)
    end
    local buffer = mapping.buffer or false
    local entries = index[buffer] or {}
    index[buffer] = entries
    local target = canonical_lhs(mapping.lhs)
    local modes = mapping.mode == "v" and "xs" or mapping.mode
    for mode in modes:gmatch(".") do
      for length = 1, #target - 1 do
        local prefix = mode .. target:sub(1, length)
        entries[prefix] = entries[prefix] or pending
      end
      entries[mode .. target] = {
        lhs = mapping.lhs,
        action_id = mapping.action_id,
        category = "command",
        bindable = true,
      }
    end
  end
  state.mapping_index = index
end

local function resolve_mapping(lhs, context)
  local mode = inventory_mode_for(context.mode)
  if mode then
    local key = mode .. canonical_lhs(lhs)
    local locals = state.mapping_index[context.buffer]
    return locals and locals[key] or state.mapping_index[false][key]
  end
end

local function record_feedback(kind, pattern_id, lhs)
  state.feedback_seq = state.feedback_seq + 1
  table.insert(state.feedback, {
    id = string.format("f%d:%d:%d", state.session, uv.hrtime(), state.feedback_seq),
    at_ms = now_ms(),
    kind = kind,
    pattern_id = pattern_id,
    lhs = lhs,
  })
end

local function stop_tracking()
  if state.collector then
    pcall(state.collector.stop)
    state.collector = nil
  end
end

local function start_tracking()
  stop_tracking()

  local collector_module = state.options.collector or require("keycoach.nvim.collector")
  local collector_options = {
    session = next_session(),
    emit = collector_emit,
    now_ms = now_ms,
  }
  if state.options.resolve_mapping ~= false then
    index_mappings(snapshot_inventory())
    collector_options.resolve_mapping = resolve_mapping
  end

  state.collector_options = collector_options
  state.last_observation_ms = nil
  local ok, handle = pcall(collector_module.start, collector_options)
  if ok and handle then
    state.collector = handle
  else
    vim.notify("KeyCoach could not start observing: " .. tostring(handle), vim.log.levels.WARN, {
      title = "KeyCoach",
    })
  end
end

collector_emit = function(observation)
  if type(observation) ~= "table" then
    return
  end

  local at_ms = observation.at_ms
  if
    state.last_observation_ms
    and at_ms
    and at_ms - state.last_observation_ms > state.session_idle_ms
  then
    state.collector_options.session = next_session()
    observation.session = state.session
    observation.id = state.session .. ":" .. observation.ordinal
  end
  if at_ms then
    state.last_observation_ms = at_ms
  end

  if #state.pending < state.max_pending then
    table.insert(state.pending, observation)
  end
end

local function persist_cycle(now, inventory)
  local latest, load_problem = load_checkpoint()
  if load_problem then
    return nil, load_problem
  end

  -- Another editor may have claimed the same new Session since our last flush.
  local previous_session = state.checkpoint and state.checkpoint.last_session or 0
  local offset = math.max(0, (latest and latest.last_session or 0) - previous_session)
  local floor_ms = latest and latest.last_now_ms or 0
  local observations = state.pending
  if offset > 0 or floor_ms > (state.checkpoint and state.checkpoint.last_now_ms or 0) then
    observations = vim.deepcopy(observations)
    for _, observation in ipairs(observations) do
      if observation.session > previous_session then
        observation.session = observation.session + offset
        observation.id = observation.session .. ":" .. observation.ordinal
      end
      observation.at_ms = math.max(observation.at_ms, floor_ms)
    end
  end

  local transition, problem = require("keycoach.engine").advance(latest, {
    now_ms = math.max(now, floor_ms),
    observations = observations,
    feedback = state.feedback,
    inventory = inventory,
    retention_days = state.retention_days,
  })
  if problem then
    return nil, problem
  end
  local saved, save_problem = store.save(state.state_path, transition.checkpoint)
  if not saved then
    return nil, save_problem
  end
  if offset > 0 and state.session > previous_session then
    state.session = state.session + offset
    state.collector_options.session = state.session
  end
  return transition
end

function M.flush(force)
  if state.tracking ~= "tracking" and state.tracking ~= "paused" then
    return nil, { code = "not_tracking", message = "KeyCoach is not tracking" }
  end

  local now = now_ms()
  if state.last_cycle_ms and not force and now - state.last_cycle_ms < state.cycle_interval_ms then
    return nil, { code = "too_soon", message = "cycle spacing has not elapsed" }
  end

  local inventory, inventory_problem = snapshot_inventory()
  if inventory_problem then
    return nil, inventory_problem
  end
  index_mappings(inventory)

  local transition, problem = store.with_lock(state.state_path, function()
    return persist_cycle(now, inventory)
  end)
  if problem then
    return nil, problem
  end

  state.pending = {}
  state.feedback = {}
  state.checkpoint = transition.checkpoint
  state.last_cycle_ms = now
  state.recommendations = transition.recommendations
  state.ready_count = #transition.recommendations
  return transition, nil
end

local function cycle()
  if state.tracking ~= "tracking" then
    return nil
  end
  local ok, transition, problem = pcall(M.flush)
  if not ok then
    return nil
  end
  return transition, problem
end

local function stop_failsafe_timer()
  if active_timer then
    pcall(active_timer.stop, active_timer)
    active_timer:close()
    active_timer = nil
  end
end

local function setup_cycle_triggers()
  stop_failsafe_timer()

  local group = vim.api.nvim_create_augroup("KeyCoachCycle", { clear = true })
  state.cycle_group = group

  vim.api.nvim_create_autocmd({ "CursorHold", "CursorHoldI", "FocusLost" }, {
    group = group,
    callback = function()
      pcall(cycle)
    end,
  })

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      stop_failsafe_timer()
      pcall(function()
        M.flush(true)
      end)
    end,
  })

  if uv.new_timer then
    local timer = uv.new_timer()
    timer:start(
      FAILSAFE_TIMER_MS,
      FAILSAFE_TIMER_MS,
      vim.schedule_wrap(function()
        pcall(cycle)
      end)
    )
    active_timer = timer
  end
end

local function notify_status()
  vim.notify(M.statusline(), vim.log.levels.INFO, { title = "KeyCoach" })
end

local function register_commands()
  local commands = {
    KeyCoach = {
      callback = function()
        return M.open()
      end,
      description = "Open KeyCoach recommendations",
    },
    KeyCoachClear = {
      callback = function()
        return M.clear()
      end,
      description = "Delete local KeyCoach evidence after confirmation",
    },
    KeyCoachEnable = {
      callback = function()
        M.enable()
      end,
      description = "Enable KeyCoach tracking",
    },
    KeyCoachMappings = {
      callback = function()
        return M.open_mappings()
      end,
      description = "Open the configured KeyCoach mappings file",
    },
    KeyCoachPause = {
      callback = function()
        M.pause()
        notify_status()
      end,
      description = "Pause KeyCoach tracking",
    },
    KeyCoachResume = {
      callback = function()
        M.resume()
        notify_status()
      end,
      description = "Resume KeyCoach tracking",
    },
    KeyCoachStatus = {
      callback = notify_status,
      description = "Show KeyCoach tracking status",
    },
    KeyCoachUndo = {
      callback = function(options)
        local result, undo_problem = M.undo(options.args)
        if undo_problem then
          vim.notify(
            "KeyCoach could not undo the mapping in " .. mapping_error(undo_problem.message),
            vim.log.levels.WARN,
            { title = "KeyCoach" }
          )
          return
        end
        vim.notify(
          "Commented out:\n" .. result.line .. "\nRestart Neovim to release the key.",
          vim.log.levels.INFO,
          { title = "KeyCoach" }
        )
      end,
      description = "Comment out a KeyCoach-added mapping (default: the last one)",
      nargs = "?",
    },
    KeyCoachReport = {
      callback = function()
        return M.report()
      end,
      description = "Show a weekly report of observed actions and adopted mappings",
    },
    KeyCoachData = {
      callback = function()
        return M.data()
      end,
      description = "Inspect, export, or manage local KeyCoach data",
    },
  }

  for name, command in pairs(commands) do
    local registration = {
      desc = command.description,
      force = true,
    }
    if command.nargs then
      registration.nargs = command.nargs
    end
    vim.api.nvim_create_user_command(name, command.callback, registration)
  end
end

local function refresh_active_dashboard()
  local model = state.active_model
  if not model or not model.refresh then
    return
  end
  local fresh = model.refresh()
  if not fresh then
    return
  end
  model.tracking = fresh.tracking
  model.recommendations = fresh.recommendations
  if model.render then
    model.render()
  end
end

local function rhs_for(action_id)
  local command = type(action_id) == "string" and action_id:match("^command:(.+)$")
  if command and command ~= "" then
    return "<Cmd>" .. command .. "<CR>"
  end
  return nil
end

local function keymap_set_line(candidate)
  return string.format(
    "vim.keymap.set(%q, %q, %q, { desc = %q })",
    candidate.mode,
    candidate.lhs,
    candidate.rhs,
    candidate.opts and candidate.opts.desc or ""
  )
end

local function appender_inventory(snapshot)
  return {
    revision = snapshot.revision,
    complete = snapshot.complete,
    mappings = snapshot.mappings,
    leader = vim.g.mapleader or "\\",
    localleader = vim.g.maplocalleader or "\\",
  }
end

local function apply_mapping_candidate(recommendation, options)
  options = options or {}
  if type(state.mapping_file) ~= "string" or state.mapping_file == "" then
    return nil,
      {
        code = "no_mapping_file",
        message = "Set mapping_file in KeyCoach setup().",
      }
  end

  local target = recommendation.mapping or {}
  local candidate = {
    mode = target.mode,
    lhs = target.lhs,
    rhs = rhs_for(target.action_id),
    opts = { desc = target.desc },
  }
  if not candidate.rhs then
    record_feedback("acknowledged", recommendation.pattern_id, target.lhs)
    M.flush(true)
    return { acknowledged = true }, nil
  end

  if not options.confirmed then
    local ok, choice = pcall(
      vim.fn.confirm,
      string.format("Append %s to %s?", keymap_set_line(candidate), mapping_path()),
      "&Yes\n&No"
    )
    if not ok or choice ~= 1 then
      return nil, { code = "declined", message = "apply declined" }
    end
  end

  local snapshot, snapshot_problem = snapshot_inventory()
  if snapshot_problem then
    return nil, snapshot_problem
  end

  local result, problem = require("keycoach.appender").append(state.mapping_file, candidate, {
    expected_revision = recommendation.inventory_revision,
    current_inventory = function()
      return appender_inventory(snapshot)
    end,
  })
  if problem then
    if problem.code == "mapping_conflict" or problem.code == "stale_inventory" then
      record_feedback("rejected_key", recommendation.pattern_id, target.lhs)
      M.flush(true)
      return { regenerated = true }, nil
    end
    return nil, problem
  end

  local active = pcall(vim.keymap.set, candidate.mode, candidate.lhs, candidate.rhs, candidate.opts)
  record_feedback("accepted", recommendation.pattern_id, target.lhs)
  M.flush(true)
  if not active then
    return nil,
      {
        code = "activation_failed",
        message = "Mapping appended but not active. Check :KeyCoachMappings.",
      }
  end
  vim.notify("Appended and active: " .. result.line, vim.log.levels.INFO, { title = "KeyCoach" })
  return { applied = true, line = result.line }, nil
end

function M.apply(recommendation, options)
  options = options or {}
  if type(recommendation) ~= "table" then
    return nil, { code = "invalid_recommendation", message = "recommendation must be a table" }
  end

  if recommendation.kind == "mapping_candidate" then
    return apply_mapping_candidate(recommendation, options)
  end

  local lhs
  if recommendation.kind == "existing_mapping" then
    lhs = recommendation.mapping and recommendation.mapping.lhs
  end
  record_feedback("acknowledged", recommendation.pattern_id, lhs)
  M.flush(true)
  return { acknowledged = true }, nil
end

local function handle_menu_action(action, recommendation)
  if action == "why" then
    local evidence = recommendation.evidence
    vim.notify(
      string.format(
        "%s · %s",
        recommendation.pattern_id,
        require("keycoach.format").evidence_summary(evidence)
      ),
      vim.log.levels.INFO,
      { title = "KeyCoach" }
    )
    return
  end

  if action == "another_key" then
    record_feedback(
      "rejected_key",
      recommendation.pattern_id,
      recommendation.mapping and recommendation.mapping.lhs
    )
  elseif action == "snooze" then
    record_feedback("snoozed", recommendation.pattern_id)
  elseif action == "exclude" then
    record_feedback("excluded", recommendation.pattern_id)
  end
  M.flush(true)
  refresh_active_dashboard()
end

local function menu_for(recommendation)
  if type(recommendation) ~= "table" then
    return
  end

  local items = {
    { action = "why", label = "Why am I seeing this?" },
    { action = "snooze", label = "Snooze 30 days" },
    { action = "exclude", label = "Never suggest this" },
  }
  if recommendation.kind == "mapping_candidate" then
    table.insert(items, 1, { action = "another_key", label = "Another key" })
  end

  local labels = {}
  for _, item in ipairs(items) do
    table.insert(labels, item.label)
  end

  vim.ui.select(labels, {
    prompt = "KeyCoach: " .. require("keycoach.format").recommendation_title(recommendation),
  }, function(choice)
    if not choice then
      return
    end
    for _, item in ipairs(items) do
      if item.label == choice then
        handle_menu_action(item.action, recommendation)
        return
      end
    end
  end)
end

function M.data_inspect()
  local buffer = vim.api.nvim_create_buf(false, true)
  local contents = require("keycoach.format").pretty_json(state.checkpoint or {})
  vim.api.nvim_buf_set_lines(buffer, 0, -1, false, vim.split(contents, "\n", { plain = true }))
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = buffer })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buffer })
  vim.api.nvim_set_option_value("modifiable", false, { buf = buffer })
  vim.api.nvim_set_option_value("filetype", "json", { buf = buffer })
  vim.api.nvim_win_set_buf(0, buffer)
  local function close()
    vim.api.nvim_buf_delete(buffer, { force = true })
  end
  vim.keymap.set("n", "q", close, { buffer = buffer, nowait = true, silent = true })
  vim.keymap.set("n", "<Esc>", close, { buffer = buffer, nowait = true, silent = true })
end

local function write_export(path)
  local checkpoint, problem = load_checkpoint()
  if not checkpoint then
    vim.notify(
      problem and "KeyCoach could not read its data." or "No KeyCoach evidence to export yet.",
      vim.log.levels.WARN,
      {
        title = "KeyCoach",
      }
    )
    return
  end
  local json = vim.json.encode(checkpoint)
  local expanded = vim.fn.expand(path)
  pcall(vim.fn.mkdir, vim.fn.fnamemodify(expanded, ":h"), "p")
  local file = io.open(expanded, "wb")
  if not file then
    vim.notify(
      "KeyCoach export could not open the chosen path",
      vim.log.levels.ERROR,
      { title = "KeyCoach" }
    )
    return
  end
  local wrote = file:write(json)
  if not file:close() or not wrote then
    vim.notify("KeyCoach could not finish exporting the data.", vim.log.levels.ERROR)
    return
  end
  vim.notify(
    "KeyCoach data exported to " .. vim.fn.fnamemodify(expanded, ":~"),
    vim.log.levels.INFO,
    { title = "KeyCoach" }
  )
end

function M.data_export(path)
  if type(path) ~= "string" or path == "" then
    vim.ui.input(
      { prompt = "Export path: ", default = vim.fn.expand("~/keycoach-export.json") },
      function(chosen)
        if chosen and chosen ~= "" then
          write_export(chosen)
        end
      end
    )
    return
  end
  write_export(path)
end

function M.data_restore(pattern_id)
  if type(pattern_id) ~= "string" or pattern_id == "" then
    local exclusions = {}
    if state.checkpoint then
      for id, suppression in pairs(state.checkpoint.suppressions or {}) do
        if suppression and suppression.excluded then
          table.insert(exclusions, id)
        end
      end
    end
    table.sort(exclusions)
    if #exclusions == 0 then
      vim.notify(
        "KeyCoach has no exclusions to restore.",
        vim.log.levels.INFO,
        { title = "KeyCoach" }
      )
      return
    end
    vim.ui.select(exclusions, { prompt = "Restore an exclusion" }, function(choice)
      if choice then
        record_feedback("restored", choice)
        M.flush(true)
        vim.notify("Exclusion restored for " .. choice, vim.log.levels.INFO, { title = "KeyCoach" })
      end
    end)
    return
  end
  record_feedback("restored", pattern_id)
  M.flush(true)
end

local function data_menu()
  vim.ui.select({
    "Inspect",
    "Export",
    "Restore an exclusion",
    "Delete evidence",
  }, { prompt = "KeyCoach data" }, function(choice)
    if choice == "Inspect" then
      M.data_inspect()
    elseif choice == "Export" then
      M.data_export()
    elseif choice == "Restore an exclusion" then
      M.data_restore()
    elseif choice == "Delete evidence" then
      M.clear()
    end
  end)
end

function M.data(options)
  options = options or {}
  if options.action then
    if options.action == "inspect" then
      M.data_inspect()
    elseif options.action == "export" then
      M.data_export(options.path)
    elseif options.action == "restore" then
      M.data_restore(options.pattern_id)
    elseif options.action == "delete" then
      M.clear({ confirmed = true })
    end
    return
  end
  data_menu()
end

function M.setup(options)
  options = options or {}
  store = require("keycoach.store")
  stop_tracking()
  vim.g.loaded_keycoach = true
  state.options = options

  local data_dir = options.data_dir
    or (options.state_path and vim.fn.fnamemodify(options.state_path, ":h"))
    or (vim.fn.stdpath("data") .. "/keycoach")
  state.data_dir = data_dir
  vim.g.keycoach_data_dir = data_dir
  state.settings_path = options.settings_path or (data_dir .. "/settings.json")
  state.state_path = options.state_path or (data_dir .. "/checkpoint.json")
  state.mapping_file = options.mapping_file

  state.retention_days = options.retention_days or DEFAULT_RETENTION_DAYS
  state.session_idle_ms = (options.session_idle_minutes or DEFAULT_SESSION_IDLE_MINUTES) * 60000
  state.cycle_interval_ms = options.cycle_interval_ms or CYCLE_MIN_INTERVAL_MS
  state.max_pending = options.max_pending or MAX_BUFFERED_OBSERVATIONS

  if type(options.now_ms) == "function" then
    state.now_fn = options.now_ms
  else
    state.now_fn = nil
    local sec, usec = uv.gettimeofday()
    state.wall_anchor_ms = sec * 1000 + math.floor(usec / 1000)
    state.wall_anchor_hrtime = monotonic_ms()
  end

  local checkpoint, checkpoint_problem = load_checkpoint()
  if checkpoint_problem then
    vim.notify(
      "KeyCoach could not read its data. Repair the checkpoint or use :KeyCoachClear.",
      vim.log.levels.WARN,
      { title = "KeyCoach" }
    )
  end
  state.checkpoint = checkpoint or nil
  state.recommendations = {}
  state.ready_count = 0
  state.pending = {}
  state.feedback = {}
  state.feedback_seq = 0
  state.session = 0
  state.last_observation_ms = nil
  state.last_cycle_ms = nil
  state.active_model = nil
  state.mapping_labels = {}

  local settings = load_settings()
  local stored_refusal = settings.consent == false
  if type(settings.mapping_file) == "string" and not state.mapping_file then
    state.mapping_file = settings.mapping_file
  end
  if type(state.mapping_file) ~= "string" or state.mapping_file == "" then
    state.mapping_file = vim.fn.stdpath("config") .. "/lua/keycoach_mappings.lua"
  end

  warn_mapping_file_problems(state.mapping_file)
  if not stored_refusal then
    load_mapping_file()
  end

  register_commands()
  setup_cycle_triggers()

  if options.enabled == false or stored_refusal then
    state.consent = false
    state.tracking = "disabled"
    return M
  end

  state.consent = true
  state.tracking = "tracking"
  save_settings()
  start_tracking()
  return M
end

function M.status()
  return {
    tracking = state.tracking,
    ready_count = state.ready_count,
    pending_count = #state.pending,
  }
end

function M.statusline()
  if state.tracking == "tracking" then
    return state.ready_count > 0 and ("KC " .. state.ready_count) or "KC on"
  end

  if state.tracking == "paused" then
    return "KC paused"
  end

  return "KC off"
end

function M.pause()
  if state.tracking == "tracking" then
    stop_tracking()
    state.tracking = "paused"
  end

  return state.tracking == "paused"
end

function M.resume()
  if state.tracking == "paused" then
    state.tracking = "tracking"
    start_tracking()
  end

  return state.tracking == "tracking"
end

function M.enable()
  state.consent = true
  save_settings()
  state.tracking = "tracking"
  start_tracking()
  notify_status()
  return true
end

function M.open()
  if state.tracking ~= "tracking" and state.tracking ~= "paused" then
    vim.notify(
      "KeyCoach is disabled. Run :KeyCoachEnable to turn it on.",
      vim.log.levels.INFO,
      { title = "KeyCoach" }
    )
    return nil
  end

  if state.tracking == "tracking" then
    M.flush(true)
  end

  local model = {
    tracking = state.tracking,
    action_label = function(action)
      return require("keycoach.format").action_label(action, state.mapping_labels)
    end,
    recommendations = state.recommendations or {},
    refresh = function()
      if state.tracking == "tracking" then
        M.flush(true)
      end
      return {
        tracking = state.tracking,
        recommendations = state.recommendations or {},
      }
    end,
    on_apply = function(recommendation)
      local _, problem = M.apply(recommendation)
      if problem and problem.code ~= "declined" then
        local reason = problem.message or "Could not apply the recommendation."
        if problem.code == "invalid_lua" then
          reason = "Invalid Lua in " .. mapping_error(reason)
        elseif problem.path == state.mapping_file then
          reason = mapping_error(reason)
        end
        vim.notify("KeyCoach: " .. reason, vim.log.levels.WARN, { title = "KeyCoach" })
      end
      refresh_active_dashboard()
    end,
    on_menu = function(recommendation)
      menu_for(recommendation)
    end,
  }
  state.active_model = model
  return require("keycoach.dashboard").open(model)
end

function M.open_mappings()
  if type(state.mapping_file) ~= "string" or state.mapping_file == "" then
    vim.notify("Set mapping_file in KeyCoach setup().", vim.log.levels.WARN, {
      title = "KeyCoach",
    })
    return nil
  end
  vim.cmd("edit " .. vim.fn.fnameescape(state.mapping_file))
end

function M.undo(lhs)
  if type(state.mapping_file) ~= "string" or state.mapping_file == "" then
    return nil, { code = "no_mapping_file", message = "No KeyCoach mappings file configured." }
  end
  local result, remove_problem = require("keycoach.appender").remove(state.mapping_file, lhs)
  if remove_problem then
    return nil, remove_problem
  end

  lhs = result.lhs
  if type(state.checkpoint) == "table" then
    for pattern_id, entry in pairs(state.checkpoint.accepted or {}) do
      if entry.lhs == lhs then
        record_feedback("rejected_key", pattern_id, lhs)
        break
      end
    end
    if state.tracking == "tracking" or state.tracking == "paused" then
      M.flush(true)
    end
  end

  return result, nil
end

function M.report()
  local report = require("keycoach.report")
  return report.open(report.lines(state.checkpoint, now_ms(), state.mapping_labels))
end

function M.clear(options)
  options = options or {}
  if not options.confirmed then
    local ok, choice = pcall(vim.fn.confirm, "Delete all KeyCoach evidence?", "&Yes\n&No")
    if not ok or choice ~= 1 then
      return false
    end
  end

  local deleted, problem = store.with_lock(state.state_path, function()
    return store.delete(state.state_path)
  end)
  if not deleted or problem then
    return false
  end

  state.checkpoint = nil
  state.recommendations = {}
  state.ready_count = 0
  state.pending = {}
  state.feedback = {}
  state.session = 0
  if state.collector then
    state.collector_options.session = next_session()
  end
  state.last_observation_ms = nil
  state.last_cycle_ms = nil

  vim.notify("KeyCoach evidence deleted.", vim.log.levels.INFO, { title = "KeyCoach" })
  return true
end

function M.inspect()
  return {
    checkpoint = state.checkpoint,
    recommendations = state.recommendations or {},
    settings = {
      consent = state.consent,
      mapping_file = state.mapping_file,
    },
    status = M.status(),
  }
end

return M
