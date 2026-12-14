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

local function is_file(path)
	if type(path) ~= "string" or path == "" then
		return false
	end
	if vim and vim.uv and vim.uv.fs_stat then
		local st = vim.uv.fs_stat(path)
		return st ~= nil and st.type == "file"
	end
	local f = io.open(path, "r")
	if f then
		f:close()
		return true
	end
	return false
end

--- Cargo 项目里"目录名"常常和 crate 名不一致（package.name），`target/debug/<目录名>`
--- 这种猜法经常落空。program 不存在时读 Cargo.toml 的 package.name 再试一次。
local function resolve_cargo_program(config)
	local program = config.program
	if type(program) ~= "string" or is_file(program) then
		return nil
	end
	local root = config.cwd
	if type(root) ~= "string" then
		root = program:match("^(.*)/target/")
	end
	if type(root) ~= "string" or root == "" then
		return nil
	end
	local f = io.open(root .. "/Cargo.toml", "r")
	if not f then
		return nil
	end
	local text = f:read("*a") or ""
	f:close()
	local name = text:match('%[package%][^%[]-name%s*=%s*"([^"]+)"')
	if not name then
		return nil
	end
	local candidate = root .. "/target/debug/" .. name
	if is_file(candidate) then
		config.program = candidate
		return config
	end
	return nil
end

return {
	type = "lldb",
	transport = function()
		return { kind = "stdio", command = find_lldb_dap(), args = {} }
	end,
	prepare = function(config)
		return resolve_cargo_program(config) or config
	end,
	default_request = "launch",
	aliases = { "lldb-dap" },
}
