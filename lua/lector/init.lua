-- SPDX-License-Identifier: MIT

local M = {}
local unpack_values = unpack or table.unpack
local completion_module = require("lector.completion")
local context_menu_module = require("lector.context_menu")
local edits_module = require("lector.edits")
local editor = require("lector.editor")
local menus_module = require("lector.menus")
local policy = require("lector.policy")
local protocol = require("lector.protocol")
local completion
local edits
local providers_module = require("lector.providers")
local providers
local transient_output_module = require("lector.transient_output")
local transient_output
local menu_is_open

local character_at_cursor = editor.character_at_cursor
local character_distance = editor.character_distance
local changedtick = editor.changedtick
local fold_line_count = editor.fold_line_count
local normalize_speech = protocol.normalize
local snapshot = editor.snapshot
local spoken_character = editor.spoken_character
local spoken_deletion = editor.spoken_deletion
local visual_selection_summary = editor.visual_selection_summary
local word_at = editor.word_at
local word_at_or_after = editor.word_at_or_after
local floating_window_scan_interval_ms = 50
local floating_window_scan_duration_ms = 1000
local floating_window_stable_scans = 2
local group_name = "LectorApplicationAccessibility"
local instance_registry = debug.getregistry()
local instance_registry_key = "lector.nvim.active_instance"
local user_command_names = {
  "LectorSay",
  "LectorAccessibilityEnable",
  "LectorAccessibilityDisable",
  "LectorCompletionDocumentation",
  "LectorDiagnostic",
  "LectorStatus",
}

local function pack_values(...)
  return { n = select("#", ...), ... }
end

local state = {
  enabled = false,
  active = false,
  automatic_reading = false,
  options = {},
  windows = {},
  text_windows = {},
  known_windows = {},
  floating_window_announcements = {},
  command_lines = {},
  command_line_active = false,
  command_line_level = 0,
  pending_command_line_announcements = {},
  pending_insert_diagnostics = {},
  suppress_next_cursor = nil,
  last_mode = nil,
  last_buffer_announcement = nil,
  terminal_fallback = false,
  terminal_command_line = false,
  command_output_fallback = false,
  semantic_native_prompt = false,
  discard_pending_messages = false,
  suppress_prompt_mode_return = nil,
  last_spelling = nil,
  diagnostic_announcements = {},
  recent_list_destination = nil,
  list_selections = {},
  fold_observation_generation = 0,
  input_namespace = nil,
  message_history = nil,
  message_poll_scheduled = false,
  buffer_announcement_generation = 0,
  cursor_announcement_generation = 0,
  window_scan_generation = 0,
  speech_generation = 0,
  lifecycle_generation = 0,
  deferred_timers = {},
  ui_originals = {},
  ui_wrappers = {},
  ui_transactions = {},
  semantic_ui_transactions = {},
}

local defaults = {
  announce_buffers = true,
  announce_cursor = true,
  announce_deletions = true,
  announce_diagnostics = true,
  announce_modes = true,
  announce_messages = true,
  announce_floating_windows = true,
  announce_command_line = true,
  announce_value_changes = true,
  announce_puts = true,
  announce_folds = true,
  announce_search = true,
  announce_quickfix = true,
  announce_recording = true,
  announce_spelling = true,
  announce_completions = true,
  announce_popup_menus = true,
  completion_include_kind = true,
  completion_include_source = true,
  completion_include_position = true,
}

local menus = menus_module.new({
  enabled = function() return state.enabled end,
  options = function() return state.options end,
  say = function(text) return M.say(text) end,
})

local function send_speech(text, entering_link, links)
  if not state.active then
    return false
  end
  local sent = (entering_link and protocol.say_link or protocol.say)(text, links)
  if sent then
    state.speech_generation = state.speech_generation + 1
  end
  return sent
end

local function send_line(current)
  if not state.active then
    return false
  end
  local sent
  if current.line:match("^%s*$") then
    sent = protocol.blank_line(current.indentation)
  else
    local links = protocol.supports_inline_links() and editor.line_links(current) or nil
    sent = protocol.line(current.line, current.indentation, links)
  end
  if sent then
    state.speech_generation = state.speech_generation + 1
  end
  return sent
end

local function current_window_config()
  local ok_window, window = pcall(vim.api.nvim_get_current_win)
  if not ok_window then
    return {}
  end
  local ok_config, config = pcall(vim.api.nvim_win_get_config, window)
  return ok_config and type(config) == "table" and config or {}
end

local function editor_owns_current_context(buftype)
  local ok_mode, current_mode = pcall(vim.api.nvim_get_mode)
  local mode = ok_mode and current_mode and current_mode.mode or ""
  return policy.editor_owns({
    mode = mode,
    buftype = buftype or "",
    terminal = buftype == "terminal",
    window_config = current_window_config(),
    command_line_active = state.command_line_active,
    menu_active = menu_is_open and menu_is_open() or false,
    ui_transaction = next(state.ui_transactions) ~= nil,
  })
end

-- A temporary editor handoff restores both reading policies within the same
-- session. Only ending ownership invalidates the token and rearms Lector's
-- activation announcement.
local function yield_reading()
  if state.active then
    protocol.send("set;auto=1;cursor=1")
  end
  state.active = false
  state.automatic_reading = false
end

local function activate_semantic_policy(force, reassert)
  if not state.enabled or next(state.ui_transactions) ~= nil then
    return false
  end
  state.command_output_fallback = false
  local ok, buftype = pcall(vim.api.nvim_get_option_value, "buftype", {
    buf = vim.api.nvim_get_current_buf(),
  })
  if ok and buftype == "terminal" then
    if state.terminal_command_line then
      if state.active and not state.automatic_reading and not reassert then
        return true
      end
      local sent = protocol.send("set;auto=0;cursor=0")
      state.active = sent
      state.automatic_reading = false
      return sent
    end
    if not state.terminal_fallback then
      state.terminal_fallback = true
      state.last_buffer_announcement = nil
    end
    M.deactivate()
    return false
  end
  state.terminal_fallback = false
  if not force and not editor_owns_current_context(ok and buftype or "") then
    yield_reading()
    return false
  end
  if state.active and not state.automatic_reading and not reassert then
    return true
  end
  local sent = protocol.send("set;auto=0;cursor=0")
  state.active = sent
  state.automatic_reading = false
  return sent
end

function M.activate()
  return activate_semantic_policy(false)
end

function M.deactivate()
  protocol.send("end")
  protocol.reset_capabilities()
  state.active = false
  state.automatic_reading = false
end

local function yield_automatic_reading()
  if not state.active then
    return false
  end
  if state.automatic_reading then
    return true
  end
  local sent = protocol.send("set;auto=1;cursor=0")
  if sent then
    state.automatic_reading = true
  end
  return sent
end

local function begin_automatic_output_fallback()
  if not state.options.announce_messages then
    return false
  end
  state.command_output_fallback = true
  return yield_automatic_reading()
end

local function native_text_prompt_active()
  local ok, command_type = pcall(vim.fn.getcmdtype)
  return ok and command_type == "-"
end

function M.say(text, links)
  if not M.activate() then
    return false
  end
  return send_speech(text, false, links)
end

local function lifecycle_is_current(generation)
  return state.enabled and generation == state.lifecycle_generation
end

local function cancel_deferred_timers()
  for timer in pairs(state.deferred_timers) do
    pcall(timer.stop, timer)
    local ok, closing = pcall(timer.is_closing, timer)
    if not ok or not closing then
      pcall(timer.close, timer)
    end
  end
  state.deferred_timers = {}
end

local function defer_tracked(callback, timeout)
  local timer
  timer = vim.defer_fn(function()
    state.deferred_timers[timer] = nil
    callback()
  end, timeout)
  state.deferred_timers[timer] = true
  return timer
end

local context_menu = context_menu_module.new({
  activate = function() return M.activate() end,
  deactivate = yield_reading,
  enabled = function() return state.enabled end,
  input = function(keys) return vim.api.nvim_input(keys) end,
  menus = menus,
  options = function() return state.options end,
  say = function(text) return M.say(text) end,
  suppress_cursor = function(timeout)
    local suppression = {}
    state.suppress_next_cursor = suppression
    defer_tracked(function()
      if state.suppress_next_cursor == suppression then
        state.suppress_next_cursor = nil
      end
    end, timeout)
  end,
})

