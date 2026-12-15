-- dap-ext/recipes.lua
-- 常见语言的启动配置生成（dap-go / dap-python 那类插件的"配置层"部分）。
--
-- 生成的是普通配置表（数据），不注册 adapter、不碰 UI：
--   require("dap-ext.recipes").python()  → 配置表
--   core.apply({ type = "config.add", config = ... })
-- 这些函数不读文件系统也能给出可用配置；需要探测时用 opts 显式传。

local M = {}

local unpack = unpack or table.unpack

local function copy(t)
	local out = {}
	for k, v in pairs(t or {}) do
		out[k] = v
	end
	return out
end

--- Python（debugpy）：program / module / venv 三选一。
---@param opts { name:string?, program:string?, module:string?, args:string[]?, python:string?, cwd:string?, console:string?, just_my_code:boolean? }
function M.python(opts)
	opts = opts or {}
	local config = {
		name = opts.name or "Python",
		type = "debugpy",
		request = "launch",
		cwd = opts.cwd or "${workspaceFolder}",
		console = opts.console or "internalConsole",
		justMyCode = opts.just_my_code ~= false,
		args = opts.args,
	}
	if opts.python then
		config.python = opts.python
	end
	if opts.module then
		config.module = opts.module
	else
		config.program = opts.program or "${file}"
	end
	return config
end

--- Python 测试（pytest）：走 module = "pytest"，args 里放测试文件/节点。
function M.pytest(opts)
	opts = opts or {}
	local config = M.python({
		name = opts.name or "Python: pytest",
		module = "pytest",
		args = opts.args or { "${file}" },
		python = opts.python,
		cwd = opts.cwd,
		console = opts.console or "internalConsole",
	})
	config.name = opts.name or "Python: pytest"
	return config
end

--- Go（delve）：mode = "debug"（自己编译）或 "exec"（已编译二进制）。
---@param opts { name:string?, mode:string?, program:string?, args:string[]?, build_flags:string?, cwd:string? }
function M.go(opts)
	opts = opts or {}
	local mode = opts.mode or "debug"
	local config = {
		name = opts.name or "Go",
		type = "delve",
		request = "launch",
		mode = mode,
		program = opts.program or "${file}",
		cwd = opts.cwd or "${workspaceFolder}",
	}
	if opts.args and #opts.args > 0 then
		config.args = opts.args
	end
	if opts.build_flags then
		config.buildFlags = opts.build_flags
	end
	return config
end

--- Rust（lldb）：默认调已构建好的二进制。
function M.rust(opts)
	opts = opts or {}
	return {
		name = opts.name or "Rust",
		type = opts.type or "lldb",
		request = "launch",
		program = opts.program or "${workspaceFolder}/target/debug/${workspaceFolderBasename}",
		args = opts.args,
		cwd = opts.cwd or "${workspaceFolder}",
		sourceLanguages = { "rust" },
	}
end

--- 把任意 adapter 描述符包进 `docker exec -i <container>`：调试器跑在容器里、
--- 源码在宿主机（配合 pathMappings）。dev-container 的最小可用形态。
---@param def table adapter 描述符（来自 require("dap-ext.adapters").defs）
---@param container string 容器名/id
---@param opts { exec:string?, extra:string[]?, type:string? }?
---@return table 新描述符
function M.docker(def, container, opts)
	opts = opts or {}
	local base = copy(def)
	base.type = opts.type or (def.type .. "-docker")
	base.aliases = nil
	local exec_cmd = opts.exec or "docker"
	local kind = nil
	local command, args
	if type(def.transport) == "table" then
		kind = def.transport.kind or "stdio"
		command = def.transport.command
		args = def.transport.args or {}
	end
	if type(def.transport) == "function" then
		local resolved = def.transport()
		if resolved then
			kind = resolved.kind or "stdio"
			command = resolved.command
			args = resolved.args or {}
		end
	end
	if not command then
		command = def.command
		args = def.args or {}
	end
	local wrapped = { exec_cmd, "exec", "-i", container, command }
	for _, a in ipairs(args) do
		table.insert(wrapped, a)
	end
	for _, a in ipairs(opts.extra or {}) do
		table.insert(wrapped, a)
	end
	base.transport = { kind = kind or "stdio", command = wrapped[1], args = { unpack(wrapped, 2) } }
	base.command = nil
	base.args = nil
	return base
end

return M
