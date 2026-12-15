-- dap-ext/adapters/init.lua
-- Example adapter descriptors. Data, not mechanism: core only provides
-- register/resolve and knows nothing about debugpy/delve/lldb.
--
-- Usage (copy this directory into your own config, or add this example to rtp):
--   require("dap-ext.adapters").install()
local Adapters = require("dap-core.adapters")

local M = {}

--- 内建描述符，按 DAP adapterID 索引。测试可以直接改这张表。
M.defs = {
	debugpy = require("dap-ext.adapters.debugpy"),
	delve = require("dap-ext.adapters.delve"),
	lldb = require("dap-ext.adapters.lldb"),
	codelldb = require("dap-ext.adapters.codelldb"),
	netcoredbg = require("dap-ext.adapters.netcoredbg"),
	jdtls = require("dap-ext.adapters.jdtls"),
	js = require("dap-ext.adapters.js"),
}

--- 注册全部内建描述符。重复调用是安全的（register 是覆盖语义）。
function M.install()
	local names = {}
	for name in pairs(M.defs) do
		names[#names + 1] = name
	end
	table.sort(names)
	for _, name in ipairs(names) do
		Adapters.register(M.defs[name])
	end
	return M
end

return M
