-- examples/mcp/server.lua
-- `nvim -l examples/mcp/server.lua` 启动 MCP server（stdio）。
-- 需要 nvim 作为宿主，因为 dap-ai 的 context() 会读 buffer 名。
vim.opt.rtp:append(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))
require("dap-core").setup()
local ai = require("dap-ai")
ai.setup()
require("dap-mcp").serve({
	deps = {
		tools = function()
			return ai.tools()
		end,
		call = function(name, args)
			return ai.call(name, args)
		end,
		context = function()
			return ai.context() or ""
		end,
	},
})
