-- tests/integration_dapview.lua
-- dapview 布局端到端：stopped 自动开窗口 → winbar 标签页 → 键位切 section →
-- 线程/作用域展开/监视/断点/异常列表都按 nvim-dap-view 的渲染方式出现。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_dapview.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
local ui = require("dap-ui")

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
ui.setup({
	layout = "dapview",
	dapview = { windows = { size = 0.3, position = "below" } },
	stopped = { jump = false },
	defaults = false,
	views = false,
	terminal = { enabled = false },
})
local dv = require("dap-ui.dapview")
assert(ui.panel() == dv)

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

assert(core.apply({ type = "breakpoint.toggle_at", anchor = { path = script, line = 2 } }))
assert(core.apply({
	type = "session.start",
	spec = {
		type = "debugpy",
		request = "launch",
		transport = { kind = "stdio", command = "python3", args = { "-m", "debugpy.adapter" } },
		arguments = { program = script, console = "internalConsole", justMyCode = false },
	},
}))

local hit = false
core.on("session.stopped", function()
	hit = true
end)
vim.wait(20000, function()
	return hit
end, 50)
check(hit, "命中断点")

vim.wait(3000, function()
	return dv.is_open()
end, 20)
check(dv.is_open(), "窗口自动打开")

local win = dv.winid()
local function lines(from, to)
	local b = dv.bufnr()
	if not b then
		return {}
	end
	return vim.api.nvim_buf_get_lines(b, from or 0, to or -1, false)
end
local function text()
	return table.concat(lines(), "\n")
end

local winbar = vim.wo[win].winbar or ""
check(winbar:find("Watches [W]", 1, true) ~= nil, "winbar 有 Watches [W]")
check(winbar:find("Breakpoints [B]", 1, true) ~= nil, "winbar 有 Breakpoints [B]")
check(winbar:find("Console [C]", 1, true) ~= nil, "winbar 有 Console [C]")
check(winbar:find("DapViewTabSelected", 1, true) ~= nil, "选中标签有高亮")

-- 线程 section：线程行 + 缩进帧行
vim.api.nvim_set_current_win(win)
vim.api.nvim_feedkeys("T", "x", false)
check(dv.section() == "threads", "按 T 切到 threads")
vim.wait(3000, function()
	local t = text()
	return t:find("add", 1, true) ~= nil and t:find("MainThread", 1, true) ~= nil
end, 20)
local threads_text = text()
check(threads_text:find("MainThread", 1, true) ~= nil, "显示线程名")
check(threads_text:find("\tadd", 1, true) ~= nil, "帧行用 tab 缩进")
check(threads_text:find("%.py:%d+") ~= nil, "帧行带 path:line", threads_text)

-- 作用域 section：<CR> 展开 Locals
vim.api.nvim_feedkeys("S", "x", false)
check(dv.section() == "scopes", "按 S 切到 scopes")
vim.wait(3000, function()
	return text():find("Locals", 1, true) ~= nil
end, 20)
local scope_line
for i, l in ipairs(lines()) do
	if l:find("Locals", 1, true) then
		scope_line = i
	end
end
check(scope_line ~= nil, "scopes 有 Locals")
if scope_line then
	vim.api.nvim_win_set_cursor(win, { scope_line, 0 })
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
	local expanded = vim.wait(5000, function()
		local t = text()
		return t:find("a = ", 1, true) ~= nil and t:find("b = ", 1, true) ~= nil
	end, 20)
	check(expanded, "展开 Locals 显示 a / b", text())
end

-- 监视 section：watch 结果按 `expr = value` 显示
core.apply({ type = "watch.add", expression = "a + b" })
vim.api.nvim_feedkeys("W", "x", false)
check(dv.section() == "watches", "按 W 切到 watches")
local watch_ok = vim.wait(5000, function()
	return text():find("a + b = 0", 1, true) ~= nil
end, 20)
check(watch_ok, "watches 显示 a + b = 0", text())

-- 断点 section：path:line + 源码行
vim.api.nvim_feedkeys("B", "x", false)
check(dv.section() == "breakpoints", "按 B 切到 breakpoints")
local bp_text = text()
check(bp_text:find("%.py:2") ~= nil, "断点行是 path:line", bp_text)
check(bp_text:find("return a + b", 1, true) ~= nil, "断点行带源码")

