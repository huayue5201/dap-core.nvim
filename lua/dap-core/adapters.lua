-- dap-core/adapters.lua
-- adapter 注册表：把"怎么启动 adapter"与"用户配置"分开。
--
-- 一个 adapter 定义只有三件事：
--   * type:            DAP adapterID（也是 configuration.type）
--   * transport:       怎么连（表，或 fun(config, ctx) -> 表）
--   * default_request: launch | attach
-- 其余字段（command/args）只是 transport 的简写。
--
-- 显式不做：安装器、版本检测、"从 vscode 目录里找 adapter"。
-- 那些属于发行版策略；core 只认一条"能从 stdio/tcp 说 DAP"的命令。

local Err = require("dap-core.error")
local util = require("dap-core.util")
local Config = require("dap-core.config")
local Schema = require("dap-core.schema")

local M = {}

--- 不透传给 adapter 的键（属于 client 自己的语义）
local CLIENT_KEYS = {
	"name",
	"type",
	"request",
	"transport",
	"initialize",
}

local defs = {}

local function validate(def)
	if type(def) ~= "table" or type(def.type) ~= "string" or def.type == "" then
		return nil, Err.new("invalid_adapter", "adapter.type is required")
	end
	-- prepare 可以先不写 command/transport：它自己会在 prepare 里拼出来
	if def.transport == nil and def.command == nil and type(def.prepare) ~= "function" then
		return nil, Err.new("invalid_adapter", "adapter needs transport, command or prepare", { type = def.type })
	end
	return true
end

---@param def { type:string, command:string?, args:string[]?, transport:table|fun(config,ctx):table?, default_request:string?, aliases:string[]? }
function M.register(def)
	local ok, err = validate(def)
	if not ok then
		return nil, err
	end
	local copy = util.copy(def)
	defs[copy.type] = copy
	-- adapter 自带的 configurationAttributes 是"字段契约"的正式来源：
	-- 注册在同一层，resolve 时才能先校验再发请求。别名共用一份。
	if type(copy.schema) == "table" then
		Schema.register(copy.type, copy.schema)
	end
	for _, alias in ipairs(copy.aliases or {}) do
		defs[alias] = copy
		if type(copy.schema) == "table" then
			Schema.register(alias, copy.schema)
		end
	end
	return copy
end

function M.get(type_name)
	if type(type_name) ~= "string" then
		return nil
	end
	return defs[type_name]
end

function M.list()
	local seen = {}
	local out = {}
	for _, def in pairs(defs) do
		if not seen[def.type] then
			seen[def.type] = true
			table.insert(out, def.type)
		end
	end
	table.sort(out)
	return out
end

--- 裁剪出真正的 DAP arguments：去掉 client 自己的键与 `__` 开头的内部键。
function M.strip(config)
	local out = {}
	for k, v in pairs(config or {}) do
		out[k] = v
	end
	for _, k in ipairs(CLIENT_KEYS) do
		out[k] = nil
	end
	for k in pairs(out) do
		if type(k) == "string" and k:sub(1, 2) == "__" then
			out[k] = nil
		end
	end
	return out
end

--- 描述符字段：
---   type / aliases / command / args / transport / default_request / schema
---   prepare(config, ctx) -> config?   发行版助手（venv 探测、推断 program、拼 transport）
---   schema = { launch = <configurationAttributes>, attach = ... }
---
--- 把一个 configuration 解析成 Session:start 能吃的 spec。
---@param type_name string
---@param config table?  configuration（可含 ${...}）
---@param ctx table?     变量替换上下文（workspace_folder / file / inputs）
---@return table|nil spec, table|nil err
function M.resolve(type_name, config, ctx)
	local def = M.get(type_name)
	if not def then
		return nil,
			Err.new("unknown_adapter", "unknown adapter: " .. tostring(type_name), {
				type = type_name,
				known = M.list(),
			})
	end
	config = util.copy(config or {})

	-- prepare 钩子：发行版助手（venv 探测、按 buffer 推断 program、拼 transport）在这里改配置。
	-- 放在 schema 校验之前，这样它补出来的字段也受校验；返回值可以是一张新表。
	if type(def.prepare) == "function" then
		local ok, res = pcall(def.prepare, config, ctx)
		if not ok then
			return nil, Err.new("adapter_prepare_failed", tostring(res), { type = def.type, name = config.name })
		end
		if type(res) == "table" then
			config = res
		end
	end

	local transport = config.transport or def.transport
	if transport == nil then
		transport = {
			kind = "stdio",
			command = def.command,
			args = util.copy(def.args or {}),
		}
	end
	if type(transport) == "function" then
		local ok, res = pcall(transport, config, ctx)
		if not ok then
			return nil, Err.new("adapter_transport_failed", tostring(res), { type = def.type })
		end
		transport = res
	end
	if type(transport) ~= "table" or transport.kind == nil then
		return nil, Err.new("adapter_transport_missing", "adapter has no usable transport", {
			type = def.type,
		})
	end

	-- 先用 adapter 发布的 schema 垫默认值 + 校验：字段错了在这一步就报，
	-- 不用等 adapter 回一个语焉不详的 error。
	local attrs = Schema.get(def.type, config.request)
	local stripped = M.strip(config)
	if attrs then
		local with_defaults = Schema.defaults(attrs)
		for k, v in pairs(stripped) do
			with_defaults[k] = v
		end
		stripped = with_defaults
		local ok, problems = Schema.validate(attrs, stripped)
		if not ok then
			return nil,
				Err.new("invalid_config", "configuration does not match adapter schema", {
					type = def.type,
					name = config.name,
					problems = problems,
				})
		end
	end

	local arguments, err = Config.substitute(stripped, ctx)
	if err then
		return nil, err
	end
	local transport_resolved
	transport_resolved, err = Config.substitute(transport, ctx)
	if err then
		return nil, err
	end

	local spec = {
		type = def.type,
		name = config.name or def.type,
		request = config.request or def.default_request or "launch",
		arguments = arguments,
		transport = transport_resolved,
	}
	if config.initialize then
		local init, ierr = Config.substitute(config.initialize, ctx)
		if ierr then
			return nil, ierr
		end
		spec.initialize = init
	end
	return spec
