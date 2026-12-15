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

local jump_breakpoint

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
			return notify_err({ message = "buffer has no file name, cannot set a breakpoint" })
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
	step_into_target = function()
		return require("dap-ui").step_into_target()
	end,
	pause = function()
		local _, err = core().apply({ type = "session.pause" })
		return notify_err(err)
	end,
	--- 运行到光标：当前行 + 当前文件（一次性断点，命中后自动消失）
	run_to_cursor = function()
		local name = vim.api.nvim_buf_get_name(0)
		if name == "" then
			return notify_err({ message = "buffer has no file name, cannot run to cursor" })
		end
		local line = vim.api.nvim_win_get_cursor(0)[1]
		local _, err = core().run_to_cursor(line, { path = name })
		return notify_err(err)
	end,
	toggle_panel = function()
		require("dap-ui").toggle_panel()
	end,
	evaluate = function()
		return require("dap-ui").hover()
	end,
	--- 让执行指针跳到当前行（gotoTargets + goto）
	goto_current_line = function()
		local c = core()
		local snap = c.snapshot()
		if not (snap and snap.stopped) then
			return notify_err({ message = "no stopped session, cannot move the execution point" })
		end
		local name = vim.api.nvim_buf_get_name(0)
		local line = vim.api.nvim_win_get_cursor(0)[1]
		local _, err = c.apply({ type = "session.goto", line = line, path = name ~= "" and name or nil })
		return notify_err(err)
	end,
	--- 跨文件跳断点：]B 下一个，[B 上一个（按路径、行号排序，末尾循环）
	next_breakpoint = function()
		return jump_breakpoint(1)
	end,
	prev_breakpoint = function()
		return jump_breakpoint(-1)
	end,
	launch_last = function()
		return require("dap-ui.launch").launch_last()
	end,
	toggle_log = function()
		require("dap-ui.logview").toggle()
	end,
	toggle_repl_buffer = function()
		require("dap-ui.repl").toggle()
	end,
}

jump_breakpoint = function(delta)
	local c = core()
	local snap = c.snapshot()
	local list = {}
	for _, bp in ipairs(snap and snap.breakpoints and snap.breakpoints.list or {}) do
		local p = bp.payload or {}
		local path = p.source and p.source.path
		if bp.enabled ~= false and path and type(p.line) == "number" then
			list[#list + 1] = { path = path, line = p.line }
		end
	end
	if #list == 0 then
		return notify_err({ message = "no breakpoints" })
	end
	table.sort(list, function(a, b)
		if a.path ~= b.path then
			return a.path < b.path
		end
		return a.line < b.line
	end)
	local cur_path = vim.api.nvim_buf_get_name(0)
	local cur_line = vim.api.nvim_win_get_cursor(0)[1]
	-- 找当前所在位置：同文件里 >= cur_line 的第一个；找不到就按顺序循环
	local idx = nil
	for i, b in ipairs(list) do
		if b.path == cur_path and b.line == cur_line then
			idx = i
			break
		end
	end
	local target
	if idx then
		target = list[((idx - 1 + delta) % #list) + 1]
	else
		-- 从当前光标位置出发：下一个是严格大于当前行/路径的
		local best
		for _, b in ipairs(list) do
			local after = (b.path > cur_path) or (b.path == cur_path and b.line > cur_line)
			local before = (b.path < cur_path) or (b.path == cur_path and b.line < cur_line)
			if delta > 0 and after then
				best = b
				break
			elseif delta < 0 and before then
				best = b
			end
		end
		if best then
			target = best
		else
			-- wrap
			target = delta > 0 and list[1] or list[#list]
		end
	end
	if not target then
		return
	end
	if target.path == cur_path then
		pcall(vim.api.nvim_win_set_cursor, 0, { target.line, 0 })
	else
		vim.cmd("edit " .. vim.fn.fnameescape(target.path))
		pcall(vim.api.nvim_win_set_cursor, 0, { target.line, 0 })
	end
end

M.defaults = {
	["<F5>"] = { action = "continue_or_launch", desc = "dap: continue / launch" },
	["<S-F5>"] = { action = "stop", desc = "dap: stop" },
	["<F9>"] = { action = "toggle_breakpoint", desc = "dap: toggle breakpoint" },
	["<F10>"] = { action = "step_over", desc = "dap: step over" },
	["<F11>"] = { action = "step_into", desc = "dap: step into" },
	["<S-F11>"] = { action = "step_out", desc = "dap: step out" },
	["<F6>"] = { action = "pause", desc = "dap: pause" },
	["<leader>du"] = { action = "toggle_panel", desc = "dap: toggle panel" },
	["<leader>dR"] = { action = "run_to_cursor", desc = "dap: run to cursor" },
	["<leader>dg"] = { action = "goto_current_line", desc = "dap: move execution pointer to current line" },
	["<leader>dL"] = { action = "launch_last", desc = "dap: launch last configuration" },
	["<leader>dl"] = { action = "toggle_log", desc = "dap: wire log window" },
	["<leader>dr"] = { action = "toggle_repl_buffer", desc = "dap: REPL buffer" },
	["<leader>di"] = { action = "step_into_target", desc = "dap: step into target" },
	["]B"] = { action = "next_breakpoint", desc = "dap: next breakpoint" },
	["[B"] = { action = "prev_breakpoint", desc = "dap: previous breakpoint" },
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
