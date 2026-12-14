-- dap-ui/repl.lua
-- 持久 REPL 缓冲区：输入提示符在最后一行，回车求值、输出追加在下面。
--
-- 和 panel 的 console section 的区别：console 是"日志 + 一次性 prompt"，
-- 这里是一个可以一直开着的交互 buffer（带历史、带补全）。
local M = {}

local state = { buf = nil, win = nil, history = {}, hist_idx = nil }

local PROMPT = "dap> "

local function core()
	return require("dap-core")
end

local function valid(win)
	return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function split_lines(text)
	return vim.split(tostring(text or ""), "\n", { plain = true })
end

--- 往缓冲区追加若干行（保持提示符行在最后）。
local function append(lines)
	local buf = state.buf
	if not (buf and vim.api.nvim_buf_is_valid(buf)) then
		return
	end
	local count = vim.api.nvim_buf_line_count(buf)
	vim.bo[buf].modifiable = true
	-- 最后一行是当前输入行：先删掉它，追加内容，再放回新的输入行
	local input = vim.api.nvim_buf_get_lines(buf, count - 1, count, false)[1] or ""
	vim.api.nvim_buf_set_lines(buf, count - 1, count, false, lines)
	vim.api.nvim_buf_set_lines(buf, -1, -1, false, { PROMPT .. input:gsub("^" .. vim.pesc(PROMPT), "") })
	vim.bo[buf].modifiable = false
	if valid(state.win) then
		local total = vim.api.nvim_buf_line_count(buf)
		pcall(vim.api.nvim_win_set_cursor, state.win, { total, #PROMPT })
		pcall(vim.api.nvim_feedkeys, vim.api.nvim_replace_termcodes("<End>", true, false, true), "n", false)
	end
end

local function current_input()
	local buf = state.buf
	if not (buf and vim.api.nvim_buf_is_valid(buf)) then
		return ""
	end
	local count = vim.api.nvim_buf_line_count(buf)
	local line = vim.api.nvim_buf_get_lines(buf, count - 1, count, false)[1] or ""
	return line:gsub("^" .. vim.pesc(PROMPT), "")
end

local function set_input(text)
	local buf = state.buf
	if not (buf and vim.api.nvim_buf_is_valid(buf)) then
		return
	end
	local count = vim.api.nvim_buf_line_count(buf)
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, count - 1, count, false, { PROMPT .. tostring(text or "") })
	vim.bo[buf].modifiable = false
	if valid(state.win) then
		local cur = vim.api.nvim_win_get_cursor(state.win)
		pcall(vim.api.nvim_win_set_cursor, state.win, { cur[1], #PROMPT + #tostring(text or "") })
	end
end

local function eval_expr(expr, frame_id)
	core().query("evaluate", { expression = expr, frame_id = frame_id, context = "repl" }, function(err, body)
		-- 回调来自 socket（fast event context），buffer 操作必须回主循环
		local lines
		if err then
			lines = { "✕ " .. tostring(err.message or err) }
		else
			local text = body and body.result
			if text == nil or text == "" then
				text = "<unavailable>"
			end
			lines = split_lines(text)
		end
		require("dap-ui.util").schedule(function()
			append(lines)
		end)
	end)
end

--- 求值并追加结果。异步（evaluate 往返），错误也追加但不抛。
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
	append({ PROMPT .. expr })
	local snap = core().snapshot()
	local frame = snap and snap.sessions and snap.sessions[1]
	local frame_id = nil
	if frame and frame.stopped then
		-- 有停住线程就用栈顶帧求值（有些 adapter 没有 frame 会拒绝）
		core().query("stack_trace", { thread_id = frame.stopped.thread_id }, function(err, res)
			frame_id = (not err and res and res[1] and res[1].id) or nil
			eval_expr(expr, frame_id)
		end)
	else
		eval_expr(expr, nil)
	end
	return true
end

--- 补全当前输入（supportsCompletionsRequest）。
function M.complete()
	local text = current_input()
	local snap = core().snapshot()
	local frame = snap and snap.sessions and snap.sessions[1]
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
	if frame and frame.stopped then
		core().query("stack_trace", { thread_id = frame.stopped.thread_id }, function(err, res)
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
		set_input("")
		vim.cmd("startinsert!")
		return
	end
	set_input("")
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

function M.open(opts)
	opts = opts or {}
	if state.buf and vim.api.nvim_buf_is_valid(state.buf) and (opts.win or (state.win and valid(state.win))) then
		local win = opts.win and vim.api.nvim_win_is_valid(opts.win) and opts.win or state.win
		if opts.win then
			-- 由宿主窗口（如 dap-view 布局）接管显示：不新建窗口、不改 winbar/焦点
			vim.api.nvim_win_set_buf(win, state.buf)
			state.win = win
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
		pcall(vim.api.nvim_win_set_cursor, win, { 1, #PROMPT })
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

--- 测试用：清空历史。
function M._reset()
	state.history = {}
	state.hist_idx = nil
end

return M