completion = completion_module.new({
  defer = defer_tracked,
  enabled = function() return state.enabled end,
  lifecycle_generation = function() return state.lifecycle_generation end,
  lifecycle_is_current = lifecycle_is_current,
  menus = menus,
  options = function() return state.options end,
})

menu_is_open = function()
  return menus:is_open()
end

function M.update_menu(menu)
  return menus:update(menu)
end

function M.close_menu(id)
  return menus:close(id)
end

function M.read_menu_documentation(id)
  return menus:read_documentation(id)
end

local function close_all_menus()
  context_menu:reset()
  completion:reset()
  menus:reset()
end

local ui_callback_positions = {
  input = 2,
  select = 3,
}

local begin_semantic_ui_transaction

local function restore_ui_function(name)
  local wrapper = state.ui_wrappers[name]
  if wrapper and vim.ui and vim.ui[name] == wrapper then
    vim.ui[name] = state.ui_originals[name]
  end
  state.ui_originals[name] = nil
  state.ui_wrappers[name] = nil
end

local function restore_ui_functions()
  for name in pairs(ui_callback_positions) do
    restore_ui_function(name)
  end
end

local function finish_ui_transaction(transaction)
  if not state.ui_transactions[transaction] then
    return
  end
  state.ui_transactions[transaction] = nil
  if not next(state.ui_transactions) and state.enabled then
    M.activate()
  end
end

local function finish_semantic_ui_transaction(transaction)
  if not state.semantic_ui_transactions[transaction] then
    return
  end
  state.semantic_ui_transactions[transaction] = nil
  if next(state.semantic_ui_transactions) or not state.enabled then
    return
  end
  local lifecycle_generation = state.lifecycle_generation
  vim.schedule(function()
    if lifecycle_is_current(lifecycle_generation) then
      M.activate()
    end
  end)
end

local function install_ui_function(name, callback_position)
  restore_ui_function(name)
  if not vim.ui or type(vim.ui[name]) ~= "function" then
    return
  end
  local original = vim.ui[name]
  local wrapper = function(...)
    local arguments = pack_values(...)
    local callback = arguments[callback_position]
    if not state.enabled or type(callback) ~= "function" then
      return original(unpack_values(arguments, 1, arguments.n))
    end

    local semantic_transaction = begin_semantic_ui_transaction
      and begin_semantic_ui_transaction(name, arguments)
      or nil
    if semantic_transaction then
      local completed = false
      arguments[callback_position] = function(...)
        if not completed then
          completed = true
          finish_semantic_ui_transaction(semantic_transaction)
        end
        return callback(...)
      end
      local results = pack_values(pcall(
        original,
        unpack_values(arguments, 1, arguments.n)
      ))
      if not results[1] then
        if not completed then
          completed = true
          finish_semantic_ui_transaction(semantic_transaction)
        end
        error(results[2], 0)
      end
      return unpack_values(results, 2, results.n)
    end

    local transaction = {}
    state.ui_transactions[transaction] = true
    close_all_menus()
    yield_reading()

    arguments[callback_position] = function(...)
      finish_ui_transaction(transaction)
      return callback(...)
    end
    local results = pack_values(pcall(
      original,
      unpack_values(arguments, 1, arguments.n)
    ))
    if not results[1] then
      finish_ui_transaction(transaction)
      error(results[2], 0)
    end
    return unpack_values(results, 2, results.n)
  end
  state.ui_originals[name] = original
  state.ui_wrappers[name] = wrapper
  vim.ui[name] = wrapper
end

local function install_ui_functions()
  for name, callback_position in pairs(ui_callback_positions) do
    install_ui_function(name, callback_position)
  end
end

local function ensure_ui_functions()
  for name, callback_position in pairs(ui_callback_positions) do
    if not state.ui_wrappers[name]
      or not vim.ui
      or vim.ui[name] ~= state.ui_wrappers[name]
    then
      install_ui_function(name, callback_position)
    end
  end
end

local function remember(current)
  if current then
    state.windows[current.window] = current
  end
end

local function remember_text(current)
  if current then
    state.text_windows[current.window] = current
  end
end

edits = edits_module.new({
  activate = function() return M.activate() end,
  changed_region_matches_register = editor.changed_region_matches_register,
  changedtick = changedtick,
  character_at_cursor = character_at_cursor,
  command_line_active = function() return state.command_line_active end,
  current_register = editor.current_register,
  lifecycle_generation = function() return state.lifecycle_generation end,
  lifecycle_is_current = lifecycle_is_current,
  line_change = editor.line_change,
  menu_is_open = menu_is_open,
  numeric_value_at_or_after = editor.numeric_value_at_or_after,
  options = function() return state.options end,
  remember = remember,
  remember_text = remember_text,
  send_line = send_line,
  send_speech = send_speech,
  snapshot = snapshot,
  spoken_deletion = spoken_deletion,
  text_windows = function() return state.text_windows end,
  word_at_or_after = word_at_or_after,
})

local function announce_closed_fold(current)
  if not state.options.announce_folds then
    return
  end
  local count = fold_line_count(current)
  if count then
    send_speech("folded, " .. count .. (count == 1 and " line" or " lines"))
  end
end

local function spell_error_at_cursor(current)
  if not state.options.announce_spelling then
    return nil
  end
  local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
  if mode == "i" or mode == "R" or mode == "c" or mode == "t" then
    return nil
  end
  local ok_spell, spell = pcall(vim.api.nvim_get_option_value, "spell", {
    win = current.window,
  })
  if not ok_spell or not spell then
    return nil
  end

  local view = vim.fn.winsaveview()
  local ok, result = pcall(vim.fn.spellbadword)
  local found_cursor = vim.api.nvim_win_get_cursor(current.window)
  pcall(vim.fn.winrestview, view)
  if not ok or type(result) ~= "table" or type(result[1]) ~= "string" then
    return nil
  end
  local word = result[1]
  local kind = result[2]
  if word == "" or found_cursor[1] ~= current.row then
    return nil
  end
  local start_column = found_cursor[2]
  if current.column < start_column or current.column >= start_column + #word then
    return nil
  end
  return {
    key = table.concat(
      { current.window, current.buffer, current.row, start_column, word, kind },
      "\0"
    ),
    word = word,
    kind = kind,
  }
end

local function announce_spelling(current, spelling)
  spelling = spelling or spell_error_at_cursor(current)
  if not spelling then
    state.last_spelling = nil
    return false
  end
  if state.last_spelling == spelling.key then
    return false
  end
  state.last_spelling = spelling.key
  local labels = {
    bad = "misspelled",
    caps = "capitalization",
    rare = "rare word",
    ["local"] = "regional spelling",
  }
  send_speech((labels[spelling.kind] or "spelling") .. ", " .. spelling.word)
  return true
end

local function spelling_suggestion_limit()
  local limit = math.max(1, (tonumber(vim.o.lines) or 3) - 2)
  local ok, option = pcall(vim.api.nvim_get_option_value, "spellsuggest", {})
  if not ok or type(option) ~= "string" then
    return limit
  end
  for item in option:gmatch("[^,]+") do
    local configured = tonumber(item)
    if configured then
      limit = math.min(limit, math.max(1, math.floor(configured)))
      break
    end
  end
  return limit
end

local function visual_spelling_text(mode)
  local kind = type(mode) == "string" and mode:sub(1, 1) or ""
  if kind ~= "v"
    and kind ~= "V"
    and kind ~= "s"
    and kind ~= "S"
    and kind ~= "\22"
    and kind ~= "\19"
  then
    return nil
  end
  local ok, region = pcall(
    vim.fn.getregion,
    vim.fn.getpos("v"),
    vim.fn.getpos("."),
    { type = kind }
  )
  if not ok or type(region) ~= "table" or #region == 0 then
    return nil
  end
  return table.concat(region, "\n")
end

