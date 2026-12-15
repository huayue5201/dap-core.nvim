-- dap-ui/stream.lua
-- 命名只读流窗口：任意插件（RTT、日志、反汇编）往一个名字里 append 文本，
-- 这里负责 buffer、环形上限、合并刷新和跟随光标。
--
-- 为什么独立于 panel：输出流的数量/来源是插件决定的（probe-rs 的 RTT 有 N 个通道），
-- 面板是一棵固定结构的树，装不下"任意条流"。core 更不该懂 RTT。
--
-- 性能契约：append 只入队 + 一次 vim.schedule，同一次事件循环里的几千条
-- append 合并成一次 nvim_buf_set_lines，所以每行成本与"每条一次重绘"无关。
local M = {}

local streams = {}
local DEFAULT_MAX = 2000

local function valid(win)
	return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function trim(buf, max)
	local count = vim.api.nvim_buf_line_count(buf)
	if count > max then
		vim.api.nvim_buf_set_lines(buf, 0, count - max, false, {})
	end
end

--- 把队列里的行写进 buffer（一次 set_lines）。测试可同步调。
function M.flush(name)
	local st = streams[name]
	if not st then
		return false
	end
	st.scheduled = false
	if not vim.api.nvim_buf_is_valid(st.buf) then
		return false
	end
	local pending = st.pending
	st.pending = {}
	if #pending == 0 then
		return true
	end
	vim.bo[st.buf].modifiable = true
	-- 新 buffer 自带一个空行：第一批内容直接替换它，别让流窗口顶部永远空一行
	local existing = vim.api.nvim_buf_get_lines(st.buf, 0, -1, false)
	if #existing == 1 and existing[1] == "" then
		vim.api.nvim_buf_set_lines(st.buf, 0, -1, false, pending)
	else
		vim.api.nvim_buf_set_lines(st.buf, -1, -1, false, pending)
	end
	trim(st.buf, st.max_lines)
	vim.bo[st.buf].modifiable = false
	if valid(st.win) and vim.api.nvim_win_get_buf(st.win) == st.buf then
		local last = vim.api.nvim_buf_line_count(st.buf)
		if st.follow then
			pcall(vim.api.nvim_win_set_cursor, st.win, { last, 0 })
		end
	end
	return true
end

--- 打开命名流窗口（已存在则复用）。
---@param name string
---@param opts { title:string?, height:integer?, max_lines:integer?, follow:boolean? }?
---@return integer? winid, integer? bufnr
function M.open(name, opts)
	opts = opts or {}
	local st = streams[name]
	if st and valid(st.win) then
		vim.api.nvim_set_current_win(st.win)
		return st.win, st.buf
	end
	local buf = vim.api.nvim_create_buf(false, true)
	local ok_name = pcall(vim.api.nvim_buf_set_name, buf, "dap-stream://" .. tostring(name))
	if not ok_name then
		-- 同名 buffer 还活着（窗口被关但 buffer 留着）：复用它的 buf
		local existing = vim.fn.bufnr("dap-stream://" .. tostring(name))
		if existing > 0 then
			vim.api.nvim_buf_delete(buf, { force = true })
			buf = existing
		end
	end
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].swapfile = false
	vim.bo[buf].filetype = "dap-stream"
	vim.bo[buf].modifiable = false
	local height = opts.height or 10
	local anchor = vim.api.nvim_get_current_win()
	vim.cmd("botright " .. height .. "new")
	local win = vim.api.nvim_get_current_win()
	vim.api.nvim_win_set_buf(win, buf)
	vim.wo[win].winfixheight = true
	vim.wo[win].winbar = opts.title and (" " .. opts.title) or (" " .. tostring(name))
	vim.bo[buf].modifiable = true
	vim.api.nvim_set_current_win(anchor)
	pcall(vim.api.nvim_set_current_win, win)
	vim.keymap.set("n", "q", function()
		M.close(name)
	end, { buffer = buf, silent = true, desc = "dap-ui: close stream window" })
	if st then
		-- 窗口被关过但 buffer 还在：复用原有 buffer 与排队内容
		st.buf, st.win, st.title = buf, win, opts.title or name
		if opts.max_lines then
			st.max_lines = opts.max_lines
		end
		st.follow = opts.follow ~= false
	else
		st = {
			buf = buf,
			win = win,
			title = opts.title or name,
			pending = {},
			scheduled = false,
			max_lines = opts.max_lines or DEFAULT_MAX,
			follow = opts.follow ~= false,
		}
		streams[name] = st
	end
	return win, buf
end

--- 追加文本（多行会拆成多行）。窗口不存在时按 opts.auto_open 决定是否自动开。
---@param name string
---@param text string
---@param opts { auto_open:boolean?, title:string?, height:integer?, max_lines:integer? }?
function M.append(name, text, opts)
	opts = opts or {}
	local st = streams[name]
	if not (st and valid(st.win)) then
		if opts.auto_open == false then
			return false
		end
		-- socket 回调是 fast event context，建窗口必须回主循环
		if vim.in_fast_event() then
			vim.schedule(function()
				M.append(name, text, opts)
			end)
			return true
		end
		M.open(name, opts)
		st = streams[name]
	end
	if not st or not vim.api.nvim_buf_is_valid(st.buf) then
		return false
	end
	local src = tostring(text or "")
	if src:sub(-1) == "\n" then
		-- 行式流（RTT/日志）每条自带换行：去掉尾部换行，别制造多余空行
		src = src:sub(1, -2)
	end
	for _, line in ipairs(vim.split(src, "\n", { plain = true })) do
		st.pending[#st.pending + 1] = line
	end
	if not st.scheduled then
		st.scheduled = true
		vim.schedule(function()
			M.flush(name)
		end)
	end
	return true
end

--- 清空内容（保留窗口）。
function M.clear(name)
	local st = streams[name]
	if not st or not vim.api.nvim_buf_is_valid(st.buf) then
		return
	end
	st.pending = {}
	vim.bo[st.buf].modifiable = true
	vim.api.nvim_buf_set_lines(st.buf, 0, -1, false, {})
	vim.bo[st.buf].modifiable = false
end

function M.close(name)
	local st = streams[name]
	if not st then
		return
	end
	streams[name] = nil
	if valid(st.win) then
		pcall(vim.api.nvim_win_close, st.win, true)
	end
	if vim.api.nvim_buf_is_valid(st.buf) then
		pcall(vim.api.nvim_buf_delete, st.buf, { force = true })
	end
end

function M.close_all()
	for _, name in ipairs(M.list()) do
		M.close(name)
	end
end

function M.is_open(name)
	local st = streams[name]
	return st ~= nil and valid(st.win)
end

function M.winid(name)
	local st = streams[name]
	return st and valid(st.win) and st.win or nil
end

function M.bufnr(name)
	local st = streams[name]
	return st and st.buf or nil
end

function M.list()
	local out = {}
	for name in pairs(streams) do
		out[#out + 1] = name
	end
	table.sort(out)
	return out
end

--- 测试用：丢干净。
function M._reset()
	streams = {}
end

return M
