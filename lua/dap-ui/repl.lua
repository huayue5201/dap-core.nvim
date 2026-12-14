-- dap-ui/repl.lua
-- 终端风格 REPL 缓冲区：没有 `dap> ` 提示符，就是一个"边打边看"的滚动输出区。
--
-- 交互（和终端一致）：
--   * 最后一行永远是输入行（光标停在那里，insert 模式）
--   * 回车提交当前行：这一行原样留在 buffer 里当作回显，结果追加在它下面，
--     底部重新出现一个空输入行；求值期间可以继续打下一行，结果按提交顺序回来
--   * ↑/↓ 翻历史（替换输入行），Tab 补全，<C-l> 清屏，<C-c> 退出 insert
--   * 任何输出都插在"最后一行（输入行）"之前，所以正在打的内容不会被冲掉
--
-- 和 panel 的 console section 的区别：console 是"日志 + 一次性 prompt"，
-- 这里是一个可以一直开着的交互 buffer（带历史、带补全）。

local M = {}

local state = { buf = nil, win = nil, history = {}, hist_idx = nil, jobs = {}, running = false }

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

--- 光标是否停在输入行（最后一行）。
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

--- 把若干行插到输入行之前（保持输入行是最后一行、内容不丢）。
local function insert_before_input(lines)
	local buf = state.buf
	if not (buf and vim.api.nvim_buf_is_valid(buf)) or type(lines) ~= "table" or #lines == 0 then
		return
	end
	local was_input = cursor_on_input()
	local cur = was_input and vim.api.nvim_win_get_cursor(state.win) or nil
	local count = vim.api.nvim_buf_line_count(buf)
	vim.api.nvim_buf_set_lines(buf, count - 1, count - 1, false, lines)
	if was_input and valid(state.win) and vim.api.nvim_win_get_buf(state.win) == buf then
		local newline = vim.api.nvim_buf_line_count(buf)
		local col = cur and cur[2] or 0
		local input = vim.api.nvim_buf_get_lines(buf, newline - 1, newline, false)[1] or ""
		pcall(vim.api.nvim_win_set_cursor, state.win, { newline, math.min(col, #input) })
	end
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
	vim.api.nvim_buf_set_lines(state.buf, count - 1, count, false, { tostring(text or "") })
	if valid(state.win) and vim.api.nvim_get_current_win() == state.win then
		local text2 = tostring(text or "")
		pcall(vim.api.nvim_win_set_cursor, state.win, { count, #text2 })
	end
end

--- 把当前输入行"提交"为历史行，并在底部新开一行空输入行。
local function commit_line(text)
	local buf = state.buf
	if not (buf and vim.api.nvim_buf_is_valid(buf)) then
		return
	end
	local count = vim.api.nvim_buf_line_count(buf)
	vim.api.nvim_buf_set_lines(buf, count - 1, count, false, { text, "" })
	local line = vim.api.nvim_buf_line_count(buf)
	if valid(state.win) then
		pcall(vim.api.nvim_win_set_cursor, state.win, { line, 0 })
		if vim.api.nvim_get_current_win() == state.win and vim.api.nvim_win_get_buf(state.win) == buf then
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
	vim.api.nvim_buf_clear_namespace(state.buf, hl_ns(), 0, -1)
	for i = 1, #lines do
		vim.api.nvim_buf_set_extmark(state.buf, hl_ns(), math.max(0, first + i - 1), 0, {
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
--- 传入的表达式会作为一行留在 buffer 中（终端回显），底部自动补新的空输入行。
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
	-- 如果调用方给的是当前输入行的内容，commit_line 会把它留在历史里；
	-- 否则（脚本/命令直接调用）也补一行回显。
	local input = current_input()
	if buf_valid() and input == expr then
		commit_line(expr)
	elseif buf_valid() then
		insert_before_input({ expr })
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
	vim.api.nvim_buf_clear_namespace(state.buf, hl_ns(), 0, -1)
	if valid(state.win) and vim.api.nvim_get_current_win() == state.win then
		pcall(vim.api.nvim_win_set_cursor, state.win, { 1, 0 })
	end
end

--- 老版本的 buffer 里每一行都带 `dap> ` 前缀：打开时统一清掉，避免残留旧提示符。
local function migrate_legacy(buf)
	if not (buf and vim.api.nvim_buf_is_valid(buf)) then
		return
	end
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	if #lines == 0 then
		return
	end
	local changed = false
	for i, l in ipairs(lines) do
		if l:sub(1, 5) == "dap> " then
			lines[i] = l:sub(6)
			changed = true
		end
	end
	if changed then
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	end
end

function M.open(opts)
	opts = opts or {}
	if state.buf and vim.api.nvim_buf_is_valid(state.buf) and (opts.win or (state.win and valid(state.win))) then
		local win = opts.win and vim.api.nvim_win_is_valid(opts.win) and opts.win or state.win
		if opts.win then
			-- 由宿主窗口（如 dap-view 布局）接管显示：不新建窗口、不改 winbar/焦点
			vim.api.nvim_win_set_buf(win, state.buf)
			state.win = win
			if opts.insert ~= false then
				vim.api.nvim_set_current_win(win)
				local last = vim.api.nvim_buf_line_count(state.buf)
				pcall(
					vim.api.nvim_win_set_cursor,
					win,
					{ last, #(vim.api.nvim_buf_get_lines(state.buf, last - 1, last, false)[1] or "") }
				)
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
		-- 终端风格：缓冲区一直可编辑（输入行就是最后一行）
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
	if not opts.no_winbar then
		vim.keymap.set("n", "q", function()
			M.close()
		end, { buffer = buf, silent = true, desc = "dap-ui: 关掉 REPL" })
	end
	if not opts.win then
		vim.api.nvim_set_current_win(anchor)
		vim.api.nvim_set_current_win(win)
		local last = vim.api.nvim_buf_line_count(buf)
		pcall(vim.api.nvim_win_set_cursor, win, { last, 0 })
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