local function announce_spelling_suggestions(mode)
  if not state.options.announce_spelling then
    return false
  end
  local ok_spell, spell = pcall(vim.api.nvim_get_option_value, "spell", {
    win = vim.api.nvim_get_current_win(),
  })
  if not ok_spell or not spell then
    return false
  end

  local current = snapshot()
  if not current then
    return false
  end
  local spelling = spell_error_at_cursor(current)
  local word = visual_spelling_text(mode)
    or (spelling and spelling.word)
    or word_at_or_after(current.line, current.column)
  if not word or word == "" then
    return false
  end

  local ok_suggestions, suggestions = pcall(
    vim.fn.spellsuggest,
    word,
    spelling_suggestion_limit(),
    spelling and spelling.kind == "caps"
  )
  if not ok_suggestions or type(suggestions) ~= "table" then
    return false
  end

  if #suggestions == 0 then
    return M.say("no spelling suggestions for " .. word)
  end
  local parts = { "Change " .. word .. " to" }
  for index, suggestion in ipairs(suggestions) do
    table.insert(parts, index .. ", " .. tostring(suggestion))
  end
  table.insert(parts, "Type a number and Enter, or q to cancel")
  return M.say(table.concat(parts, ". "))
end

local function spelling_select_announcement(items, options)
  if type(items) ~= "table" or type(options) ~= "table" then
    return nil
  end
  local prompt = normalize_speech(options.prompt) or "Spelling suggestions"
  local word = prompt:match('^Change%s+"(.-)"%s+to:?$')
  if word then
    prompt = "Change " .. word .. " to"
  else
    prompt = prompt:gsub(":$", "")
  end
  local parts = { prompt }
  for index, item in ipairs(items) do
    local label = type(item) == "table" and item.word or nil
    if not label and type(options.format_item) == "function" then
      local ok, formatted = pcall(options.format_item, item)
      label = ok and formatted or nil
    end
    if not label and type(item) ~= "table" then
      label = tostring(item)
    end
    label = normalize_speech(label)
    if label then
      table.insert(parts, index .. ", " .. label)
    end
  end
  if #parts == 1 then
    return nil
  end
  table.insert(parts, "Choose an item, or cancel")
  return table.concat(parts, ". ")
end

begin_semantic_ui_transaction = function(name, arguments)
  local options = arguments[2]
  if name ~= "select"
    or not state.options.announce_spelling
    or type(options) ~= "table"
    or options.kind ~= "spell"
  then
    return nil
  end

  if not state.semantic_native_prompt then
    local announcement = spelling_select_announcement(arguments[1], options)
    if not announcement or not M.say(announcement) then
      return nil
    end
  end
  state.semantic_native_prompt = false
  local transaction = {}
  state.semantic_ui_transactions[transaction] = true
  return transaction
end

transient_output = transient_output_module.new({
  begin_output = function(command, mode)
    if command == "z=" and announce_spelling_suggestions(mode) then
      local prompt = {}
      state.semantic_native_prompt = prompt
      vim.schedule(function()
        if state.semantic_native_prompt == prompt
          and not state.command_line_active
        then
          state.semantic_native_prompt = false
        end
      end)
      return true
    end
    state.semantic_native_prompt = false
    return begin_automatic_output_fallback()
  end,
})

local function get_list_info(kind)
  local what = {
    id = 0,
    idx = 0,
    size = 0,
    items = 0,
    title = 0,
    changedtick = 0,
  }
  local ok, info
  if kind == "location" then
    ok, info = pcall(vim.fn.getloclist, 0, what)
  else
    ok, info = pcall(vim.fn.getqflist, what)
  end
  if not ok or type(info) ~= "table" or tonumber(info.id) == 0 then
    return nil
  end
  return info
end

local function list_entry_announcement(info, index)
  local items = info and info.items
  local item = type(items) == "table" and items[index] or nil
  if type(item) ~= "table" then
    return nil
  end
  local parts = {}
  local title = normalize_speech(info.title)
  if title then
    table.insert(parts, title)
  end
  local types = {
    E = "error",
    W = "warning",
    I = "information",
    N = "note",
  }
  local item_type = types[item.type]
  if item_type then
    table.insert(parts, item_type)
  end
  local text = normalize_speech(item.text)
  if text then
    table.insert(parts, text)
  end
  local buffer = tonumber(item.bufnr) or 0
  if buffer > 0 and vim.api.nvim_buf_is_valid(buffer) then
    local name = vim.api.nvim_buf_get_name(buffer)
    if name ~= "" then
      table.insert(parts, vim.fn.fnamemodify(name, ":t"))
    end
  end
  local line = tonumber(item.lnum) or 0
  if line > 0 then
    table.insert(parts, "line " .. line)
  end
  local column = tonumber(item.col) or 0
  if column > 0 then
    table.insert(parts, "column " .. column)
  end
  local size = tonumber(info.size) or #items
  table.insert(parts, index .. " of " .. size)
  return table.concat(parts, ", "), item
end

local function current_list_window_kind(current)
  local ok_filetype, filetype = pcall(vim.api.nvim_get_option_value, "filetype", {
    buf = current.buffer,
  })
  if not ok_filetype or filetype ~= "qf" then
    return nil
  end
  local ok, info = pcall(vim.fn.getwininfo, current.window)
  local window_info = ok and type(info) == "table" and info[1] or nil
  return window_info and window_info.loclist == 1 and "location" or "quickfix"
end

local function announce_list_window_entry(current)
  if not state.options.announce_quickfix then
    return false
  end
  local kind = current_list_window_kind(current)
  if not kind then
    return false
  end
  local info = get_list_info(kind)
  local announcement = info and list_entry_announcement(info, current.row) or nil
  if not announcement then
    return false
  end
  send_speech(announcement)
  return true
end

local function list_item_matches_current(item, current)
  if type(item) ~= "table" then
    return false
  end
  local buffer = tonumber(item.bufnr) or 0
  local line = tonumber(item.lnum) or 0
  return buffer == current.buffer and (line == 0 or line == current.row)
end

local function announce_selected_list_destination(current)
  if not state.options.announce_quickfix or current_list_window_kind(current) then
    return false
  end
  for _, kind in ipairs({ "location", "quickfix" }) do
    local info = get_list_info(kind)
    local index = info and tonumber(info.idx) or 0
    local item = info and type(info.items) == "table" and info.items[index] or nil
    if index > 0 and list_item_matches_current(item, current) then
      local scope = kind == "location" and (kind .. ":" .. current.window) or kind
      local signature = table.concat({
        info.id or 0,
        info.changedtick or 0,
        index,
      }, ":")
      if state.list_selections[scope] ~= signature then
        state.list_selections[scope] = signature
        local announcement = list_entry_announcement(info, index)
        if announcement then
          local recent = {
            window = current.window,
            buffer = current.buffer,
            row = current.row,
          }
          state.recent_list_destination = recent
          vim.schedule(function()
            if state.recent_list_destination == recent then
              state.recent_list_destination = nil
            end
          end)
          state.discard_pending_messages = true
          send_speech(announcement)
          return true
        end
      end
    end
  end
  return false
end

local function is_recent_list_destination(current)
  local recent = state.recent_list_destination
  return recent
    and recent.window == current.window
    and recent.buffer == current.buffer
    and recent.row == current.row
end

local function schedule_fold_observation()
  if not state.options.announce_folds then
    return
  end
  state.fold_observation_generation = state.fold_observation_generation + 1
  local generation = state.fold_observation_generation
  vim.schedule(function()
    if not state.enabled or generation ~= state.fold_observation_generation then
      return
    end
    local current = snapshot()
    if not current then
      return
    end
    local previous = state.windows[current.window]
    if not previous or previous.buffer ~= current.buffer or previous.row ~= current.row then
      return
    end
    if previous.fold_start == current.fold_start and previous.fold_end == current.fold_end then
      return
    end
    M.activate()
    if current.fold_start >= 0 then
      local count = fold_line_count(current)
      send_speech("fold closed, " .. count .. (count == 1 and " line" or " lines"))
    elseif previous.fold_start >= 0 then
      send_speech("fold opened")
    end
    remember(current)
  end)
end

