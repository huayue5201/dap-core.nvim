-- dap-ui/defaults.lua
-- 默认启动体验：读项目的 launch.json、给常见的 filetype 生成一条"能直接跑"的配置。
--
-- 纪律：这里只调 core 的公开 API（config.add / config.set_filetype / configurations），
-- 生成的配置就是普通配置——用户能在配置表单里改、能删、能落盘，不是隐藏状态。

local util = require("dap-ui.util")

local M = {}

local opts = { enabled = true, discover = true, filetypes = true, raw = "" }

--- 语言模板：只有对应 adapter 已经注册时才生效（没装调试器就不给假配置）。
--- keys: 额外的 launch 参数；程序路径尽量用 VS Code 变量，由 core 的配置层展开。
M.LANGUAGES = {
	python = {
		type = "debugpy",
		label = "Python",
		config = function()
			return {
				type = "debugpy",
				request = "launch",
				program = "${file}",
				cwd = "${workspaceFolder}",
				console = "internalConsole",
				justMyCode = true,
			}
		end,
	},
	go = {
		type = "delve",
		label = "Go",
		config = function()
			return {
				type = "delve",
				request = "launch",
				mode = "debug",
				program = "${file}",
			}
		end,
	},
	rust = {
		type = "lldb",
		label = "Rust",
		config = function()
			return {
				type = "lldb",
				request = "launch",
				program = "${workspaceFolder}/target/debug/${workspaceFolderBasename}",
				cwd = "${workspaceFolder}",
				-- lldb-dap 不写这个就会把表达式当 C/C++ 求值，且 Rust 局部变量取不到
				sourceLanguages = { "rust" },
			}
		end,
	},
	c = {
		type = "lldb",
		label = "C",
		config = function()
			return {
				type = "lldb",
				request = "launch",
				program = "${fileDirname}/a.out",
				cwd = "${workspaceFolder}",
			}
		end,
	},
	cpp = {
		type = "lldb",
		label = "C++",
		config = function()
			return {
				type = "lldb",
				request = "launch",
				program = "${fileDirname}/a.out",
				cwd = "${workspaceFolder}",
			}
		end,
	},
	cs = {
		type = "netcoredbg",
		label = "C#",
		config = function()
			return {
				type = "netcoredbg",
				request = "launch",
				program = "${workspaceFolder}/bin/Debug/${workspaceFolderBasename}.dll",
				cwd = "${workspaceFolder}",
			}
		end,
	},
	javascript = {
		type = "js",
		label = "JavaScript",
		config = function()
			return {
				type = "js",
				request = "launch",
				program = "${file}",
				cwd = "${workspaceFolder}",
			}
		end,
	},
	typescript = {
		type = "js",
		label = "TypeScript",
		config = function()
			return {
				type = "js",
				request = "launch",
				program = "${file}",
				cwd = "${workspaceFolder}",
			}
		end,
	},
}

--- 这个 filetype 有没有可用的语言模板（adapter 已注册）。
function M.language_for(filetype)
	local lang = filetype and M.LANGUAGES[filetype]
	if not lang then
		return nil
	end
	local core = require("dap-core")
	for _, a in ipairs(core.adapters()) do
		local t = type(a) == "table" and a.type or a
		if t == lang.type then
			return lang
		end
	end
	return nil
end

--- 由语言模板生成一条配置表（不改注册表）。
function M.build(filetype, name)
	local lang = M.language_for(filetype)
	if not lang then
		return nil
	end
	local config = lang.config()
	config.name = name or (lang.label .. ": Current File")
	return config
end

--- 按当前 buffer 的 filetype 确保有一条绑定好的配置。
--- 已有绑定 / 已有同名配置时不重复加。
function M.ensure_config(filetype)
	if not opts.filetypes then
		return nil
	end
	local core = require("dap-core")
	filetype = filetype or (vim and vim.bo and vim.bo.filetype) or ""
	if filetype == "" then
		return nil
	end
	local bound = core.default_configuration(filetype)
	if bound then
		return bound
	end
	local config = M.build(filetype)
	if not config then
		return nil
	end
	local existing
	for _, c in ipairs(core.configurations()) do
		if c.name == config.name then
			existing = c
			break
		end
	end
	if not existing then
		local res, err = core.apply({ type = "config.add", config = config })
		if err then
			return nil
		end
		existing = type(res) == "table" and (res.configuration or res.config or res) or nil
	end
	core.apply({ type = "config.set_filetype", filetype = filetype, name = config.name })
	return config
end

--- 读项目里的 launch.json（向上找 .vscode/launch.json，遇 .git 停）。
function M.load_launch_json(path_or_opts)
	local ok, launchjson = pcall(require, "dap-ext.launchjson")
	if not ok then
		return nil
	end
	local core = require("dap-core")
	local opts
	if type(path_or_opts) == "string" then
		-- 具体文件路径：直接读；目录：从目录往上找
		if vim and vim.fn and vim.fn.isdirectory(path_or_opts) == 1 then
			opts = { dir = path_or_opts }
		else
			return launchjson.load(core, path_or_opts)
		end
	else
		opts = path_or_opts
	end
	return launchjson.load_discovered(core, opts)
end

local function autocmds()
	local group = vim.api.nvim_create_augroup("DapCoreUI defaults", { clear = true })
	vim.api.nvim_create_autocmd({ "FileType", "BufEnter" }, {
		group = group,
		callback = function()
			-- 只在真正有文件名的 buffer 上生成（空 buffer 生成"当前文件"配置没意义）
			local name = vim.api.nvim_buf_get_name(0)
			if name ~= "" then
				M.ensure_config(vim.bo.filetype)
			end
		end,
	})
	return group
end

--- 在 dap-ui.setup 里调用。opts: { enabled, discover, filetypes }
function M.setup(o)
	o = o or {}
	opts = {
		enabled = o.enabled ~= false,
		discover = o.discover ~= false,
		filetypes = o.filetypes ~= false,
		raw = o,
	}
	if not opts.enabled then
		return M
	end
	if opts.discover then
		local ok, _, err = pcall(M.load_launch_json)
		if ok and err and err.message then
			util.schedule(function()
				vim.notify("dap-ui: failed to load launch.json: " .. tostring(err.message), vim.log.levels.WARN)
			end)
		end
	end
	if opts.filetypes then
		pcall(autocmds)
		M.ensure_config()
	end
	return M
end

--- 测试用：清掉 opts（不删配置）。
function M._reset()
	opts = { enabled = true, discover = true, filetypes = true, raw = "" }
	pcall(vim.api.nvim_del_augroup_by_name, "DapCoreUI defaults")
end

return M
