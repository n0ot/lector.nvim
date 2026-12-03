-- The headless editor suites observe semantic commands without an attached UI.
-- Protocol framing and negotiation are exercised by protocol.lua and pty.py.
require("lector.protocol").send = function(command)
  return pcall(vim.api.nvim_ui_send, "\27_Lector;A11y;1;" .. command .. "\27\\")
end