function M.announce_status()
  if not M.activate() then
    return false
  end
  local current = snapshot()
  if not current then
    return false
  end
  local name = vim.api.nvim_buf_get_name(current.buffer)
  name = name == "" and "unnamed buffer" or vim.fn.fnamemodify(name, ":t")
  local parts = { name }
  local function option(name_, scope)
    local ok, value = pcall(vim.api.nvim_get_option_value, name_, scope)
    return ok and value or nil
  end
  if option("modified", { buf = current.buffer }) then
    table.insert(parts, "modified")
  end
  if option("readonly", { buf = current.buffer }) then
    table.insert(parts, "read only")
  elseif option("modifiable", { buf = current.buffer }) == false then
    table.insert(parts, "not modifiable")
  end
  table.insert(parts, "line " .. current.row .. " of " .. current.line_count)
  local prefix = current.line:sub(1, current.column)
  table.insert(parts, "column " .. (vim.fn.strchars(prefix, true) + 1))
  local fold_count = fold_line_count(current)
  if fold_count then
    table.insert(parts, "folded, " .. fold_count .. (fold_count == 1 and " line" or " lines"))
  end
  local selection = visual_selection_summary(current)
  if selection then
    table.insert(parts, selection)
  end
  return send_speech(table.concat(parts, ", "))
end

local function diagnostic_severity_name(severity)
  local name = vim.diagnostic.severity[severity]
  if type(name) ~= "string" then
    return "diagnostic"
  end
  name = name:lower()
  if name == "warn" then
    return "warning"
  end
  if name == "info" then
    return "information"
  end
  return name
end

local function diagnostic_contains_cursor(diagnostic, current)
  local row = current.row - 1
  local column = current.column
  local first_row = tonumber(diagnostic.lnum) or 0
  local last_row = tonumber(diagnostic.end_lnum) or first_row
  if row < first_row or row > last_row then
    return false
  end

  local first_column = tonumber(diagnostic.col) or 0
  local last_column = tonumber(diagnostic.end_col)
  if first_row == last_row then
    if row ~= first_row then
      return false
    end
    if not last_column or last_column <= first_column then
      return column == first_column
    end
    return column >= first_column and column < last_column
  end
  if row == first_row and column < first_column then
    return false
  end
  if row == last_row and last_column and column >= last_column then
    return false
  end
  return true
end

local function prefer_diagnostic(selected, candidate)
  if not selected then
    return candidate
  end
  local selected_severity = tonumber(selected.severity) or math.huge
  local candidate_severity = tonumber(candidate.severity) or math.huge
  if candidate_severity ~= selected_severity then
    return candidate_severity < selected_severity and candidate or selected
  end
  local selected_column = tonumber(selected.col) or 0
  local candidate_column = tonumber(candidate.col) or 0
  return candidate_column < selected_column and candidate or selected
end

local function diagnostic_at_cursor_or_line(current, diagnostics, cursor_only)
  diagnostics = diagnostics
    or vim.diagnostic.get(current.buffer, { lnum = current.row - 1 })
  local selected_at_cursor
  local selected_on_line
  local count = 0
  local row = current.row - 1
  for _, diagnostic in ipairs(diagnostics or {}) do
    local first_row = tonumber(diagnostic.lnum) or 0
    local last_row = tonumber(diagnostic.end_lnum) or first_row
    if row >= first_row and row <= last_row then
      count = count + 1
      selected_on_line = prefer_diagnostic(selected_on_line, diagnostic)
      if diagnostic_contains_cursor(diagnostic, current) then
        selected_at_cursor = prefer_diagnostic(selected_at_cursor, diagnostic)
      end
    end
  end
  if selected_at_cursor then
    return selected_at_cursor, count, true
  end
  if cursor_only then
    return nil, count, false
  end
  return selected_on_line, count, false
end

local function diagnostic_identity(diagnostic)
  return table.concat({
    diagnostic.namespace or "",
    diagnostic.lnum or 0,
    diagnostic.col or 0,
    diagnostic.end_lnum or diagnostic.lnum or 0,
    diagnostic.end_col or diagnostic.col or 0,
    diagnostic.severity or "",
    diagnostic.source or "",
    diagnostic.code or "",
    diagnostic.message or "",
  }, "\0")
end

local function diagnostic_announcement(diagnostic, count, detailed)
  local parts = {
    diagnostic_severity_name(diagnostic.severity),
    tostring(diagnostic.message or "diagnostic"),
  }
  if detailed then
    local source = normalize_speech(diagnostic.source)
    if source then
      table.insert(parts, source)
    end
    if type(diagnostic.code) == "string" or type(diagnostic.code) == "number" then
      table.insert(parts, "code " .. diagnostic.code)
    end
  end
  if count > 1 then
    table.insert(parts, (count - 1) .. " more")
  end
  return table.concat(parts, ", ")
end

local function announce_current_line_diagnostic(current, diagnostics, options)
  options = options or {}
  if not options.ignore_option and not state.options.announce_diagnostics then
    return false
  end
  local diagnostic, count, at_cursor = diagnostic_at_cursor_or_line(
    current,
    diagnostics,
    options.cursor_only
  )
  if not diagnostic then
    state.diagnostic_announcements[current.window] = nil
    if options.force then
      return send_speech("no diagnostic")
    end
    return false
  end
  local announcement = diagnostic_announcement(diagnostic, count, options.detailed)
  local key = table.concat({
    current.buffer,
    diagnostic_identity(diagnostic),
    at_cursor and "cursor" or "line",
  }, "\0")
  if not options.force and state.diagnostic_announcements[current.window] == key then
    return false
  end
  state.diagnostic_announcements[current.window] = key
  send_speech(announcement)
  return true
end

function M.announce_current_diagnostic()
  if not M.activate() then
    return false
  end
  local current = snapshot()
  if not current then
    return false
  end
  return announce_current_line_diagnostic(current, nil, {
    detailed = true,
    force = true,
    ignore_option = true,
  })
end

local function announce_cursor(event)
  M.activate()
  local current = snapshot()
  if not current then
    providers:clear_navigation()
    return
  end
  -- A coalesced CursorMoved can belong to an earlier action. The provider
  -- observer retains a newer unchanged navigation until its failure check.
  local deferred_navigation = providers:cursor_navigation(current)
  if state.suppress_next_cursor then
    state.suppress_next_cursor = nil
    remember(current)
    providers:refresh_navigation(deferred_navigation)
    return
  end
  if edits:consume_cursor_suppression(current) then
    remember(current)
    providers:refresh_navigation(deferred_navigation)
    return
  end
  if menu_is_open() then
    remember(current)
    providers:refresh_navigation(deferred_navigation)
    return
  end
  local announced_list_destination = announce_selected_list_destination(current)
  local spelling = spell_error_at_cursor(current)
  local new_spelling = spelling and state.last_spelling ~= spelling.key
  local previous = state.windows[current.window]
  local unchanged_buffer = previous
    and (previous.changedtick == nil
      or current.changedtick == nil
      or previous.changedtick == current.changedtick)
  if not announced_list_destination
    and state.options.announce_cursor
    and previous
    and previous.buffer == current.buffer
    and unchanged_buffer
  then
    if previous.row ~= current.row then
      if not announce_list_window_entry(current) then
        send_line(current)
      end
      announce_closed_fold(current)
    elseif previous.column ~= current.column then
      if not new_spelling then
        local distance = character_distance(current.line, current.column, previous.column)
        local entering_link = editor.entered_url(previous, current)
        if distance > 1 and current.word and current.word_start ~= previous.word_start then
          send_speech(current.word, entering_link)
        else
          send_speech(character_at_cursor(current), entering_link)
        end
      end
    end
  end
  if announced_list_destination then
    state.last_spelling = spelling and spelling.key or nil
  else
    announce_spelling(current, spelling)
  end
  local mode = vim.api.nvim_get_mode().mode
  if not announced_list_destination
    and mode == "n"
    and previous
    and previous.buffer == current.buffer
    and unchanged_buffer
  then
    if previous.row ~= current.row then
      announce_current_line_diagnostic(current)
    elseif previous.column ~= current.column then
      announce_current_line_diagnostic(current, nil, { cursor_only = true })
    end
  end
  remember(current)
  providers:refresh_navigation(deferred_navigation)
end

local function schedule_cursor_announcement(event)
  state.cursor_announcement_generation = state.cursor_announcement_generation + 1
  local generation = state.cursor_announcement_generation
  local lifecycle_generation = state.lifecycle_generation
  vim.schedule(function()
    if lifecycle_is_current(lifecycle_generation)
      and generation == state.cursor_announcement_generation
    then
      announce_cursor(event)
    end
  end)
end

local mode_names = {
  n = "normal",
  i = "insert",
  v = "visual",
  V = "visual line",
  ["\22"] = "visual block",
  s = "select",
  S = "select line",
  R = "replace",
  r = "prompt",
  t = "terminal",
}

