-- examples/pytools/lua/dap-pytools/init.lua
-- 发行版助手示例：把"Python 用户每天手动做的事"收进一次 setup。
--
-- 这不是 core 的一部分，而是"一个发行版该长什么样"的参考实现：
--   * venv 探测 → 决定用哪个解释器跑 adapter（prepare 钩子）
--   * "调试当前文件"的默认配置 + 文件类型绑定（config.set_filetype）
--   * 顺手自动发现 .vscode/launch.json
--
-- core 侧只提供两个钩子（prepare / filetypes），其余都是普通意图。

local M = {}

local function executable(path)
	return vim.fn.executable(path) == 1
end

--- 找解释器：显式指定 > 激活的 venv > 向上找 .venv/venv > PATH 里的 python3。
function M.find_python(opts)
	opts = opts or {}
	if opts.python then
		return opts.python
	end
	if vim.env.VIRTUAL_ENV and vim.env.VIRTUAL_ENV ~= "" then
		local candidate = vim.env.VIRTUAL_ENV .. "/bin/python"
		if executable(candidate) then
			return candidate
		end
	end
	local dir = vim.fn.expand("%:p:h")
	if dir == "" then
		dir = vim.fn.getcwd()
	end
	for _ = 1, 20 do
		for _, rel in ipairs({ "/.venv/bin/python", "/venv/bin/python", "/.env/bin/python" }) do
			if executable(dir .. rel) then
				return dir .. rel
			end
		end
		local parent = dir:match("^(.*)/[^/]+$")
		if not parent or parent == "" or parent == dir then
			break
		end
		dir = parent
	end
	local found = vim.fn.exepath("python3")
	if found ~= "" then
		return found
	end
	return "python3"
end

--- debugpy 的字段契约（真实生态里来自 package.json 的 contributes.debuggers）。
function M.schema()
	return {
		launch = {
			type = "object",
			properties = {
				program = { type = "string", order = 1, description = "Script to debug" },
				module = { type = "string", order = 2, description = "Module to run with -m (instead of program)" },
				args = { type = "array", items = { type = "string" }, order = 3, description = "Script arguments" },
				cwd = { type = "string", order = 4, default = "${workspaceFolder}" },
				console = {
					type = "string",
					enum = { "internalConsole", "integratedTerminal" },
					default = "internalConsole",
					order = 5,
				},
				stopOnEntry = { type = { "boolean", "null" }, default = false, order = 6 },
				justMyCode = { type = "boolean", default = true, order = 7 },
			},
		},
		attach = {
			type = "object",
			properties = {
				connect = { type = "object", description = "{host, port}" },
				justMyCode = { type = "boolean", default = true, order = 1 },
			},
		},
	}
end

---@param opts { type:string?, python:string?, name:string?, filetypes:string[]?, launch_json:boolean? }?
function M.setup(opts)
	opts = opts or {}
	local core = require("dap-core")
	local type_name = opts.type or "python"
	local python = M.find_python(opts)
	local name = opts.name or "Python: Current File"

	core.register_adapter({
		type = type_name,
		aliases = { "debugpy", "py" },
		default_request = "launch",
		schema = M.schema(),
		-- prepare：在 schema 校验之前把 transport 拼好。venv 决定的是"用哪个解释器跑 adapter"，
		-- 所以它必须是 transport 的一部分，而不是 launch 参数。
		prepare = function(config)
			config.transport = config.transport
				or {
					kind = "stdio",
					command = python,
					args = { "-m", "debugpy.adapter" },
				}
			return config
		end,
	})

	core.apply({
		type = "config.add",
		config = {
			name = name,
			type = type_name,
			request = "launch",
			program = "${file}",
			console = "internalConsole",
		},
	})

	for _, filetype in ipairs(opts.filetypes or { "python" }) do
		core.apply({ type = "config.set_filetype", filetype = filetype, name = name })
	end

	local discovered
	if opts.launch_json ~= false then
		discovered = require("dap-ext.launchjson").load_discovered(core)
	end

	return { python = python, configuration = name, launch_json = discovered }
end

return M
