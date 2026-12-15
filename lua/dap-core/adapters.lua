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
--
-- core 不内置任何 adapter 描述符，也不自动注册：具体调试器由用户在自己的配置里
-- 通过 core.register_adapter 管理（examples/adapters 提供了可复制的示例）。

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

--- 把 nvim-dap 风格的 adapter 定义（executable/server）或裸 descriptor 归一化成内部描述符。
--- 纯表写法：
---   dap.adapters.python = { type = "executable", command = "python3", args = { ... } }
---   dap.adapters.delve  = { type = "spawn_tcp", command = "dlv", args = { ... }, ready_pattern = ... }
--- 也接受旧描述符（type 省略或等于 key）：{ command = ..., prepare = ... }
local function normalize_port_args(args)
	local out = {}
	for i, v in ipairs(args or {}) do
		if type(v) == "string" then
			out[i] = v:gsub("%${port}", "{port}")
		else
			out[i] = v
		end
	end
	return out
end

local function resolve_command(cmd, type_name)
	local t = type(cmd)
	if t == "string" then
		return cmd
	end
	if t ~= "table" then
		return nil, Err.new("adapter_command_missing", "adapter command is missing", { type = type_name or "" })
	end
	if vim and vim.fn and vim.fn.executable then
		local tried = {}
		for _, cand in ipairs(cmd) do
			local path = type(cand) == "string" and cand or tostring(cand)
			path = vim.fn.expand and vim.fn.expand(path) or path
			tried[#tried + 1] = path
			if vim.fn.executable(path) == 1 then
				return path
			end
		end
		return nil,
			Err.new(
				"adapter_command_missing",
				"adapter command not found (tried: " .. table.concat(tried, ", ") .. ")",
				{ type = type_name or "" }
			)
	end
	return cmd[1]
end

function M.normalize(name, def)
	if type(def) ~= "table" then
		return nil, Err.new("invalid_adapter", "adapter definition must be a table", { type = tostring(name) })
	end
	local copy = util.copy(def)
	local kind = copy.type
	if kind == "executable" or kind == "server" or kind == "spawn_tcp" then
		local transport
		if kind == "server" and type(copy.executable) == "table" then
			-- nvim-dap 风格：{ type = "server", host = ..., port = "${port}",
			--   executable = { command = ..., args = { "--port", "${port}" } } }
			local exe = copy.executable
			transport = {
				kind = "spawn_tcp",
				command = exe.command or copy.command,
				args = normalize_port_args(exe.args or copy.args),
				ready_pattern = copy.ready_pattern or exe.ready_pattern,
				ready_timeout = copy.ready_timeout or exe.ready_timeout,
				retries = copy.retries or exe.retries,
				cwd = exe.cwd or copy.cwd,
				env = exe.env or copy.env,
			}
		elseif kind == "executable" then
			transport = {
				kind = "stdio",
				command = copy.command,
				args = util.copy(copy.args or {}),
				cwd = copy.cwd,
				env = copy.env,
			}
		elseif kind == "server" then
			transport = {
				kind = "tcp",
				host = copy.host or copy.hostname or "127.0.0.1",
				port = copy.port,
			}
		else
			transport = {
				kind = "spawn_tcp",
				command = copy.command,
				args = util.copy(copy.args or {}),
				ready_pattern = copy.ready_pattern,
				ready_timeout = copy.ready_timeout,
				retries = copy.retries,
				cwd = copy.cwd,
				env = copy.env,
			}
		end
		local out = { type = name, transport = transport }
		for _, k in ipairs({ "aliases", "default_request", "schema", "prepare", "keep", "repl_context" }) do
			out[k] = copy[k]
		end
		return out
	end
	copy.type = name
	return copy
end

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
function M.strip(config, keep)
	local out = {}
	for k, v in pairs(config or {}) do
		out[k] = v
	end
	local keep_set = {}
	for _, k in ipairs(keep or {}) do
		keep_set[k] = true
	end
	for _, k in ipairs(CLIENT_KEYS) do
		if not keep_set[k] then
			out[k] = nil
		end
	end
	for k in pairs(out) do
		if type(k) == "string" and k:sub(1, 2) == "__" and not keep_set[k] then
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

	-- 先把 ${...} 展开掉：prepare 钩子要吃真实路径（否则 cwd="${workspaceFolder}" 时
	-- 连 Cargo.toml 都读不到）。后面还会再 substitute 一次，已展开的串原样通过。
	local substituted, serr = Config.substitute(config, ctx)
	if substituted == nil then
		return nil, serr
	end
	config = substituted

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
		local ok, res, why = pcall(transport, config, ctx)
		if not ok then
			return nil, Err.new("adapter_transport_failed", tostring(res), { type = def.type })
		end
		if res == nil then
			return nil,
				Err.new(
					"adapter_transport_missing",
					type(why) == "string" and why or "adapter has no usable transport",
					{
						type = def.type,
					}
				)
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
	local stripped = M.strip(config, def.keep)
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
	if transport_resolved.command ~= nil then
		local cmd, cerr = resolve_command(transport_resolved.command, def.type)
		if not cmd then
			return nil, cerr
		end
		transport_resolved.command = cmd
	end

	local spec = {
		type = def.type,
		name = config.name or def.type,
		request = config.request or def.default_request or "launch",
		arguments = arguments,
		transport = transport_resolved,
		repl_context = def.repl_context,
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

--- 仅供测试/热重载：清掉全部注册。
--- adapter 描述符由用户自己注册，core 不内置也不自动安装。
function M.reset()
	defs = {}
	return M
end

return M
