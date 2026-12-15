-- dap-ui/repl.lua
-- 持久 REPL 缓冲区：`dap> ` 提示符是输入行里的真实文本，但被保护不能删。
--
-- 交互：
--   * 最后一行永远是输入行，形如 `dap> 当前输入`；光标只在提示符之后活动
--   * <BS>/<C-h>/<C-w>/<C-u>/<Left>/<Home> 在提示符边界被拦截，删不掉提示符也并不到上一行
--   * 回车提交：当前行原样变成历史行，结果追加在下面，底部重新出现 `dap> ` 空输入行；
--     求值按提交顺序排队，输出插在输入行之前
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

--- 保证最后一行以提示符开头（输入行就是 buffer 里的真实文本）。
local function ensure_prompt()
	if not buf_valid() then
		return
	end
	local count = vim.api.nvim_buf_line_count(state.buf)
	local line = vim.api.nvim_buf_get_lines(state.buf, count - 1, count, false)[1] or ""
	if line:sub(1, #PROMPT) ~= PROMPT then
		local rest = line:match("^dap>%s?(.*)$") or line
		vim.api.nvim_buf_set_lines(state.buf, count - 1, count, false, { PROMPT .. rest })
	end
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
	ensure_prompt()
end

local function current_input()
	if not buf_valid() then
		return ""
	end
	local count = vim.api.nvim_buf_line_count(state.buf)
	local line = vim.api.nvim_buf_get_lines(state.buf, count - 1, count, false)[1] or ""
	local rest = line:match("^dap>%s?(.*)$")
	if rest ~= nil then
		return rest
	end
	return line
end

local function set_input(text)
	if not buf_valid() then
		return
	end
	local count = vim.api.nvim_buf_line_count(state.buf)
	local text2 = PROMPT .. tostring(text or "")
	vim.api.nvim_buf_set_lines(state.buf, count - 1, count, false, { text2 })
	ensure_prompt()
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
	local input = PROMPT .. tostring(expr or "")
	vim.api.nvim_buf_set_lines(state.buf, count - 1, count, false, { input, PROMPT })
	ensure_prompt()
	if valid(state.win) then
		local line = vim.api.nvim_buf_line_count(state.buf)
		local newinput = vim.api.nvim_buf_get_lines(state.buf, line - 1, line, false)[1] or ""
		pcall(vim.api.nvim_win_set_cursor, state.win, { line, #newinput })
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
			local msg = tostring(err.message or err)
			if err.code == "not_active" or msg:find("not running", 1, true) then
				msg =
					"No active debug session: press <leader>dr to start debugging, then evaluate after the program stops at a breakpoint"
			elseif err.code == "illegal_request" then
				msg = msg .. "(evaluation is not allowed in the current session phase)"
			end
			lines = { "✕ " .. msg }
			local hint = require("dap-ui.util").eval_hint(msg)
			if hint then
				lines[#lines + 1] = hint
			end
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
	if not session or not session.phase or session.phase == "detached" or session.phase == "terminated" then
		local util = require("dap-ui.util")
		util.schedule(function()
			append_error(
				"No active debug session: press <leader>dr to start debugging, then evaluate after the program stops at a breakpoint"
			)
			next_job()
		end)
		return
	end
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
		vim.ui.select(items, { prompt = "Completions" }, function(choice)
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
	vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, { PROMPT })
	ensure_prompt()
	if valid(state.win) and vim.api.nvim_get_current_win() == state.win then
		pcall(vim.api.nvim_win_set_cursor, state.win, { 1, 0 })
	end
end

--- 老 buffer（终端风格版本）的输入行可能没有 `dap> ` 前缀：打开时补上。
local function migrate_legacy(buf)
	if not (buf and vim.api.nvim_buf_is_valid(buf)) then
		return
	end
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	if #lines == 0 then
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, { PROMPT })
		return
	end
	local last = #lines
	if lines[last]:sub(1, #PROMPT) ~= PROMPT then
		lines[last] = PROMPT .. lines[last]
		vim.api.nvim_buf_set_lines(buf, last - 1, last, false, { lines[last] })
	end
end

function M.open(opts)
	opts = opts or {}
	if state.buf and vim.api.nvim_buf_is_valid(state.buf) and (opts.win or (state.win and valid(state.win))) then
		local win = opts.win and vim.api.nvim_win_is_valid(opts.win) and opts.win or state.win
		ensure_prompt()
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
		vim.api.nvim_buf_set_lines(buf, 0, -1, false, { PROMPT })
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
	ensure_prompt()
	local function map(lhs, fn, mode)
		vim.keymap.set(mode or "i", lhs, fn, { buffer = buf, silent = true, nowait = true })
	end
	local function on_prompt_boundary()
		if not cursor_on_input() then
			return false
		end
		local cur = vim.api.nvim_win_get_cursor(state.win)
		return cur[2] <= #PROMPT
	end
	local function backspace()
		if cursor_on_input() and vim.api.nvim_win_get_cursor(state.win)[2] <= #PROMPT then
			pcall(vim.api.nvim_win_set_cursor, state.win, { vim.api.nvim_buf_line_count(state.buf), #PROMPT })
			return
		end
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<BS>", true, false, true), "n", false)
	end
	local function delete_word()
		if not cursor_on_input() then
			vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-w>", true, false, true), "n", false)
			return
		end
		local cur = vim.api.nvim_win_get_cursor(state.win)
		local col = cur[2]
		if col <= #PROMPT then
			return
		end
		local line = vim.api.nvim_buf_get_lines(state.buf, cur[1] - 1, cur[1], false)[1] or ""
		local head = line:sub(1, col)
		-- 去掉末尾空白再删掉一个"词"
		local trimmed = head:gsub("%s+$", "")
		local cut = trimmed:match("()%S+$") or #PROMPT
		if cut < #PROMPT + 1 then
			cut = #PROMPT + 1
		end
		local newline = line:sub(1, cut - 1) .. line:sub(col + 1)
		vim.api.nvim_buf_set_lines(state.buf, cur[1] - 1, cur[1], false, { newline })
		pcall(vim.api.nvim_win_set_cursor, state.win, { cur[1], cut - 1 })
	end
	local function delete_to_start()
		if not cursor_on_input() then
			vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-u>", true, false, true), "n", false)
			return
		end
		local cur = vim.api.nvim_win_get_cursor(state.win)
		local col = cur[2]
		if col <= #PROMPT then
			return
		end
		local line = vim.api.nvim_buf_get_lines(state.buf, cur[1] - 1, cur[1], false)[1] or ""
		local newline = PROMPT .. line:sub(col + 1)
		vim.api.nvim_buf_set_lines(state.buf, cur[1] - 1, cur[1], false, { newline })
		pcall(vim.api.nvim_win_set_cursor, state.win, { cur[1], #PROMPT })
	end
	local function go_left()
		if on_prompt_boundary() then
			return
		end
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Left>", true, false, true), "n", false)
	end
	local function go_home()
		if cursor_on_input() then
			pcall(vim.api.nvim_win_set_cursor, state.win, { vim.api.nvim_buf_line_count(state.buf), #PROMPT })
			return
		end
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Home>", true, false, true), "n", false)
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
	map("<BS>", backspace, "i")
	map("<C-h>", backspace, "i")
	map("<C-w>", delete_word, "i")
	map("<C-u>", delete_to_start, "i")
	map("<Left>", go_left, "i")
	map("<Home>", go_home, "i")
	map("<C-a>", go_home, "i")
	if not opts.no_winbar then
		vim.keymap.set("n", "q", function()
			M.close()
		end, { buffer = buf, silent = true, desc = "dap-ui: close REPL" })
	end
	if not opts.win then
		vim.api.nvim_set_current_win(anchor)
		vim.api.nvim_set_current_win(win)
		local last = vim.api.nvim_buf_line_count(buf)
		local input = vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1] or ""
		pcall(vim.api.nvim_win_set_cursor, win, { last, #input })
		vim.cmd("startinsert!")
	else
		vim.api.nvim_set_current_win(win)
		local last = vim.api.nvim_buf_line_count(buf)
		local input = vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1] or ""
		pcall(vim.api.nvim_win_set_cursor, win, { last, #input })
		if opts.insert ~= false then
			vim.cmd("startinsert!")
		end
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
