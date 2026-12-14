-- dap-ui/repl.lua
-- 持久 REPL 缓冲区：终端风格 + 不可删除的 `dap> ` 提示符。
--
-- 交互：
--   * 最后一行永远是输入行；`dap> ` 用 inline virt_text 画在上面，
--     不属于 buffer 文本，所以 <BS>/<C-w>/<C-u> 都删不掉它，
--     在输入行行首按 <BS> 也不会把上一行并进来
--   * 回车提交：当前输入行变成带回显的 `dap> 表达式` 历史行，结果追加在下面，
--     底部重新出现空的输入行；求值按提交顺序排队，输出插在输入行之前
--   * ↑/↓ 翻历史（替换输入行），Tab 补全，<C-l> 清屏，<C-c> 退出 insert
local M = {}

local state = { buf = nil, win = nil, history = {}, hist_idx = nil, jobs = {}, running = false }

local PROMPT = "dap> "
local HL_NS = nil
local function hl_ns()
	if not HL_NS then
		HL_NS = vim.api.nvim_create_namespace("dap-ui-repl")
	end
	return HL_NS
end

local function core()
	return require("dap-core")
end

local function valid(win)
	return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function split_lines(text)
	return vim.split(tostring(text or ""), "\n", { plain = true })
end

local function buf_valid()
	return state.buf ~= nil and vim.api.nvim_buf_is_valid(state.buf)
end

--- 在最后一行画出不可删除的提示符。
local function refresh_prompt()
	if not buf_valid() then
		return
	end
	local ns = hl_ns()
	vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
	local line = vim.api.nvim_buf_line_count(state.buf) - 1
	vim.api.nvim_buf_set_extmark(state.buf, ns, line, 0, {
		virt_text = { { PROMPT, "Special" } },
		virt_text_pos = "inline",
	})
end

local function cursor_on_input()
	if not (valid(state.win) and buf_valid()) then
		return false
	end
	if vim.api.nvim_win_get_buf(state.win) ~= state.buf then
		return false
	end
	local cur = vim.api.nvim_win_get_cursor(state.win)
	return cur[1] == vim.api.nvim_buf_line_count(state.buf)
end

