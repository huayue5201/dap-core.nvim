-- tests/integration_ui_extra.lua
-- 新增 UI 能力的端到端：断点按文件分组、会话 section、输出独立窗口。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_ui_extra.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
local ui = require("dap-ui")

local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({
	"def add(a, b):",
	"    return a + b",
	"",
	"print(add(1, 2))",
}, script)

core.setup({})
ui.setup({ panel = { width = 40, auto_open = true, jump_to_frame = false }, stopped = { jump = false } })
local panel = ui.panel()

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what .. (detail and (" — " .. tostring(detail)) or ""))
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

vim.cmd("edit " .. vim.fn.fnameescape(script))
core.apply({ type = "breakpoint.toggle_at", anchor = { path = script, line = 2 } })

core.apply({
	type = "session.start",
	spec = {
		type = "debugpy",
		request = "launch",
		transport = { kind = "stdio", command = "python3", args = { "-m", "debugpy.adapter" } },
		arguments = { program = script, console = "internalConsole", justMyCode = false },
	},
})

local hit = false
core.on("session.stopped", function()
	hit = true
end)
vim.wait(20000, function()
	return hit
end, 50)
check(hit, "命中断点")

local function lines()
	local bufnr = panel.bufnr()
	return bufnr and vim.api.nvim_buf_get_lines(bufnr, 0, -1, false) or {}
end

local function find_line(pat)
	for i, l in ipairs(lines()) do
		if l:find(pat, 1, true) then
			return i
		end
	end
end

vim.wait(3000, function()
	return find_line("MainThread") ~= nil
end, 20)

-- 断点 section：文件头 + 断点行
local function switch_section(name)
	local idx
	for i, n in ipairs({ "stack", "breakpoints", "watch", "sessions", "modules", "console" }) do
		if n == name then
			idx = i
		end
	end
	panel.click(idx)
	vim.wait(500, function()
		return false
	end, 20)
end

switch_section("breakpoints")
vim.wait(2000, function()
	return find_line("(") ~= nil
end, 20)
local bp_text = table.concat(lines(), "\n")
check(bp_text:find("(1)", 1, true) ~= nil, "断点按文件分组，头行带数量", bp_text)
check(bp_text:find(":2", 1, true) ~= nil, "断点行带行号", bp_text)

-- 会话 section：活跃会话带 ●
switch_section("sessions")
vim.wait(2000, function()
	return find_line("●") ~= nil
end, 20)
local sess_text = table.concat(lines(), "\n")
check(sess_text:find("●", 1, true) ~= nil, "会话 section 标出活跃会话", sess_text)
check(sess_text:find("stopped", 1, true) ~= nil, "会话行带 phase", sess_text)

-- 输出独立窗口
local win = ui.console_window({ size = 6 })
check(win ~= nil and vim.api.nvim_win_is_valid(win), "输出窗口打开了")
if win then
	local buf = vim.api.nvim_win_get_buf(win)
	check(vim.bo[buf].buftype == "nofile", "输出窗口是 scratch buffer")
	check(vim.api.nvim_buf_get_name(buf):find("dap-ui://console", 1, true) ~= nil, "buffer 名字可辨认")
	ui.close_console_window()
	check(not vim.api.nvim_win_is_valid(win), "再调一次关掉")
end

core.apply({ type = "session.stop", reason = "terminate" })

if #failures > 0 then
	print("FAILURES: " .. #failures)
	for _, f in ipairs(failures) do
		print(" - " .. f)
	end
	os.exit(1)
end
print("integration_ui_extra OK")
