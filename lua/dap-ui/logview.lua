-- dap-ui/logview.lua
-- 线日志窗口：只读展示 core.log().tail()，r 刷新，q 关。
-- 数据源只有 core 的日志环，这里不订阅、不缓存（重开就是最新）。
local M = {}

local state = { buf = nil, win = nil }

local function core()
	return require("dap-core")
end

local function valid(win)
	return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function render()
	local buf = state.buf
	if not (buf and vim.api.nvim_buf_is_valid(buf)) then
		return
	end
	local lines = {}
	local ok, log = pcall(core().log)
	if ok and log and log.enabled and log.enabled() then
		lines = log.tail(500)
	else
		lines = { "Log disabled: core.setup{ log = { enabled = true, wire = true } }" }
	end
	if #lines == 0 then
		lines = { "(no log entries yet)" }
	end
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	if valid(state.win) and vim.api.nvim_win_get_buf(state.win) == buf then
		pcall(vim.api.nvim_win_set_cursor, state.win, { #lines, 0 })
	end
end

function M.open(opts)
	opts = opts or {}
	if state.win and valid(state.win) and state.buf and vim.api.nvim_buf_is_valid(state.buf) then
		render()
		vim.api.nvim_set_current_win(state.win)
		return state.win, state.buf
	end
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].swapfile = false
	vim.bo[buf].filetype = "dap-log"
	vim.bo[buf].modifiable = false
	pcall(vim.api.nvim_buf_set_name, buf, "dap-log://wire")
	local anchor = vim.api.nvim_get_current_win()
	vim.cmd("botright " .. (opts.height or 12) .. "new")
	local win = vim.api.nvim_get_current_win()
	vim.api.nvim_win_set_buf(win, buf)
	vim.wo[win].winfixheight = true
	vim.wo[win].winbar = " Wire log"
	vim.keymap.set("n", "r", function()
		render()
	end, { buffer = buf, silent = true, desc = "dap-ui: refresh log" })
	vim.keymap.set("n", "q", function()
		M.close()
	end, { buffer = buf, silent = true, desc = "dap-ui: close log window" })
	state.buf, state.win = buf, win
	vim.api.nvim_set_current_win(anchor)
	render()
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

function M.refresh()
	render()
end

function M.is_open()
	return state.win ~= nil and valid(state.win)
end

return M
