-- SPDX-License-Identifier: MIT

local script = debug.getinfo(1, "S").source:sub(2)
local root = vim.fs.dirname(vim.fs.dirname(script))
vim.opt.runtimepath:prepend(root)
dofile(root .. "/tests/semantic_transport.lua")

local original_ui_send = vim.api.nvim_ui_send
local original_on_key = vim.on_key
local input_listener
local sent = {}

vim.api.nvim_ui_send = function(value)
  table.insert(sent, value)
end
vim.on_key = function(callback)
  input_listener = callback
end

local function restore()
  vim.api.nvim_ui_send = original_ui_send
  vim.on_key = original_on_key
end

local function fail(message)
  restore()
  error(message, 2)
end

local function equal(expected, actual, context)
  if not vim.deep_equal(expected, actual) then
    fail((context or "values differ")
      .. "\nexpected: " .. vim.inspect(expected)
      .. "\nactual:   " .. vim.inspect(actual))
  end
end

local function speech()
  local result = {}
  for _, value in ipairs(sent) do
    local encoded = value:match("^\27_Lector;A11y;1;say;([%da-f]+)\27\\$")
    if encoded then
      table.insert(result, (encoded:gsub("%x%x", function(pair)
        return string.char(tonumber(pair, 16))
      end)))
    end
  end
  return result
end

local function semantic_speech()
  local result = {}
  for _, value in ipairs(sent) do
    local encoded = value:match("^\27_Lector;A11y;1;say;([%da-f]+)\27\\$")
    local indentation, line = value:match(
      "^\27_Lector;A11y;1;line;indent=(%d+);([%da-f]+)\27\\$"
    )
    local kind = encoded and "say" or (line and "line" or nil)
    encoded = encoded or line
    if encoded then
      local item = {
        kind = kind,
        text = encoded:gsub("%x%x", function(pair)
          return string.char(tonumber(pair, 16))
        end),
      }
      if indentation then
        item.indentation = tonumber(indentation)
      end
      table.insert(result, item)
    end
  end
  return result
end

local function clear()
  sent = {}
end

local function ended()
  for _, value in ipairs(sent) do
    if value == "\27_Lector;A11y;1;set;auto=1;cursor=1\27\\" then
      return true
    end
  end
  return false
end

local lector = require("lector")
assert(lector.setup({
  announce_buffers = false,
  announce_cursor = true,
  announce_deletions = true,
  announce_diagnostics = true,
  announce_modes = false,
  announce_messages = false,
  announce_floating_windows = false,
  announce_command_line = false,
  announce_value_changes = false,
  announce_completions = true,
}))
assert(type(input_listener) == "function", "input listener was not installed")
vim.wait(10)

clear()
lector.say("```python\nprint(`value`)\n```")
equal({ "```python print(`value`) ```" }, speech(), "Markdown punctuation is sent to the consumer")

