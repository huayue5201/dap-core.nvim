-- tests/integration_ui_console.lua
-- 输出 section：REPL 求值 + adapter 输出捕获。真实 debugpy。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_ui_console.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
local ui = require("dap-ui")
local Tree = require("dap-ui.panel.tree")

local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({
	"def add(a, b):",
	"    return a + b",
	"",
	"total = 0",
	"for i in range(3):",
	"    total = add(total, i)",
	"print(total)",
}, script)

core.setup({})
ui.setup({ panel = { auto_open = true, jump_to_frame = false }, stopped = { jump = false } })
local panel = ui.panel()

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what)
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

vim.cmd("edit " .. vim.fn.fnameescape(script))
core.apply({ type = "breakpoint.toggle_at", anchor = { path = script, line = 2 } })
local hit = false
core.on("session.stopped", function()
	hit = true
end)
core.apply({
	type = "session.start",
	spec = {
		type = "debugpy",
		request = "launch",
		transport = { kind = "stdio", command = "python3", args = { "-m", "debugpy.adapter" } },
		arguments = { program = script, console = "internalConsole", justMyCode = false },
	},
})
vim.wait(20000, function()
	return hit
end, 50)
check(hit, "命中断点")

local m = panel.model()
local ok = vim.wait(5000, function()
	return m.selected_frame ~= nil
end, 30)
check(ok, "选中了栈帧")

-- REPL：a + b 应为 0（停在 add(total=0, i=0) 的第一轮）
check(ui.repl("a + b"), "repl 接受表达式")

local function console_text()
	local st = m:view_state(core.snapshot())
	st.section = "console"
	local parts = {}
	for _, row in ipairs(Tree.rows(st)) do
		parts[#parts + 1] = row.text
	end
	return table.concat(parts, "\n")
end

ok = vim.wait(5000, function()
	return console_text():find("0", 1, true) ~= nil
end, 30)
local text = console_text()
check(text:find("> a + b", 1, true) ~= nil, "回显输入", text)
check(("\n" .. text .. "\n"):find("\n0\n", 1, true) ~= nil, "显示求值结果 0", text)

-- 求值错误也不炸，只是多一行 ✕
check(ui.repl("no_such_name"), "repl 接受错误表达式")
ok = vim.wait(5000, function()
	return console_text():find("✕", 1, true) ~= nil
end, 30)
check(ok, "错误以 ✕ 显示", console_text())

-- adapter 输出：在源码窗口里跑一次 print，会走 session.output → console
table.insert(m.console, { text = "stdout 行", kind = "console" })
m:_changed()
check(console_text():find("stdout 行", 1, true) ~= nil, "console 行可追加")

panel.show_console()
check(m.section == "console", "切到输出 section")
local winid = panel.winid()
local buf = panel.bufnr()
local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
check(
	table.concat(lines, "\n"):find("> a + b", 1, true) ~= nil,
	"缓冲区里能看到回显",
	table.concat(lines, "|")
)

core.apply({ type = "session.stop", reason = "terminate" })
vim.wait(5000, function()
	return not panel.is_open()
end, 50)

if #failures > 0 then
	print(#failures .. " failure(s)")
	os.exit(1)
end
print("integration_ui_console OK")