end

--- 仅供测试/热重载：清掉全部注册，再装内置。
function M.reset()
	defs = {}
	M.install_builtin()
	return M
end

function M.install_builtin()
	M.register({
		type = "debugpy",
		command = "python3",
		args = { "-m", "debugpy.adapter" },
		default_request = "launch",
		aliases = { "python" },
	})
	M.register({
		type = "delve",
		-- dlv dap 是 TCP server，不走 stdio：自己挑端口、把 ${port} 填进 --listen
		command = "dlv",
		args = { "dap", "--listen=127.0.0.1:{port}" },
		transport = {
			kind = "spawn_tcp",
			command = "dlv",
			args = { "dap", "--listen=127.0.0.1:{port}" },
			ready_pattern = "DAP server listening",
		},
		-- delve 的 stdin 不是 tty（nvim 里 spawn 出来的进程拿不到终端）：
		-- 不加这个，dlv 会在启动被调试程序时直接失败，只打一行 "Type 'dlv help' …"。
		prepare = function(config)
			config.arguments = config.arguments or {}
			if config.arguments.allowNonTerminalInteractive == nil then
				config.arguments.allowNonTerminalInteractive = true
			end
			return config
		end,
		default_request = "launch",
		aliases = { "go", "dlv" },
	})
	-- 下面这些只描述"怎么启动"，不负责安装；命令不在 PATH 上时由 transport 报错，
	-- 错误消息里会带 command 名字，用户自己去装。
	M.register({
		type = "lldb",
		-- lldb-dap 常常不在 PATH 上（macOS 的 Xcode CLT 自带一份，homebrew llvm 另一份），
		-- 所以 transport 用函数形式按顺序探测；都不在就退回 "lldb-dap" 让用户自己配。
		transport = function()
			local candidates = {
				"lldb-dap",
				"/Library/Developer/CommandLineTools/usr/bin/lldb-dap",
				"/opt/homebrew/opt/llvm/bin/lldb-dap",
				"/usr/local/opt/llvm/bin/lldb-dap",
				"/usr/lib/llvm/bin/lldb-dap",
			}
			local found = "lldb-dap"
			if vim and vim.fn and vim.fn.executable then
				for _, p in ipairs(candidates) do
					if vim.fn.executable(p) == 1 then
						found = p
						break
					end
				end
			end
			return { kind = "stdio", command = found, args = {} }
		end,
		command = "lldb-dap",
		default_request = "launch",
		aliases = { "lldb-dap" },
	})
	M.register({
		type = "codelldb",
		-- 有些发行版默认走 tcp（codelldb --port 0），那种情况用户用 command/transport 覆盖
		command = "codelldb",
		default_request = "launch",
		aliases = { "rust", "cpp", "c" },
	})
	M.register({
		type = "netcoredbg",
		command = "netcoredbg",
		args = { "--interpreter=vscode" },
		default_request = "launch",
		aliases = { "csharp", "dotnet" },
	})
	M.register({
		type = "jdtls",
		command = "java",
		args = { "-jar", "jdtls-dap.jar" },
		default_request = "attach",
		aliases = { "java" },
	})
	return M
end

M.install_builtin()

return M