local before = "This is Lector and Lec"
local after = "This is Lector and Le"
vim.api.nvim_buf_set_lines(0, 0, -1, false, { before })
vim.api.nvim_win_set_cursor(0, { 1, #before - 1 })
vim.api.nvim_exec_autocmds("BufEnter", { buffer = 0, modeline = false })
vim.wait(10)
lector.update_menu({ id = "test-completion", name = "completion menu", count = 1 })
clear()

local backspace = vim.api.nvim_replace_termcodes("<BS>", true, false, true)
local original_get_cursor = vim.api.nvim_win_get_cursor
vim.api.nvim_win_get_cursor = function()
  return { 1, #before }
end
input_listener(backspace)
vim.api.nvim_buf_set_lines(0, 0, -1, false, { after })
vim.api.nvim_win_get_cursor = function()
  return { 1, #after }
end
vim.api.nvim_exec_autocmds("TextChangedI", { buffer = 0, modeline = false })
vim.api.nvim_win_get_cursor = original_get_cursor
vim.api.nvim_win_set_cursor(0, { 1, #after - 1 })
vim.wait(10)
equal({ "c" }, speech(), "Insert-mode Backspace reports the removed character")

clear()
input_listener("x")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { after .. "x" })
vim.api.nvim_win_set_cursor(0, { 1, #after + 1 })
vim.api.nvim_exec_autocmds("TextChangedI", { buffer = 0, modeline = false })
equal({}, speech(), "completion-driven edits remain quiet")

lector.close_menu("test-completion")

vim.api.nvim_buf_set_lines(0, 0, -1, false, { "abc" })
vim.api.nvim_win_set_cursor(0, { 1, 1 })
vim.api.nvim_exec_autocmds("BufEnter", { buffer = 0, modeline = false })
vim.wait(10)
clear()
input_listener("x")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "ac" })
vim.api.nvim_win_set_cursor(0, { 1, 1 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0, modeline = false })
vim.api.nvim_exec_autocmds("TextChanged", { buffer = 0, modeline = false })
vim.wait(10)
equal({ "c" }, speech(), "deletion reports only the resulting cursor position")

clear()
local original_get_mode = vim.api.nvim_get_mode
local diagnostics = {
  { lnum = 0, severity = vim.diagnostic.severity.ERROR, message = "invalid syntax" },
  { lnum = 0, severity = vim.diagnostic.severity.WARN, message = "unused import" },
}
vim.api.nvim_get_mode = function()
  return { mode = "i", blocking = false }
end
vim.api.nvim_exec_autocmds("DiagnosticChanged", {
  buffer = 0,
  data = { diagnostics = diagnostics },
  modeline = false,
})
vim.api.nvim_get_mode = original_get_mode
equal({}, speech(), "insert-time diagnostics remain quiet")

clear()
local original_diagnostic_get = vim.diagnostic.get
vim.diagnostic.get = function()
  return diagnostics
end
vim.api.nvim_exec_autocmds("ModeChanged", { pattern = "i:n", modeline = false })
vim.diagnostic.get = original_diagnostic_get
equal(
  { "error, invalid syntax, 1 more" },
  speech(),
  "leaving Insert mode reports the final diagnostic state"
)

clear()
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0, modeline = false })
vim.wait(10)
equal({}, speech(), "InsertLeave cursor adjustment remains quiet")

clear()
vim.api.nvim_win_set_cursor(0, { 1, 1 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0, modeline = false })
vim.wait(10)
equal({ "c" }, speech(), "the next deliberate character motion remains audible")

clear()
vim.api.nvim_exec_autocmds("ModeChanged", { pattern = "i:n", modeline = false })
equal({}, speech(), "unchanged diagnostics do not repeat on another mode event")

clear()
vim.api.nvim_exec_autocmds("DiagnosticChanged", {
  buffer = 0,
  data = {
    diagnostics = {
      { lnum = 0, severity = vim.diagnostic.severity.ERROR, message = "invalid syntax" },
      { lnum = 0, severity = vim.diagnostic.severity.WARN, message = "unused import" },
      { lnum = 0, severity = vim.diagnostic.severity.INFO, message = "consider sorting" },
    },
  },
  modeline = false,
})
equal(
  { "error, invalid syntax, 2 more" },
  speech(),
  "normal-mode diagnostics include the remaining count"
)

clear()
vim.api.nvim_exec_autocmds("DiagnosticChanged", {
  buffer = 0,
  data = {
    diagnostics = {
      { lnum = 0, severity = vim.diagnostic.severity.ERROR, message = "invalid syntax" },
      { lnum = 0, severity = vim.diagnostic.severity.WARN, message = "unused import" },
      { lnum = 0, severity = vim.diagnostic.severity.INFO, message = "consider sorting" },
    },
  },
  modeline = false,
})
equal({}, speech(), "an unchanged diagnostic event does not repeat")

local diagnostic_namespace = vim.api.nvim_create_namespace("lector-diagnostic-ranges")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "first second third" })
vim.api.nvim_win_set_cursor(0, { 1, 0 })
vim.api.nvim_exec_autocmds("BufEnter", { buffer = 0, modeline = false })
vim.wait(10)
clear()
vim.diagnostic.set(diagnostic_namespace, 0, {
  {
    lnum = 0,
    col = 0,
    end_lnum = 0,
    end_col = 5,
    severity = vim.diagnostic.severity.WARN,
    message = "first issue",
    source = "fixture",
    code = "W1",
  },
  {
    lnum = 0,
    col = 6,
    end_lnum = 0,
    end_col = 12,
    severity = vim.diagnostic.severity.ERROR,
    message = "second issue",
    source = "fixture",
    code = "E2",
  },
})
vim.wait(10)
equal(
  { "warning, first issue, 1 more" },
  speech(),
  "a diagnostic event prefers the range containing the cursor"
)

clear()
vim.api.nvim_win_set_cursor(0, { 1, 6 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0, modeline = false })
vim.wait(10)
equal(
  { "second", "error, second issue, 1 more" },
  speech(),
  "same-line movement announces its destination before a different diagnostic"
)

clear()
vim.api.nvim_win_set_cursor(0, { 1, 7 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0, modeline = false })
vim.wait(10)
equal({ "e" }, speech(), "movement within one diagnostic does not repeat it")

clear()
vim.api.nvim_win_set_cursor(0, { 1, 13 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0, modeline = false })
vim.wait(10)
equal({ "third" }, speech(), "leaving a diagnostic range clears its selection quietly")

clear()
vim.api.nvim_win_set_cursor(0, { 1, 6 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = 0, modeline = false })
vim.wait(10)
equal(
  { "second", "error, second issue, 1 more" },
  speech(),
  "reentering a diagnostic range announces it again"
)

clear()
assert(lector.announce_current_diagnostic())
equal(
  { "error, second issue, fixture, code E2, 1 more" },
  speech(),
  "the diagnostic action reads detailed cursor-range information"
)

vim.api.nvim_win_set_cursor(0, { 1, 13 })
clear()
vim.cmd("LectorDiagnostic")
equal(
  { "error, second issue, fixture, code E2, 1 more" },
  speech(),
  "the diagnostic command falls back to the most severe line diagnostic"
)

vim.diagnostic.reset(diagnostic_namespace, 0)
vim.wait(10)
clear()
vim.cmd("LectorDiagnostic")
equal({ "no diagnostic" }, speech(), "the diagnostic command reports an empty location")

clear()
local original_get_option_value = vim.api.nvim_get_option_value
vim.api.nvim_get_option_value = function(name, options)
  if name == "buftype" then
    return "terminal"
  end
  return original_get_option_value(name, options)
end
assert(not lector.say("hidden semantic speech"))
vim.api.nvim_get_option_value = original_get_option_value
equal({}, speech(), "terminal buffers restore the terminal screen reader fallback")

clear()
assert(lector.say("semantic speech restored"))
equal({ "semantic speech restored" }, speech(), "semantic mode resumes outside terminals")

vim.cmd("nnoremenu 10.10 PopUp.First <Cmd>let g:lector_popup_choice='First'<CR>")
vim.cmd("nnoremenu 10.20 PopUp.Second <Nop>")
vim.cmd("nnoremenu 10.30 PopUp.-99- <Nop>")
clear()
vim.api.nvim_exec_autocmds("MenuPopup", { pattern = "n", modeline = false })
local popup_count = 0
local last_popup_label
for _, item in ipairs(vim.fn.menu_get("PopUp", "n")[1].submenus or {}) do
  local mapping = type(item.mappings) == "table" and item.mappings.n or nil
  if item.hidden ~= 1
    and not item.name:match("^%-%d+%-$")
    and (type(item.submenus) == "table" or (mapping and mapping.enabled == 1))
  then
    popup_count = popup_count + 1
    last_popup_label = item.name
  end
end
equal(
  { "context menu" },
  speech(),
  "right-click menus announce their semantic role without reading every item"
)

local down = vim.api.nvim_replace_termcodes("<Down>", true, false, true)
local up = vim.api.nvim_replace_termcodes("<Up>", true, false, true)
local control_n = vim.api.nvim_replace_termcodes("<C-N>", true, false, true)
local enter = vim.api.nvim_replace_termcodes("<CR>", true, false, true)

local original_nvim_input = vim.api.nvim_input
local queued_menu_input
vim.api.nvim_input = function(keys)
  queued_menu_input = keys
  return #keys
end
clear()
equal(
  "",
  input_listener(up),
  "an initial Up is replaced with native navigation to the last item"
)
equal(
  { last_popup_label .. ", " .. popup_count .. " of " .. popup_count },
  speech(),
  "initial Up announces the last context-menu item"
)
equal(
  string.rep("<Down>", popup_count),
  queued_menu_input,
  "initial Up moves the native menu selection to the last item"
)
vim.api.nvim_input = original_nvim_input

clear()
vim.api.nvim_exec_autocmds("MenuPopup", { pattern = "n", modeline = false })

clear()
input_listener(down)
equal(
  { "First, 1 of " .. popup_count },
  speech(),
  "the first Down selects and announces the first context-menu item"
)

clear()
input_listener(down)
equal(
  { "Second, 2 of " .. popup_count },
  speech(),
  "Down announces the next context-menu item"
)

clear()
input_listener(up)
equal(
  { "First, 1 of " .. popup_count },
  speech(),
  "Up announces the previous context-menu item"
)

for _ = 2, popup_count do
  clear()
  input_listener(down)
end
local forwarded_up
vim.api.nvim_input = function(keys)
  forwarded_up = keys
  return #keys
end
clear()
equal(
  "",
  input_listener(down),
  "Down at the last item is replaced with native navigation to the first item"
)
equal(
  { "First, 1 of " .. popup_count },
  speech(),
  "Down wraps the announced context-menu selection"
)
equal(
  string.rep("<Up>", popup_count - 1),
  forwarded_up,
  "wrapped Down moves the native menu selection to the first item"
)
vim.api.nvim_input = original_nvim_input
for _ = 1, popup_count - 1 do
  clear()
  input_listener(up)
end
equal({}, speech(), "forwarded native menu navigation is not re-announced")

clear()
input_listener(control_n)
equal({}, speech(), "CTRL-N remains ignored by the native context menu")

clear()
vim.g.lector_popup_choice = nil
equal(
  "",
  input_listener(enter),
  "Enter is consumed when the adapter can activate the selected menu item"
)
vim.wait(10)
equal(
  "First",
  vim.g.lector_popup_choice,
  "Enter activates the exact selected context-menu item"
)
equal({}, speech(), "a context-menu close is silent after a silent activation")

vim.cmd(
  "nnoremenu 10.25 PopUp.Announced <Cmd>lua require('lector').say('menu action')<CR>"
)
clear()
vim.api.nvim_exec_autocmds("MenuPopup", { pattern = "n", modeline = false })
for _ = 1, 3 do
  clear()
  input_listener(down)
end
clear()
input_listener(enter)
vim.wait(10)
equal(
  { "menu action" },
  speech(),
  "a context-menu action announcement remains available after the menu closes"
)

vim.cmd("nnoremenu 90.10 PopUp.Parent.Child <Nop>")
clear()
vim.api.nvim_exec_autocmds("MenuPopup", { pattern = "n", modeline = false })
local parent_index
local root_items = vim.fn.menu_get("PopUp", "n")[1].submenus or {}
local accessible_index = 0
for _, item in ipairs(root_items) do
  local mapping = type(item.mappings) == "table" and item.mappings.n or nil
  local has_submenu = type(item.submenus) == "table" and #item.submenus > 0
  if item.hidden ~= 1
    and not item.name:match("^%-%d+%-$")
    and (has_submenu or (mapping and mapping.enabled == 1))
  then
    accessible_index = accessible_index + 1
    if item.name == "Parent" then
      parent_index = accessible_index
    end
  end
end
local submenu_popup_count = accessible_index
assert(parent_index, "test submenu was not present")
for _ = 1, parent_index do
  clear()
  input_listener(down)
end
equal(
  { "Parent, submenu, " .. parent_index .. " of " .. submenu_popup_count },
  speech(),
  "a native submenu is identified before it opens"
)
clear()
input_listener(enter)
assert(ended(), "submenus should return to ordinary terminal tracking")
assert(not lector.health_info().active, "semantic mode stayed active inside a native submenu")
vim.wait(10)
assert(lector.health_info().active, "semantic mode did not resume after the menu closed")
equal({}, speech(), "a native submenu close is silent when nothing follows it")

lector.teardown()

vim.api.nvim_buf_set_name(0, "/private/tmp/lector-buffer-announcement-test.lua")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "  first line" })
vim.api.nvim_win_set_cursor(0, { 1, 0 })
clear()
assert(lector.setup({
  announce_buffers = true,
  announce_cursor = false,
  announce_deletions = false,
  announce_diagnostics = false,
  announce_modes = true,
  announce_messages = false,
  announce_floating_windows = true,
  announce_command_line = false,
  announce_value_changes = false,
  announce_completions = false,
}))
vim.wait(10)
equal(
  {
    { kind = "say", text = "lector-buffer-announcement-test.lua" },
  },
  semantic_speech(),
  "buffer entry announces its name without reading the current line"
)

