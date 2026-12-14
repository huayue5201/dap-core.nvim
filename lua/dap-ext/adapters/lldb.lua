-- dap-ext/adapters/lldb.lua
-- LLDB 官方的 lldb-dap（Rust/C/C++/Swift 都能用）。
--
-- lldb-dap 经常不在 PATH 上：macOS 的 Xcode CLT 自带一份，homebrew llvm 另一份，
-- 发行版又一份。所以 transport 用函数形式按顺序探测，都不在就退回 "lldb-dap"
-- 让用户自己配（错误消息里会带命令名）。

local function find_lldb_dap()
	local candidates = {
		"lldb-dap",
		"/Library/Developer/CommandLineTools/usr/bin/lldb-dap",
		"/opt/homebrew/opt/llvm/bin/lldb-dap",
		"/usr/local/opt/llvm/bin/lldb-dap",
		"/usr/lib/llvm/bin/lldb-dap",
	}
	if not (vim and vim.fn and vim.fn.executable) then
		return "lldb-dap"
	end
	for _, path in ipairs(candidates) do
		if vim.fn.executable(path) == 1 then
			return path
		end
	end
	return "lldb-dap"
end

return {
	type = "lldb",
	transport = function()
		return { kind = "stdio", command = find_lldb_dap(), args = {} }
	end,
	default_request = "launch",
	aliases = { "lldb-dap" },
}