--- 把若干行插到输入行之前（保持输入行是最后一行）。
local function insert_before_input(lines)
	if not buf_valid() or type(lines) ~= "table" or #lines == 0 then
		return
	end
	local was_input = cursor_on_input()
	local cur = was_input and vim.api.nvim_win_get_cursor(state.win) or nil
	local count = vim.api.nvim_buf_line_count(state.buf)
	vim.api.nvim_buf_set_lines(state.buf, count - 1, count - 1, false, lines)
	if was_input and valid(state.win) and vim.api.nvim_win_get_buf(state.win) == state.buf then
		local newline = vim.api.nvim_buf_line_count(state.buf)
		local col = cur and cur[2] or 0
		local input = vim.api.nvim_buf_get_lines(state.buf, newline - 1, newline, false)[1] or ""
		pcall(vim.api.nvim_win_set_cursor, state.win, { newline, math.min(col, #input) })
	end
	refresh_prompt()
end

local function current_input()
	if not buf_valid() then
		return ""
	end
	local count = vim.api.nvim_buf_line_count(state.buf)
	local line = vim.api.nvim_buf_get_lines(state.buf, count - 1, count, false)[1] or ""
	return line
end

local function set_input(text)
	if not buf_valid() then
		return
	end
	local count = vim.api.nvim_buf_line_count(state.buf)
	local text2 = tostring(text or "")
	vim.api.nvim_buf_set_lines(state.buf, count - 1, count, false, { text2 })
	refresh_prompt()
	if valid(state.win) and vim.api.nvim_get_current_win() == state.win then
		pcall(vim.api.nvim_win_set_cursor, state.win, { count, #text2 })
	end
end

--- 把当前输入行变成 `dap> 表达式` 历史行，并在底部新开一行空输入行。
local function commit_line(expr)
	if not buf_valid() then
		return
	end
	local count = vim.api.nvim_buf_line_count(state.buf)
	vim.api.nvim_buf_set_lines(state.buf, count - 1, count, false, { PROMPT .. tostring(expr or ""), "" })
	refresh_prompt()
	if valid(state.win) then
		local line = vim.api.nvim_buf_line_count(state.buf)
		pcall(vim.api.nvim_win_set_cursor, state.win, { line, 0 })
		if vim.api.nvim_get_current_win() == state.win and vim.api.nvim_win_get_buf(state.win) == state.buf then
			pcall(vim.api.nvim_feedkeys, vim.api.nvim_replace_termcodes("<End>", true, false, true), "n", false)
		end
	end
end

local function append_error(text)
	if not buf_valid() then
		return
	end
	local lines = split_lines(text)
	insert_before_input(lines)
	local count = vim.api.nvim_buf_line_count(state.buf)
	local first = count - #lines - 1
	local ns = hl_ns()
	for i = 1, #lines do
		vim.api.nvim_buf_set_extmark(state.buf, ns, math.max(0, first + i - 1), 0, {
			end_col = #lines[i],
			hl_group = "DiagnosticError",
		})
	end
end

local function eval_expr(expr, frame_id, on_done)
	core().query("evaluate", { expression = expr, frame_id = frame_id, context = "repl" }, function(err, body)
		-- 回调来自 socket（fast event context），buffer 操作必须回主循环
		local lines, is_err
		if err then
			lines = { "✕ " .. tostring(err.message or err) }
			is_err = true
		else
			local text = body and body.result
			if text == nil or text == "" then
				text = "<unavailable>"
			end
			lines = split_lines(text)
		end
		require("dap-ui.util").schedule(function()
			if is_err then
				append_error(table.concat(lines, "\n"))
			else
				insert_before_input(lines)
			end
			if on_done then
				on_done()
			end
		end)
	end)
end

local function process_jobs()
	if state.running or #state.jobs == 0 then
		return
	end
	local job = table.remove(state.jobs, 1)
	state.running = true
	local function next_job()
		state.running = false
		process_jobs()
	end
	local snap = core().snapshot()
	local session = snap and snap.sessions and snap.sessions[1]
	if session and session.stopped then
		-- 有停住线程就用栈顶帧求值（有些 adapter 没有 frame 会拒绝）
		local done = false
		core().query("stack_trace", { thread_id = session.stopped.thread_id }, function(err, res)
			if done then
				return
			end
			done = true
			local frame_id = (not err and res and res[1] and res[1].id) or nil
			eval_expr(job.expr, frame_id, next_job)
		end)
	else
		eval_expr(job.expr, nil, next_job)
	end
end

--- 求值并追加结果。异步（evaluate 往返），错误也追加但不抛。
--- 当前输入行会被提交为 `dap> 表达式` 历史行（脚本直接调用时补一行回显）。
function M.submit(expr)
	expr = (expr or ""):gsub("^%s+", ""):gsub("%s+$", "")
	if expr == "" then
		return false
	end
	if #state.history == 0 or state.history[#state.history] ~= expr then
		table.insert(state.history, expr)
		if #state.history > 100 then
			table.remove(state.history, 1)
		end
	end
	state.hist_idx = nil
	if buf_valid() and current_input() == expr then
		commit_line(expr)
	elseif buf_valid() then
		insert_before_input({ PROMPT .. expr })
	end
	state.jobs[#state.jobs + 1] = { expr = expr }
	process_jobs()
	return true
end

--- 补全当前输入（supportsCompletionsRequest）。
function M.complete()
	local text = current_input()
	local snap = core().snapshot()
	local session = snap and snap.sessions and snap.sessions[1]
	local function done(err, body)
		if err or not body then
			return
		end
		local items = {}
		for _, t in ipairs(body or {}) do
			table.insert(items, type(t) == "table" and (t.text or t.label or "") or tostring(t))
		end
		items = vim.tbl_filter(function(s)
			return s ~= ""
		end, items)
		if #items == 0 then
			return
		end
		if #items == 1 then
			set_input(text .. items[1])
			return
		end
		vim.ui.select(items, { prompt = "补全" }, function(choice)
			if choice then
				set_input(text .. choice)
			end
		end)
	end
	if session and session.stopped then
		core().query("stack_trace", { thread_id = session.stopped.thread_id }, function(err, res)
			local fid = (not err and res and res[1] and res[1].id) or nil
			core().query("completions", { text = text, column = #text + 1, frame_id = fid, line = 1 }, done)
		end)
	else
		core().query("completions", { text = text, column = #text + 1, line = 1 }, done)
	end
end

local function submit_current()
	local expr = current_input()
	if expr:gsub("%s", "") == "" then
		vim.cmd("startinsert!")
		return
	end
	M.submit(expr)
	vim.cmd("startinsert!")
end

local function hist(delta)
	if #state.history == 0 then
		return
	end
	local idx = state.hist_idx or (#state.history + 1)
	idx = math.max(1, math.min(#state.history + 1, idx + delta))
	if idx == #state.history + 1 then
		state.hist_idx = nil
		set_input("")
	else
		state.hist_idx = idx
		set_input(state.history[idx])
	end
end

local function clear()
	if not buf_valid() then
		return
	end
	vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, { "" })
	refresh_prompt()
	if valid(state.win) and vim.api.nvim_get_current_win() == state.win then
		pcall(vim.api.nvim_win_set_cursor, state.win, { 1, 0 })
	end
end

--- 老 buffer 的最后一行可能还带着实实在在的 `dap> ` 文本（旧版本直接把提示符写进 buffer）：
--- 打开时把输入行上的提示符剥掉，改用 virt_text 画。
local function migrate_legacy(buf)
	if not (buf and vim.api.nvim_buf_is_valid(buf)) then
		return
	end
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	if #lines == 0 then
		return
	end
	local last = #lines
	if lines[last]:sub(1, #PROMPT) == PROMPT then
		lines[last] = lines[last]:sub(#PROMPT + 1)
		vim.api.nvim_buf_set_lines(buf, last - 1, last, false, { lines[last] })
	end
end

function M.open(opts)
	opts = opts or {}
	if state.buf and vim.api.nvim_buf_is_valid(state.buf) and (opts.win or (state.win and valid(state.win))) then
		local win = opts.win and vim.api.nvim_win_is_valid(opts.win) and opts.win or state.win
		refresh_prompt()
		if opts.win then
			-- 由宿主窗口（如 dap-view 布局）接管显示：不新建窗口、不改 winbar/焦点
			vim.api.nvim_win_set_buf(win, state.buf)
			state.win = win
			if opts.insert ~= false then
				vim.api.nvim_set_current_win(win)
				local last = vim.api.nvim_buf_line_count(state.buf)
				local input = vim.api.nvim_buf_get_lines(state.buf, last - 1, last, false)[1] or ""
				pcall(vim.api.nvim_win_set_cursor, win, { last, #input })
				vim.cmd("startinsert!")
			end
			return win, state.buf
		end
		vim.api.nvim_set_current_win(state.win)
		vim.cmd("startinsert!")
		return state.win, state.buf
	end
	local buf = state.buf
	if not (buf and vim.api.nvim_buf_is_valid(buf)) then
		buf = vim.api.nvim_create_buf(false, true)
		vim.bo[buf].buftype = "nofile"
		vim.bo[buf].swapfile = false
		vim.bo[buf].filetype = "dap-repl"
		pcall(vim.api.nvim_buf_set_name, buf, "dap-repl://console")
		-- REPL 永远可编辑：最后一行就是输入行（不能 modifiable=false，否则 startinsert 报 E21）
		vim.bo[buf].modifiable = true
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "" })
	else
		migrate_legacy(buf)
	end
	local anchor = vim.api.nvim_get_current_win()
	local win
	if opts.win and vim.api.nvim_win_is_valid(opts.win) then
		win = opts.win
		vim.api.nvim_win_set_buf(win, buf)
	else
		vim.cmd("botright " .. (opts.height or 8) .. "new")
		win = vim.api.nvim_get_current_win()
		vim.api.nvim_win_set_buf(win, buf)
		vim.wo[win].winfixheight = true
		if not opts.no_winbar then
			vim.wo[win].winbar = " REPL"
		end
		vim.api.nvim_set_current_win(anchor)
		vim.api.nvim_set_current_win(win)
	end
	state.buf, state.win = buf, win
	refresh_prompt()
	local function map(lhs, fn, mode)
		vim.keymap.set(mode or "i", lhs, fn, { buffer = buf, silent = true, nowait = true })
	end
	map("<CR>", submit_current, "i")
	map("<CR>", function()
		submit_current()
	end, "n")
	map("<Tab>", function()
		vim.schedule(M.complete)
	end, "i")
	map("<Up>", function()
		hist(-1)
	end, "i")
	map("<Down>", function()
		hist(1)
	end, "i")
	map("<C-l>", clear, "i")
	map("<C-c>", function()
		vim.cmd("stopinsert")
	end, "i")
	-- 输入行行首的 <BS>/<C-h> 不能把上一行并进来，也不能删提示符
	map("<BS>", function()
		if cursor_on_input() and vim.api.nvim_win_get_cursor(state.win)[2] == 0 then
			return
		end
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<BS>", true, false, true), "n", false)
	end, "i")
	map("<C-h>", function()
		if cursor_on_input() and vim.api.nvim_win_get_cursor(state.win)[2] == 0 then
			return
		end
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<BS>", true, false, true), "n", false)
	end, "i")
	if not opts.no_winbar then
		vim.keymap.set("n", "q", function()
			M.close()
		end, { buffer = buf, silent = true, desc = "dap-ui: 关掉 REPL" })
	end
	if not opts.win then
		vim.api.nvim_set_current_win(anchor)
		vim.api.nvim_set_current_win(win)
		local last = vim.api.nvim_buf_line_count(buf)
		local input = vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1] or ""
		pcall(vim.api.nvim_win_set_cursor, win, { last, #input })
		vim.cmd("startinsert!")
	end
	return win, buf
end

function M.close()
	if state.win and valid(state.win) then
		pcall(vim.api.nvim_win_close, state.win, true)
	end
	if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
		pcall(vim.api.nvim_buf_delete, state.buf, { force = true })
	end
	state.buf, state.win = nil, nil
end

function M.toggle(opts)
	if state.win and valid(state.win) then
		M.close()
		return nil
	end
	return M.open(opts)
end

function M.bufnr()
	return state.buf
end

function M.winid()
	return state.win
end

--- 测试用：清空历史与队列。
function M._reset()
	state.history = {}
	state.hist_idx = nil
	state.jobs = {}
	state.running = false
end

return M