local announce_pending_insert_diagnostics

local function announce_mode(event)
  local previous_mode, mode = event.match:match("^([^:]+):(.+)$")
  mode = mode or vim.api.nvim_get_mode().mode
  local previous_kind = previous_mode and previous_mode:sub(1, 1) or ""
  local mode_kind = mode:sub(1, 1)
  local left_visual = previous_kind == "v"
    or previous_kind == "V"
    or previous_kind == "\22"
  if edits:consume_visual_mode_return(left_visual, mode_kind) then
    state.last_mode = mode_names[mode] or mode_names[mode_kind]
    return
  end
  if state.suppress_prompt_mode_return and previous_kind == "r" then
    state.suppress_prompt_mode_return = nil
    return
  end
  local command_output_owns_transition = (state.command_output_fallback
      or next(state.semantic_ui_transactions) ~= nil)
    and (mode_kind == "r"
      or mode_kind == "!"
      or (mode_kind == "c" and native_text_prompt_active())
      or previous_kind == "r"
      or (previous_kind == "c" and mode_kind == "n"))
  if command_output_owns_transition then
    return
  end
  M.activate()
  local left_insert = previous_mode
    and (previous_mode:sub(1, 1) == "i" or previous_mode:sub(1, 1) == "R")
    and mode:sub(1, 1) ~= "i"
    and mode:sub(1, 1) ~= "R"
  if mode:sub(1, 1) ~= "i" and mode:sub(1, 1) ~= "R" then
    close_all_menus()
  end
  if state.options.announce_modes then
    local name = mode_names[mode] or mode_names[mode:sub(1, 1)]
    if name and name ~= state.last_mode then
      state.last_mode = name
      send_speech(name)
    end
  end
  if left_insert then
    local suppression = {}
    state.suppress_next_cursor = suppression
    vim.schedule(function()
      vim.schedule(function()
        if state.suppress_next_cursor == suppression then
          state.suppress_next_cursor = nil
        end
      end)
    end)
    announce_pending_insert_diagnostics()
  end
end

local function announce_buffer()
  M.activate()
  providers:clear_navigation()
  close_all_menus()
  local current = snapshot()
  if not current then
    return
  end
  remember(current)
  remember_text(current)
  if announce_list_window_entry(current) then
    return
  end
  if announce_selected_list_destination(current) or is_recent_list_destination(current) then
    return
  end
  if not state.options.announce_buffers then
    return
  end
  local announcement_key = table.concat({
    current.window,
    current.buffer,
  }, "\0")
  if announcement_key == state.last_buffer_announcement then
    return
  end
  local name = vim.api.nvim_buf_get_name(current.buffer)
  name = name == "" and "unnamed buffer" or vim.fn.fnamemodify(name, ":t")
  if send_speech(name) then
    state.last_buffer_announcement = announcement_key
  else
    state.last_buffer_announcement = nil
  end
end

local function schedule_buffer_announcement()
  state.buffer_announcement_generation = state.buffer_announcement_generation + 1
  state.cursor_announcement_generation = state.cursor_announcement_generation + 1
  local generation = state.buffer_announcement_generation
  M.activate()
  vim.schedule(function()
    if state.enabled and generation == state.buffer_announcement_generation then
      announce_buffer()
    end
  end)
end

local function prepare_to_leave_terminal(event)
  local ok, buftype = pcall(vim.api.nvim_get_option_value, "buftype", {
    buf = event.buf,
  })
  if not state.enabled or not ok or buftype ~= "terminal" then
    return
  end
  state.terminal_fallback = false
  local sent = protocol.send("set;auto=0;cursor=0")
  state.active = sent
  state.automatic_reading = false
end

local function announce_diagnostics(event)
  M.activate()
  if not state.options.announce_diagnostics then
    return
  end
  local current = snapshot()
  if not current or event.buf ~= current.buffer then
    return
  end
  local mode = vim.api.nvim_get_mode().mode
  if mode:sub(1, 1) == "i" or mode:sub(1, 1) == "R" then
    state.pending_insert_diagnostics[current.buffer] = true
    return
  end
  local diagnostics = event.data and event.data.diagnostics
    or vim.diagnostic.get(current.buffer, { lnum = current.row - 1 })
  announce_current_line_diagnostic(current, diagnostics)
end

announce_pending_insert_diagnostics = function()
  if not state.options.announce_diagnostics then
    return
  end
  local current = snapshot()
  if not current or not state.pending_insert_diagnostics[current.buffer] then
    return
  end
  state.pending_insert_diagnostics[current.buffer] = nil
  announce_current_line_diagnostic(current)
end

local function character_at(text, column)
  local character = vim.fn.strcharpart(text:sub(column + 1), 0, 1)
  return spoken_character(character)
end

local function announce_command_line_position(level, position)
  local command_line = state.command_lines[level]
  if not command_line or command_line.position == position then
    return
  end
  local distance = character_distance(command_line.text, position, command_line.position)
  local previous_word_start = select(2, word_at(command_line.text, command_line.position))
  local word, word_start = word_at(command_line.text, position)
  command_line.position = position
  if distance > 1 and word and word_start ~= previous_word_start then
    send_speech(word)
  else
    send_speech(character_at(command_line.text, position))
  end
end

local function current_command_line(level)
  local ok_text, text = pcall(vim.fn.getcmdline)
  local ok_position, position = pcall(vim.fn.getcmdpos)
  if not ok_text or not ok_position or position < 1 then
    return nil
  end
  return {
    text = text,
    position = position - 1,
    level = level,
  }
end

local function remember_command_line(level)
  local command_line = current_command_line(level)
  if command_line then
    state.command_lines[level] = command_line
  end
end

local function announce_command_line(event)
  if state.terminal_fallback then
    state.terminal_command_line = true
  end
  local event_level = event and event.data and event.data.cmdlevel
  local level = tonumber(event_level) or state.command_line_level + 1
  state.command_line_level = level
  state.command_line_active = true
  remember_command_line(level)
  local command_type = event and (event.match or (event.data and event.data.cmdtype))
  command_type = command_type or vim.fn.getcmdtype()
  if next(state.semantic_ui_transactions) ~= nil then
    M.activate()
    return
  end
  -- A semantically announced native prompt remains owned while the user
  -- chooses an item. Other native text prompts retain the terminal-reading
  -- fallback used for their visible output.
  if command_type == "-" and state.semantic_native_prompt then
    M.activate()
    return
  end
  state.semantic_native_prompt = false
  if command_type == "-" and state.options.announce_messages then
    begin_automatic_output_fallback()
    return
  end
  M.activate()
  local names = {
    [":"] = "command",
    ["/"] = "search",
    ["?"] = "search backwards",
    ["="] = "expression",
    ["@"] = "input",
  }
  local name = names[command_type] or "command"
  -- A command line which survives the current input transaction is an
  -- interactive editor state. One which enters and leaves before this runs is
  -- only an implementation detail of that transaction.
  local pending = {}
  local lifecycle_generation = state.lifecycle_generation
  state.pending_command_line_announcements[level] = pending
  vim.schedule(function()
    if lifecycle_is_current(lifecycle_generation)
      and state.pending_command_line_announcements[level] == pending
      and state.command_line_active
      and state.command_line_level == level
    then
      state.pending_command_line_announcements[level] = nil
      if state.options.announce_command_line then
        send_speech(name)
      end
    end
  end)
end

