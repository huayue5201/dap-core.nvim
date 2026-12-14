-- dap-ext/adapters/js.lua
-- js-debug（VS Code 的 JS/TS 调试器）的 DAP server：dapDebugServer.js 是 TCP server。
--
-- js-debug 不随编辑器来，位置取决于安装方式（mason / 手动解压 / npm 全局），
-- 这里按常见位置探测；都不在就退回占位命令，错误消息里会带命令名，用户自己配 transport。

local function find_debug_server()
	local candidates = {}
	if vim and vim.env then
		if vim.env.JS_DEBUG_PATH and vim.env.JS_DEBUG_PATH ~= "" then
			table.insert(candidates, vim.env.JS_DEBUG_PATH)
		end
		if vim.env.HOME then
			local data = (vim.env.XDG_DATA_HOME and vim.env.XDG_DATA_HOME ~= "") and vim.env.XDG_DATA_HOME
				or (vim.env.HOME .. "/.local/share")
			table.insert(candidates, data .. "/nvim/mason/packages/js-debug-adapter/js-debug/src/dapDebugServer.js")
			table.insert(
				candidates,
				vim.env.HOME .. "/.local/share/nvim/mason/packages/js-debug-adapter/js-debug/src/dapDebugServer.js"
			)
			table.insert(candidates, "/opt/homebrew/lib/node_modules/js-debug/src/dapDebugServer.js")
			table.insert(candidates, "/usr/local/lib/node_modules/js-debug/src/dapDebugServer.js")
		end
	end
	if not (vim and vim.fn and vim.fn.filereadable) then
		return nil
	end
	for _, path in ipairs(candidates) do
		if vim.fn.filereadable(path) == 1 then
			return path
		end
	end
	return nil
end

return {
	type = "js",
	transport = function()
		local server = find_debug_server()
		if not server then
			return nil, "js-debug not found (set $JS_DEBUG_PATH to .../dapDebugServer.js)"
		end
		return {
			kind = "spawn_tcp",
			command = "node",
			args = { server, "{port}", "127.0.0.1" },
		}
	end,
	default_request = "launch",
	aliases = { "js-debug", "javascript", "typescript", "pwa-chrome", "chrome", "msedge" },
}
