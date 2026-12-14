-- dap-ui/keymaps.lua
-- 标准调试键位（F5/F9/F10/F11）。只在用户显式调用 apply() 时生效，
-- 不 setup 就偷偷占键位是插件惹人厌的最快方式。
--
-- 每个动作都是一层薄适配：读 snapshot 决定"该 continue 还是 launch"，
-- 然后把意图交给 core。没有按键自己维护的状态。

local M = {}

local function core()
	return require("dap-core")
end

local function notify_err(err)
	if err and err.message then
		vim.notify("dap: " .. err.message, vim.log.levels.WARN)
	end
end

--- 动作表：name -> fun()。测试可以单独调，不必模拟按键。
M.actions = {
	continue_or_launch = function()
		local c = core()
		local snap = c.snapshot()
		if snap and snap.stopped then
			local _, err = c.apply({ type = "session.resume" })
			return notify_err(err)
		end
		return require("dap-ui").launch()
	end,
	stop = function()
		local _, err = core().apply({ type = "session.stop", reason = "terminate" })
		return notify_err(err)
	end,
	restart = function()
		local _, err = core().apply({ type = "session.restart" })
		return notify_err(err)
	end,
	--- 断点：当前 buffer 的当前行（无文件名就没有"位置"可记）
	toggle_breakpoint = function()
		local name = vim.api.nvim_buf_get_name(0)
		if name == "" then
			return notify_err({ message = "buffer 没有文件名，无法下断点" })
		end
		local line = vim.api.nvim_win_get_cursor(0)[1]
		local _, err = core().apply({ type = "breakpoint.toggle_at", anchor = { path = name, line = line } })
		return notify_err(err)
	end,
	step_over = function()
		local _, err = core().apply({ type = "session.step", kind = "next" })
		return notify_err(err)
	end,
	step_into = function()
		local _, err = core().apply({ type = "session.step", kind = "stepIn" })
		return notify_err(err)
	end,
	step_out = function()
		local _, err = core().apply({ type = "session.step", kind = "stepOut" })
		return notify_err(err)
	end,
	pause = function()
		local _, err = core().apply({ type = "session.pause" })
		return notify_err(err)
	end,
	--- 运行到光标：当前行 + 当前文件（一次性断点，命中后自动消失）
	run_to_cursor = function()
		local name = vim.api.nvim_buf_get_name(0)
		if name == "" then
			return notify_err({ message = "buffer 没有文件名，无法运行到光标" })
		end
		local line = vim.api.nvim_win_get_cursor(0)[1]
		local _, err = core().run_to_cursor(line, { path = name })
		return notify_err(err)
	end,
	toggle_panel = function()
		require("dap-ui.panel").toggle()
	end,
	evaluate = function()
		return require("dap-ui").hover()
	end,
}

M.defaults = {
	["<F5>"] = { action = "continue_or_launch", desc = "dap: 继续 / 启动" },
	["<S-F5>"] = { action = "stop", desc = "dap: 停止" },
	["<F9>"] = { action = "toggle_breakpoint", desc = "dap: 切换断点" },
	["<F10>"] = { action = "step_over", desc = "dap: 单步跳过" },
	["<F11>"] = { action = "step_into", desc = "dap: 单步进入" },
	["<S-F11>"] = { action = "step_out", desc = "dap: 单步跳出" },
	["<F6>"] = { action = "pause", desc = "dap: 暂停" },
	["<leader>du"] = { action = "toggle_panel", desc = "dap: 面板开关" },
	["<leader>dR"] = { action = "run_to_cursor", desc = "dap: 运行到光标" },
}

--- 应用键位。
---@param opts table? { mappings = { lhs -> action|fun() }, defaults = boolean, prefix = string }
function M.apply(opts)
	opts = opts or {}
	local mappings = {}
	if opts.defaults ~= false then
		for lhs, def in pairs(M.defaults) do
			mappings[lhs] = def
		end
	end
	for lhs, def in pairs(opts.mappings or {}) do
		mappings[opts.prefix and (opts.prefix .. lhs) or lhs] = def
	end
	local out = {}
	for lhs, def in pairs(mappings) do
		local fn, desc
		if type(def) == "function" then
			fn, desc = def, "dap"
		elseif type(def) == "string" then
			fn, desc = M.actions[def], "dap: " .. def
		else
			fn = M.actions[def.action]
			desc = def.desc or ("dap: " .. tostring(def.action))
		end
		assert(fn, "unknown dap-ui keymap action: " .. tostring(type(def) == "table" and def.action or def))
		local lhs_final = type(lhs) == "string" and lhs:gsub("<leader>", vim.g.mapleader or "\\") or lhs
		vim.keymap.set("n", lhs_final, function()
			local ok, err = pcall(fn)
			if not ok then
				vim.notify("dap: " .. tostring(err), vim.log.levels.ERROR)
			end
		end, { desc = desc, silent = true })
		out[lhs_final] = desc
	end
	return out
end

M.DEFAULTS = M.defaults

return M
