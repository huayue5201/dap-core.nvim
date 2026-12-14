-- dap-ui/terminal.lua
-- runInTerminal 的 UI 实现：把 adapter 要在"终端里跑"的进程放到 nvim 的 terminal 里，
-- 这样 debuggee 的 stdout/stderr 用户能看见（core 的默认实现是 uv.spawn，无窗口）。
--
-- 语义边界：这是"回应 adapter 的反向请求"，不是 core 的职责。core 只要求实现者
-- 启动进程并回报 pid；窗口、布局、退出后关不关窗口都归 UI。

local M = {}

local state = {
	cfg = {
		enabled = true,
		split = "botright 10split",
		auto_close = true, -- 进程退出就关窗口
		keep_focus = false, -- 默认把焦点给终端（用户通常想看见输出）
	},
	items = {}, -- { job, win, bufnr, title }
	_listeners = {},
}

function M.setup(opts)
	opts = opts or {}
	for k, v in pairs(opts) do
		state.cfg[k] = v
	end
	if state.cfg.enabled then
		M.install()
	end
end

function M._changed()
	for _, fn in ipairs(state._listeners) do
		pcall(fn, M.list())
	end
end

function M.on_change(fn)
	table.insert(state._listeners, fn)
	return function()
		for i, f in ipairs(state._listeners) do
			if f == fn then
				table.remove(state._listeners, i)
				return
			end
		end
	end
end

--- 当前打开的终端（{ job, win, bufnr, title, alive }）。
function M.list()
	local out = {}
	for _, item in ipairs(state.items) do
		out[#out + 1] = {
			job = item.job,
			win = item.win,
			bufnr = item.bufnr,
			title = item.title,
			alive = vim.api.nvim_win_is_valid(item.win),
		}
	end
	return out
end

function M.count()
	return #state.items
end

local function forget(job)
	for i, item in ipairs(state.items) do
		if item.job == job then
			table.remove(state.items, i)
			return item
		end
	end
end

--- 关掉某个终端窗口（不会杀进程：进程自己退出由 on_exit 处理）。
function M.close(job)
	local item = forget(job)
	if item and vim.api.nvim_win_is_valid(item.win) then
		pcall(vim.api.nvim_win_close, item.win, true)
	end
	M._changed()
end

function M.close_all()
	for i = #state.items, 1, -1 do
		local item = state.items[i]
		table.remove(state.items, i)
		if vim.api.nvim_win_is_valid(item.win) then
			pcall(vim.api.nvim_win_close, item.win, true)
		end
		if item.job and item.job > 0 then
			pcall(vim.fn.jobstop, item.job)
		end
	end
	M._changed()
end

local function window_for_terminal()
	local prev = vim.api.nvim_get_current_win()
	vim.cmd(state.cfg.split)
	return prev, vim.api.nvim_get_current_win()
end

--- 回应 runInTerminal：spec = { kind, cwd, args, env, title }
---@param cb fun(body:table)  回调里给 adapter 回 { processId, shellProcessId }
---@return boolean ok
function M.run(spec, cb)
	spec = spec or {}
	if not state.cfg.enabled then
		return false
	end
	-- 反向请求来自 socket 回调（fast event context），开窗口必须先回到主循环
	if vim.in_fast_event() then
		vim.schedule(function()
			M.run(spec, cb)
		end)
		return true
	end
	local args = spec.args or {}
	if #args == 0 then
		return false
	end

	-- adapter 给的 env 可能是数字/布尔，jobstart 只认字符串；空表也别传（E475）
	local env = nil
	if type(spec.env) == "table" then
		local list = {}
		for k, v in pairs(spec.env) do
			if type(k) == "string" and v ~= nil then
				list[k] = tostring(v)
			end
		end
		if next(list) ~= nil then
			env = list
		end
	end

	local prev_win, win = window_for_terminal()
	-- term=true 要求当前 buffer 是"未修改的空 buffer"；新开的 split 里通常还是源码 buffer
	local scratch = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_win_set_buf(win, scratch)
	local job = vim.fn.jobstart(args, {
		term = true,
		cwd = spec.cwd,
		env = env,
		on_exit = function(job_id, code)
			vim.schedule(function()
				local item = forget(job_id)
				if item and state.cfg.auto_close and vim.api.nvim_win_is_valid(item.win) then
					pcall(vim.api.nvim_win_close, item.win, true)
				end
				M._changed()
				if item and item.on_exit then
					pcall(item.on_exit, code)
				end
			end)
		end,
	})
	if job <= 0 then
		pcall(vim.api.nvim_win_close, win, true)
		return false
	end

	local bufnr = vim.api.nvim_win_get_buf(win)
	vim.bo[bufnr].bufhidden = state.cfg.auto_close and "wipe" or "hide"
	vim.wo[win].number = false
	vim.wo[win].signcolumn = "no"
	vim.wo[win].winfixheight = true
	pcall(vim.api.nvim_buf_set_name, bufnr, "dap://term/" .. tostring(job))
	table.insert(state.items, {
		job = job,
		win = win,
		bufnr = bufnr,
		title = spec.title,
	})

	if state.cfg.keep_focus and vim.api.nvim_win_is_valid(prev_win) then
		vim.api.nvim_set_current_win(prev_win)
	end
	M._changed()

	if cb then
		cb({ processId = job, shellProcessId = job })
	end
	return true
end

--- 装进 core：之后 initialize 会声明 supportsRunInTerminalRequest。
function M.install()
	require("dap-core.env").configure({
		run_in_terminal = function(spec, cb)
			return M.run(spec, cb)
		end,
	})
end

M.state = state

return M