local function command_line_change(previous, current)
  local first = 0
  local limit = math.min(#previous, #current)
  while first < limit and previous:byte(first + 1) == current:byte(first + 1) do
    first = first + 1
  end
  local suffix = 0
  while suffix < #previous - first
    and suffix < #current - first
    and previous:byte(#previous - suffix) == current:byte(#current - suffix)
  do
    suffix = suffix + 1
  end
  return previous:sub(first + 1, #previous - suffix),
    current:sub(first + 1, #current - suffix)
end

local function command_line_change_size(text)
  local ok, size = pcall(vim.fn.strchars, text, true)
  return ok and size or #text
end

local function announce_command_line_change(previous, current)
  local removed, added = command_line_change(previous, current)
  local removed_size = command_line_change_size(removed)
  local added_size = command_line_change_size(added)
  if removed_size > 0 and added_size == 0 then
    send_speech(spoken_deletion(removed))
  elseif removed_size > 1 or added_size > 1 then
    send_speech(current == "" and "blank" or current)
  end
end

local function announce_current_command_line(level)
  level = tonumber(level) or state.command_line_level
  if not state.command_line_active or state.command_line_level ~= level then
    return
  end
  local current = current_command_line(level)
  if not current then
    return
  end
  if state.pending_command_line_announcements[level] then
    state.command_lines[level] = current
    return
  end
  if menu_is_open() then
    state.command_lines[level] = current
    return
  end
  local previous = state.command_lines[level]
  if not state.options.announce_command_line then
    state.command_lines[level] = current
    return
  end
  if previous and previous.text == current.text then
    announce_command_line_position(level, current.position)
    return
  end
  state.command_lines[level] = current
  if previous then
    announce_command_line_change(previous.text, current.text)
  end
end

local function read_message_history()
  local ok, result = pcall(vim.api.nvim_exec2, "messages", { output = true })
  if not ok or type(result) ~= "table" or type(result.output) ~= "string" then
    return nil
  end
  return result.output
end

local function message_history_lines(history)
  if history == "" then
    return {}
  end
  return vim.split(history, "\n", { plain = true })
end

local function new_message_history(previous, current)
  if previous == nil or current == "" or current == previous then
    return nil
  end
  if previous == "" then
    return current
  end
  if current:sub(1, #previous) == previous then
    local added = current:sub(#previous + 1):gsub("^\n", "")
    return added ~= "" and added or nil
  end

  local old_lines = message_history_lines(previous)
  local new_lines = message_history_lines(current)
  local largest_overlap = math.min(#old_lines, #new_lines)
  for overlap = largest_overlap, 1, -1 do
    local matches = true
    for offset = 1, overlap do
      if old_lines[#old_lines - overlap + offset] ~= new_lines[offset] then
        matches = false
        break
      end
    end
    if matches then
      if overlap == #new_lines then
        return nil
      end
      return table.concat(new_lines, "\n", overlap + 1)
    end
  end

  return new_lines[#new_lines]
end

local function poll_messages()
  if not state.enabled then
    return
  end
  local current = read_message_history()
  if current == nil then
    return
  end
  if state.discard_pending_messages then
    state.discard_pending_messages = false
    state.message_history = current
    return
  end
  local added = new_message_history(state.message_history, current)
  state.message_history = current
  if state.command_output_fallback then
    local ok_mode, current_mode = pcall(vim.api.nvim_get_mode)
    local mode = ok_mode and current_mode and current_mode.mode or ""
    if mode:sub(1, 1) == "r"
      or mode:sub(1, 1) == "!"
      or native_text_prompt_active()
    then
      return
    end
    M.activate()
    return
  end
  if state.options.announce_messages and added then
    M.activate()
    send_speech(added)
  end
end

local function schedule_message_poll()
  if not state.enabled or state.message_poll_scheduled then
    return
  end
  state.message_poll_scheduled = true
  local lifecycle_generation = state.lifecycle_generation
  vim.schedule(function()
    if not lifecycle_is_current(lifecycle_generation) then
      return
    end
    state.message_poll_scheduled = false
    poll_messages()
  end)
end

local function observes_editor_state()
  local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
  return mode == "n"
    or mode == "o"
    or mode == "v"
    or mode == "V"
    or mode == "s"
    or mode == "S"
    or mode == "\22"
    or mode == "\19"
end

providers = providers_module.new({
  activate = function() return M.activate() end,
  changedtick = changedtick,
  command_line_active = function() return state.command_line_active end,
  enabled = function() return state.enabled end,
  lifecycle_generation = function() return state.lifecycle_generation end,
  lifecycle_is_current = lifecycle_is_current,
  menu_is_open = menu_is_open,
  observes_editor_state = observes_editor_state,
  options = function() return state.options end,
  say = function(text) return M.say(text) end,
  send_speech = send_speech,
  set_cursor_suppression = function(value, expected)
    if expected == nil or state.suppress_next_cursor == expected then
      state.suppress_next_cursor = value
    end
  end,
  snapshot = snapshot,
  speech_generation = function() return state.speech_generation end,
})

--- Observe one provider-owned navigation action without depending on how it
--- is mapped. The action's normal Neovim events announce successful movement;
--- an unchanged editor state announces the unavailable direction.
function M.observe_navigation(direction, action, ...)
  return providers:observe_navigation(direction, action, ...)
end

--- Observe an action which selects a search result without depending on how
--- it is mapped. Cursor speech still comes from Neovim events; this adds the
--- current and total match position after the action completes.
function M.observe_search(action, ...)
  return providers:observe_search(action, ...)
end

local schedule_floating_window_scan

local function detach_input_listener()
  state.window_scan_generation = state.window_scan_generation + 1
  if state.input_namespace and type(vim.on_key) == "function" then
    pcall(vim.on_key, nil, state.input_namespace)
  end
end

local function attach_input_listener()
  if type(vim.on_key) ~= "function" then
    return
  end
  state.input_namespace = state.input_namespace
    or vim.api.nvim_create_namespace("lector")
  local function suppress_prompt_return()
    local suppression = {}
    state.suppress_prompt_mode_return = suppression
    vim.schedule(function()
      if state.suppress_prompt_mode_return == suppression then
        state.suppress_prompt_mode_return = nil
      end
    end)
  end

  local function restore_command_output_fallback()
    local fallback_active = state.command_output_fallback
    local semantic_ui_active = next(state.semantic_ui_transactions) ~= nil
    local ok, current_mode = pcall(vim.api.nvim_get_mode)
    local mode = ok and current_mode and current_mode.mode or ""
    local closes_prompt = mode == "r" or mode == "r?"
    if closes_prompt and semantic_ui_active then
      suppress_prompt_return()
      return true
    end
    if closes_prompt then
      if fallback_active then
        state.discard_pending_messages = true
      end
      suppress_prompt_return()
      activate_semantic_policy(true)
      return true
    end
    if not fallback_active then
      return false
    end
    if mode:sub(1, 1) ~= "r" and mode:sub(1, 1) ~= "!" then
      return false
    end

    vim.schedule(function()
      if not state.enabled
        or not state.command_output_fallback
        or state.command_line_active
      then
        return
      end
      local mode_ok, next_mode = pcall(vim.api.nvim_get_mode)
      local name = mode_ok and next_mode and next_mode.mode or ""
      if name:sub(1, 1) ~= "r" and name:sub(1, 1) ~= "!" then
        state.discard_pending_messages = true
        suppress_prompt_return()
        activate_semantic_policy(true)
      end
    end)
    return true
  end

  -- Input is primarily a transaction boundary here. Editor semantics come
  -- from Neovim state and events. The small set of native commands which draw
  -- output directly is recognized before it renders, and context-menu keys
  -- are interpreted while lector.nvim owns that menu. Opaque mapping actions
  -- pre-arm automatic output reading without cursor tracking until their
  -- resulting state is observable.
  vim.on_key(function(resolved_key, typed_key)
    if not state.enabled then
      return
    end
    local popup_handled, popup_consumed = context_menu:handle_key(resolved_key)
    if popup_handled then
      schedule_message_poll()
      if popup_consumed then
        return ""
      end
      return
    end
    local restored_output = restore_command_output_fallback()
    local ok_buftype, buftype = pcall(vim.api.nvim_get_option_value, "buftype", {
      buf = vim.api.nvim_get_current_buf(),
    })
    if not restored_output
      and not editor_owns_current_context(ok_buftype and buftype or "")
    then
      yield_reading()
      schedule_floating_window_scan()
      return
    end
    if restored_output then
      schedule_message_poll()
      schedule_floating_window_scan()
      return
    end
    edits:observe_input_state()
    schedule_message_poll()
    local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
    transient_output:observe_key(resolved_key, mode, vim.v.count)
    local ok_mapping, mapping = pcall(
      vim.fn.maparg,
      typed_key,
      mode,
      false,
      true
    )
    local mapping_rhs = ok_mapping
      and type(mapping) == "table"
      and type(mapping.rhs) == "string"
      and mapping.rhs:lower()
      or ""
    local opaque_mapping = ok_mapping
      and type(mapping) == "table"
      and (type(mapping.callback) == "function"
        or mapping.expr == true
        or tonumber(mapping.expr) == 1
        or mapping_rhs:find("<cmd>", 1, true) ~= nil)
    if opaque_mapping and not state.command_line_active then
      begin_automatic_output_fallback()
    end
    schedule_fold_observation()
    schedule_floating_window_scan()
  end, state.input_namespace)
end

local function floating_decoration_text(decoration)
  if type(decoration) == "string" then
    return decoration
  end
  if type(decoration) ~= "table" then
    return nil
  end
  local parts = {}
  for _, chunk in ipairs(decoration) do
    if type(chunk) == "string" then
      table.insert(parts, chunk)
    elseif type(chunk) == "table" and type(chunk[1]) == "string" then
      table.insert(parts, chunk[1])
    end
  end
  return table.concat(parts)
end

local function floating_window_contents(window)
  if not vim.api.nvim_win_is_valid(window)
    or vim.api.nvim_get_current_win() == window
  then
    return nil
  end
  local ok_config, config = pcall(vim.api.nvim_win_get_config, window)
  if not ok_config
    or type(config) ~= "table"
    or (config.relative == "" and not config.external)
  then
    return nil
  end
  local ok_buffer, buffer = pcall(vim.api.nvim_win_get_buf, window)
  if not ok_buffer
    or not vim.api.nvim_buf_is_valid(buffer)
    or vim.bo[buffer].buftype == "terminal"
  then
    return nil
  end
  if completion:owns_floating_window(buffer) then
    return nil, true
  end

  local line_count = math.min(vim.api.nvim_buf_line_count(buffer), 200)
  local ok_lines, lines = pcall(
    vim.api.nvim_buf_get_lines,
    buffer,
    0,
    line_count,
    false
  )
  if not ok_lines then
    return nil
  end
  local parts = {}
  local title = floating_decoration_text(config.title)
  local contents = table.concat(lines, "\n")
  local footer = floating_decoration_text(config.footer)
  for _, part in ipairs({ title or "", contents, footer or "" }) do
    if part ~= "" then
      table.insert(parts, part)
    end
  end
  local text = normalize_speech(table.concat(parts, "\n"))
  if not text then
    return nil
  end
  return {
    column = tonumber(config.col) or 0,
    row = tonumber(config.row) or 0,
    signature = text,
    text = text,
    window = window,
    zindex = tonumber(config.zindex) or 50,
  }, false
end

local function discover_floating_windows()
  local current_windows = {}
  for _, window in ipairs(vim.api.nvim_list_wins()) do
    current_windows[window] = true
    if not state.known_windows[window] then
      state.known_windows[window] = true
      local ok, config = pcall(vim.api.nvim_win_get_config, window)
      if ok
        and type(config) == "table"
        and (config.relative ~= "" or config.external)
      then
        state.floating_window_announcements[window] = {
          announced_signature = nil,
          last_signature = nil,
          stable_scans = 0,
        }
      end
    end
  end
  for window in pairs(state.known_windows) do
    if not current_windows[window] then
      state.known_windows[window] = nil
      state.floating_window_announcements[window] = nil
      state.windows[window] = nil
    end
  end
end

local function announce_stable_floating_windows()
  if not state.options.announce_floating_windows then
    return
  end
  local readable = {}
  for window, observation in pairs(state.floating_window_announcements) do
    if not observation.claimed then
      local item, claimed = floating_window_contents(window)
      if claimed then
        observation.claimed = true
      elseif item then
        if item.signature == observation.last_signature then
          observation.stable_scans = observation.stable_scans + 1
        else
          observation.last_signature = item.signature
          observation.stable_scans = 1
        end
        if observation.stable_scans >= floating_window_stable_scans
          and observation.announced_signature ~= item.signature
        then
          observation.announced_signature = item.signature
          table.insert(readable, item)
        end
      end
    end
  end
  table.sort(readable, function(left, right)
    if left.zindex ~= right.zindex then
      return left.zindex < right.zindex
    end
    if left.row ~= right.row then
      return left.row < right.row
    end
    if left.column ~= right.column then
      return left.column < right.column
    end
    return left.window < right.window
  end)
  local contents = {}
  for _, item in ipairs(readable) do
    table.insert(contents, item.text)
  end
  if #contents > 0 then
    M.say(table.concat(contents, "\n"))
  end
end

schedule_floating_window_scan = function()
  if not state.options.announce_floating_windows then
    return
  end
  state.window_scan_generation = state.window_scan_generation + 1
  local generation = state.window_scan_generation
  local checks_remaining = math.floor(
    floating_window_scan_duration_ms / floating_window_scan_interval_ms
  )
  local function scan()
    if not state.enabled or generation ~= state.window_scan_generation then
      return
    end
    discover_floating_windows()
    announce_stable_floating_windows()
    if checks_remaining <= 0 then
      return
    end
    checks_remaining = checks_remaining - 1
    defer_tracked(scan, floating_window_scan_interval_ms)
  end
  vim.schedule(scan)
end

local function forget_window(event)
  local window = tonumber(event.match)
  if not window then
    return
  end
  state.known_windows[window] = nil
  state.floating_window_announcements[window] = nil
  state.windows[window] = nil
  state.text_windows[window] = nil
  state.diagnostic_announcements[window] = nil
end

local function create_autocmd(events, callback)
  vim.api.nvim_create_autocmd(events, {
    group = group_name,
    callback = callback,
  })
end

local function autocmd_supported(name)
  return vim.fn.exists("##" .. name) == 1
end

function M.health_info()
  return {
    ui_send_available = protocol.available(),
    enabled = state.enabled,
    active = state.active,
    automatic_reading = state.automatic_reading,
    terminal_fallback = state.terminal_fallback,
    text_put_post = autocmd_supported("TextPutPost"),
    search_wrapped = autocmd_supported("SearchWrapped"),
  }
end

local function invalidate_deferred_work()
  cancel_deferred_timers()
  state.lifecycle_generation = state.lifecycle_generation + 1
  completion:invalidate()
  providers:reset()
  transient_output:reset()
  state.fold_observation_generation = state.fold_observation_generation + 1
  state.buffer_announcement_generation = state.buffer_announcement_generation + 1
  state.cursor_announcement_generation = state.cursor_announcement_generation + 1
  state.window_scan_generation = state.window_scan_generation + 1
  state.command_lines = {}
  state.command_line_active = false
  state.command_line_level = 0
  state.pending_command_line_announcements = {}
  edits:reset()
  state.pending_insert_diagnostics = {}
  state.suppress_next_cursor = nil
  state.suppress_prompt_mode_return = nil
  state.recent_list_destination = nil
  state.terminal_fallback = false
  state.terminal_command_line = false
  state.command_output_fallback = false
  state.semantic_native_prompt = false
  state.automatic_reading = false
  state.discard_pending_messages = false
  state.message_poll_scheduled = false
  state.floating_window_announcements = {}
  state.ui_transactions = {}
  state.semantic_ui_transactions = {}
end

function M.setup(options)
  if not protocol.available() then
    return false
  end
  local previous_instance = instance_registry[instance_registry_key]
  if previous_instance ~= nil
    and previous_instance ~= M
    and type(previous_instance.teardown) == "function"
  then
    pcall(previous_instance.teardown)
  end
  instance_registry[instance_registry_key] = M
  cancel_deferred_timers()
  state.lifecycle_generation = state.lifecycle_generation + 1
  detach_input_listener()
  state.options = vim.tbl_extend("force", defaults, options or {})
  state.enabled = true
  state.windows = {}
  state.text_windows = {}
  state.known_windows = {}
  state.floating_window_announcements = {}
  for _, window in ipairs(vim.api.nvim_list_wins()) do
    state.known_windows[window] = true
  end
  state.command_lines = {}
  state.command_line_active = false
  state.command_line_level = 0
  state.pending_command_line_announcements = {}
  providers:reset()
  transient_output:reset()
  edits:reset()
  state.pending_insert_diagnostics = {}
  state.suppress_next_cursor = nil
  close_all_menus()
  state.last_mode = nil
  state.last_buffer_announcement = nil
  state.terminal_fallback = false
  state.terminal_command_line = false
  state.command_output_fallback = false
  state.semantic_native_prompt = false
  state.discard_pending_messages = false
  state.suppress_prompt_mode_return = nil
  state.last_spelling = nil
  state.diagnostic_announcements = {}
  state.recent_list_destination = nil
  state.list_selections = {}
  state.fold_observation_generation = state.fold_observation_generation + 1
  state.message_poll_scheduled = false
  state.message_history = read_message_history()
  state.ui_transactions = {}
  state.semantic_ui_transactions = {}
  state.buffer_announcement_generation = state.buffer_announcement_generation + 1
  state.cursor_announcement_generation = state.cursor_announcement_generation + 1

  vim.api.nvim_create_augroup(group_name, { clear = true })
  create_autocmd("TermResponse", function(event)
    local response = event.data and event.data.sequence or vim.v.termresponse
    if not state.enabled then
      return
    end
    local changed, permission = protocol.receive_capabilities(response, event.data and event.data.chan)
    if permission == "disabled" then
      state.active = false
      state.automatic_reading = false
    elseif changed and not state.command_output_fallback and activate_semantic_policy(false, true)
      and not state.last_buffer_announcement then
      announce_buffer()
    end
  end)
  create_autocmd({ "VimEnter", "UIEnter", "UILeave", "VimResume", "FocusGained" }, function()
    if state.enabled then
      protocol.query_capabilities()
      activate_semantic_policy(false, true)
    end
  end)
  create_autocmd("ShellCmdPost", function()
    if not state.command_output_fallback then
      M.activate()
    end
  end)
  create_autocmd({ "VimSuspend", "ExitPre", "VimLeavePre" }, function()
    close_all_menus()
    M.deactivate()
  end)
  create_autocmd("BufLeave", prepare_to_leave_terminal)
  create_autocmd({ "BufEnter", "WinEnter" }, schedule_buffer_announcement)
  create_autocmd("WinNew", schedule_floating_window_scan)
  create_autocmd("WinClosed", forget_window)
  create_autocmd({ "CursorMoved", "CursorMovedI" }, function(event)
    schedule_cursor_announcement(event.event)
  end)
  create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, function(event)
    edits:announce_text_change(event)
    completion:schedule_blink_refresh()
  end)
  create_autocmd("CompleteChanged", function() completion:refresh_native() end)
  create_autocmd({ "CompleteDonePre", "CompleteDone" }, function()
    completion:close_native()
  end)
  create_autocmd("ModeChanged", announce_mode)
  create_autocmd("TextYankPost", function(event) edits:announce_operator(event) end)
  if autocmd_supported("TextPutPost") then
    create_autocmd("TextPutPost", function(event) edits:announce_put_event(event) end)
  end
  if autocmd_supported("SearchWrapped") then
    create_autocmd("SearchWrapped", function() providers:announce_search_wrapped() end)
  end
  create_autocmd("RecordingEnter", function()
    if state.options.announce_recording then
      M.say("recording " .. vim.fn.reg_recording())
    end
  end)
  create_autocmd("RecordingLeave", function()
    if state.options.announce_recording then
      M.say("recording stopped")
    end
  end)
  create_autocmd("QuickFixCmdPost", function()
    local lifecycle_generation = state.lifecycle_generation
    vim.schedule(function()
      if lifecycle_is_current(lifecycle_generation) then
        local current = snapshot()
        if current then
          announce_selected_list_destination(current)
        end
      end
    end)
  end)
  create_autocmd("MenuPopup", function(event) context_menu:open(event) end)
  create_autocmd("DiagnosticChanged", announce_diagnostics)
  create_autocmd("CmdlineEnter", announce_command_line)
  create_autocmd("CmdlineChanged", function()
    if state.command_output_fallback and native_text_prompt_active() then
      return
    end
    M.activate()
    completion:refresh_command_line()
    announce_current_command_line(state.command_line_level)
  end)
  if autocmd_supported("CursorMovedC") then
    create_autocmd("CursorMovedC", function()
      announce_current_command_line(state.command_line_level)
    end)
  end
  create_autocmd("CmdlineLeave", function(event)
    local event_level = event and event.data and event.data.cmdlevel
    local level = tonumber(event_level) or state.command_line_level
    local transient_command_line = state.pending_command_line_announcements[level] ~= nil
    state.pending_command_line_announcements[level] = nil
    local command_type = event and (event.match or (event.data and event.data.cmdtype))
    if command_type == "-" then
      state.semantic_native_prompt = false
    end
    local aborted = event and event.data and event.data.abort
    local command_executed = state.options.announce_messages
      and command_type == ":"
      and not aborted
    local search_executed = state.options.announce_search
      and (command_type == "/" or command_type == "?")
      and not aborted
    state.command_lines[level] = nil
    state.command_line_level = math.max(0, level - 1)
    state.command_line_active = state.command_line_level > 0
    completion:close_command_line()
    local restore_terminal_fallback = state.terminal_command_line
      and not state.command_line_active
    if restore_terminal_fallback then
      local lifecycle_generation = state.lifecycle_generation
      vim.schedule(function()
        if not lifecycle_is_current(lifecycle_generation) then
          return
        end
        state.terminal_command_line = false
        M.activate()
      end)
    elseif command_executed and not state.command_line_active then
      if transient_command_line then
        begin_automatic_output_fallback()
      else
        state.command_output_fallback = true
        yield_reading()
      end
    else
      M.activate()
    end
    schedule_message_poll()
    if search_executed then
      providers:suppress_cursor()
      providers:schedule_search_announcement()
    end
    if state.command_line_active then
      local lifecycle_generation = state.lifecycle_generation
      vim.schedule(function()
        if lifecycle_is_current(lifecycle_generation) then
          remember_command_line(state.command_line_level)
        end
      end)
    end
  end)
  vim.api.nvim_create_autocmd("User", {
    group = group_name,
    pattern = "BlinkCmpMenuOpen",
    callback = function() completion:open_blink() end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = group_name,
    pattern = "BlinkCmpMenuClose",
    callback = function() completion:close_blink() end,
  })
  vim.api.nvim_create_autocmd("User", {
    group = group_name,
    pattern = { "BlinkCmpListSelect", "BlinkCmpShow" },
    callback = function() completion:schedule_blink_event_refresh() end,
  })
  create_autocmd("SafeState", function()
    ensure_ui_functions()
    schedule_message_poll()
    schedule_floating_window_scan()
  end)

  install_ui_functions()
  attach_input_listener()

  pcall(vim.api.nvim_create_user_command, "LectorSay", function(command)
    M.say(command.args)
  end, { nargs = "+", force = true })
  pcall(vim.api.nvim_create_user_command, "LectorAccessibilityEnable", function()
    state.message_history = read_message_history()
    state.enabled = true
    protocol.query_capabilities()
    M.activate()
  end, { force = true })
  pcall(vim.api.nvim_create_user_command, "LectorAccessibilityDisable", function()
    state.enabled = false
    invalidate_deferred_work()
    close_all_menus()
    M.deactivate()
  end, { force = true })
  pcall(vim.api.nvim_create_user_command, "LectorCompletionDocumentation", function()
    completion:refresh_documentation(state.command_line_active)
    M.read_menu_documentation()
  end, { force = true })
  pcall(vim.api.nvim_create_user_command, "LectorDiagnostic", function()
    M.announce_current_diagnostic()
  end, { force = true })
  pcall(vim.api.nvim_create_user_command, "LectorStatus", function()
    M.announce_status()
  end, { force = true })

  local lifecycle_generation = state.lifecycle_generation
  local already_started = vim.v.vim_did_enter == 1
  vim.schedule(function()
    if lifecycle_is_current(lifecycle_generation) then
      if already_started then
        protocol.query_capabilities()
      end
      M.activate()
      announce_buffer()
    end
  end)
  return true
end

function M.teardown()
  local owns_registrations = instance_registry[instance_registry_key] == M
  state.enabled = false
  invalidate_deferred_work()
  close_all_menus()
  M.deactivate()
  if not owns_registrations then
    return
  end
  protocol.reset_capabilities()
  restore_ui_functions()
  detach_input_listener()
  pcall(vim.api.nvim_del_augroup_by_name, group_name)
  for _, name in ipairs(user_command_names) do
    pcall(vim.api.nvim_del_user_command, name)
  end
  instance_registry[instance_registry_key] = nil
end

return M