-- 异常 section：filter 列表（debugpy 会提供 filters）
vim.api.nvim_feedkeys("E", "x", false)
check(dv.section() == "exceptions", "按 E 切到 exceptions")
vim.wait(500, function()
	return false
end, 20)
local exc_text = text()
check(#lines() > 0, "exceptions 有行")
check(
	exc_text:find("Not supported", 1, true) ~= nil or exc_text:find("Raised", 1, true) ~= nil,
	"exceptions 显示 filter 列表或明确不支持"
)

-- REPL section：dap> 提示符用 virt_text 画，<BS> 不能删掉/并入上一行；回车求值
vim.api.nvim_feedkeys("R", "x", false)
check(dv.section() == "repl", "按 R 切到 repl")
local rbuf = vim.api.nvim_win_get_buf(dv.winid())
check(vim.bo[rbuf].filetype == "dap-repl", "REPL section 复用 dap-repl buffer", vim.bo[rbuf].filetype)
local function repl_prompt_marks()
	local ns = vim.api.nvim_get_namespaces()["dap-ui-repl"]
	if not ns then
		return {}
	end
	return vim.api.nvim_buf_get_extmarks(rbuf, ns, 0, -1, { details = true })
end
local marks = repl_prompt_marks()
local has_prompt = false
for _, m in ipairs(marks) do
	local vt = m[4] and m[4].virt_text
	if vt and vt[1] and vt[1][1] == "dap> " then
		has_prompt = true
	end
end
check(has_prompt, "输入行显示 dap> 提示符（virt_text）")
local before_bs = vim.api.nvim_buf_line_count(rbuf)
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<BS><BS>", true, false, true), "x", false)
check(vim.api.nvim_buf_line_count(rbuf) == before_bs, "行首 <BS> 不会并掉上一行")
check(vim.api.nvim_win_get_cursor(dv.winid())[1] == before_bs, "<BS> 后光标仍停在输入行")
vim.api.nvim_feedkeys("i1 + 2", "x", false)
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
local repl_ok = vim.wait(5000, function()
	local rl = vim.api.nvim_buf_get_lines(rbuf, 0, -1, false)
	return rl[1] == "dap> 1 + 2" and rl[2] == "3"
end, 20)
check(
	repl_ok,
	"REPL 回车求值：历史行带 dap> 回显 + 结果追加",
	table.concat(vim.api.nvim_buf_get_lines(rbuf, 0, -1, false), " | ")
)
check(
	vim.api.nvim_buf_get_lines(rbuf, 0, -1, false)[#vim.api.nvim_buf_get_lines(rbuf, 0, -1, false)] == "",
	"底部保留新的空输入行"
)
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-c>", true, false, true), "x", false)
vim.api.nvim_feedkeys("C", "x", false)
check(dv.section() == "console", "C 从 repl 切到 console")

-- 会话 section
vim.api.nvim_feedkeys("K", "x", false)
check(dv.section() == "sessions", "按 K 切到 sessions")
check(text():find("debugpy", 1, true) ~= nil or text():find("stopped", 1, true) ~= nil, "sessions 显示会话信息")

-- ]v / [v 循环切换 section
vim.api.nvim_feedkeys("]v", "x", false)
check(dv.section() == "console", "]v 从 sessions 切到 console")

-- q 关闭
vim.api.nvim_feedkeys("q", "x", false)
vim.wait(500, function()
	return not dv.is_open()
end, 20)
check(not dv.is_open(), "q 关闭窗口")

-- 再打开后 R 切 REPL：同一窗口显示 dap-repl buffer，C 切回来恢复主 buffer
core.apply({ type = "session.stop" })
vim.wait(2000, function()
	return core.snapshot().phase == "detached" or core.snapshot().phase == "terminated"
end, 50)
dv.open()
vim.api.nvim_set_current_win(dv.winid())
vim.api.nvim_feedkeys("R", "x", false)
check(dv.section() == "repl", "关闭后重开 R 切到 repl")
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<C-c>", true, false, true), "x", false)
vim.api.nvim_feedkeys("C", "x", false)
check(dv.section() == "console", "C 从 repl 切到 console")
check(vim.api.nvim_win_get_buf(dv.winid()) == dv.bufnr(), "切回主 buffer")
dv.close()

if #failures > 0 then
	print("\n" .. #failures .. " failure(s)")
	for _, f in ipairs(failures) do
		print("  - " .. f)
	end
	os.exit(1)
end
print("\ndapview integration OK")