local manual_diagnostic_namespace = vim.api.nvim_create_namespace(
  "lector-manual-diagnostic"
)
clear()
vim.diagnostic.set(manual_diagnostic_namespace, 0, {
  {
    lnum = 0,
    col = 0,
    end_lnum = 0,
    end_col = 5,
    severity = vim.diagnostic.severity.WARN,
    message = "manual diagnostic",
    source = "fixture",
    code = "M1",
  },
})
vim.wait(10)
equal({}, speech(), "disabled automatic diagnostics remain quiet")
assert(lector.announce_current_diagnostic())
equal(
  { "warning, manual diagnostic, fixture, code M1" },
  speech(),
  "the explicit diagnostic action works when automatic announcements are disabled"
)
vim.diagnostic.reset(manual_diagnostic_namespace, 0)

vim.api.nvim_win_set_cursor(0, { 1, 2 })
clear()
vim.api.nvim_exec_autocmds("ModeChanged", { pattern = "n:v", modeline = false })
equal(
  { "visual" },
  speech(),
  "entering characterwise Visual mode does not repeat the current character"
)
vim.api.nvim_exec_autocmds("ModeChanged", { pattern = "v:n", modeline = false })

clear()
local hover_buffer = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_lines(hover_buffer, 0, -1, false, { "hover detail" })
local hover_window = vim.api.nvim_open_win(hover_buffer, false, {
  relative = "editor",
  row = 1,
  col = 1,
  width = 20,
  height = 1,
  style = "minimal",
})
assert(vim.wait(500, function() return #speech() > 0 end), "floating window announcement timed out")
equal({ "hover detail" }, speech(), "informational floating windows remain readable")

clear()
vim.api.nvim_win_close(hover_window, true)
vim.wait(20)
equal({}, speech(), "closing a floating window is silent")

vim.cmd("new")
vim.api.nvim_buf_set_name(0, "/private/tmp/lector-closing-window-test.lua")
vim.wait(20)
clear()
vim.cmd("close")
vim.wait(20)
equal(
  { "lector-buffer-announcement-test.lua" },
  speech(),
  "closing a window announces the destination buffer"
)

vim.cmd("enew")
vim.api.nvim_buf_set_name(0, "/private/tmp/lector-closing-buffer-test.lua")
vim.wait(20)
clear()
vim.cmd("bdelete")
vim.wait(20)
equal(
  { "lector-buffer-announcement-test.lua" },
  speech(),
  "closing a buffer announces the destination buffer"
)

clear()
local which_key_buffer = vim.api.nvim_create_buf(false, true)
vim.bo[which_key_buffer].filetype = "wk"
local which_key_window = vim.api.nvim_open_win(which_key_buffer, false, {
  relative = "editor",
  row = 2,
  col = 1,
  width = 40,
  height = 1,
  style = "minimal",
  border = "single",
  title = { { "Spelling Suggestions", "FloatTitle" } },
})
vim.defer_fn(function()
  if vim.api.nvim_buf_is_valid(which_key_buffer) then
    vim.api.nvim_buf_set_lines(which_key_buffer, 0, -1, false, {
      "1 -> test    2 -> tests",
    })
  end
end, 20)
assert(
  vim.wait(500, function() return #speech() > 0 end),
  "delayed custom floating window announcement timed out"
)
equal(
  { "Spelling Suggestions 1 -> test 2 -> tests" },
  speech(),
  "unclaimed provider floats are announced after their contents stabilize"
)

clear()
vim.api.nvim_buf_set_lines(which_key_buffer, 0, -1, false, {
  "1 -> testing    2 -> tested",
})
assert(
  vim.wait(500, function() return #speech() > 0 end),
  "updated custom floating window announcement timed out"
)
equal(
  { "Spelling Suggestions 1 -> testing 2 -> tested" },
  speech(),
  "changed provider float contents are announced once after stabilizing"
)
vim.api.nvim_win_close(which_key_window, true)

clear()
local blink_buffer = vim.api.nvim_create_buf(false, true)
vim.bo[blink_buffer].filetype = "blink-cmp-menu"
vim.api.nvim_buf_set_lines(blink_buffer, 0, -1, false, {
  "completion already announced by its semantic adapter",
})
local blink_window = vim.api.nvim_open_win(blink_buffer, false, {
  relative = "editor",
  row = 2,
  col = 1,
  width = 50,
  height = 1,
  style = "minimal",
})
vim.wait(150)
equal({}, speech(), "semantically claimed provider floats are not repeated")
vim.api.nvim_win_close(blink_window, true)
lector.teardown()
restore()
print("lector.nvim editing tests passed")
