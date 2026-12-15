-- tests/integration_ui_split.lua
-- split 排布端到端：停住后自动开三块（栈 / 监视+断点 / 输出），各有自己的 section，
-- REPL 输出落到"输出"窗口，terminate 后一起关掉。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_ui_split.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
local ui = require("dap-ui")
local sm = require("dap-ui.panel.split")

local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({
	"def add(a, b):",
	"    return a + b",
	"",
	"print(add(1, 2))",
}, script)

core.setup({})
ui.setup({
	layout = "split",
	split = { height = 6 },
	panel = { auto_open = true, jump_to_frame = false },
	stopped = { jump = false },
})

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what .. (detail and (" — " .. tostring(detail)) or ""))
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

local function text(name)
	local b = sm.bufnr(name)
	return b and table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n") or ""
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

-- 打开是 schedule 过去的，等它
vim.wait(3000, function()
	return sm.is_open()
end, 20)
check(sm.is_open(), "三块并排打开")

local function has(name, pat)
	return text(name):find(pat, 1, true) ~= nil
end

vim.wait(3000, function()
	return has("left", "MainThread") and has("left", "add")
end, 20)
check(has("left", "MainThread"), "左栏显示线程", text("left"))
check(has("left", "add"), "左栏显示栈帧", text("left"))
local right_winbar = vim.wo[sm.winid("right")].winbar or ""
check(right_winbar:find("Watches", 1, true) ~= nil, "右栏 winbar 列出组内 section", right_winbar)

-- 右边切到断点 section
sm.focus("right")
sm.set_section("right", "breakpoints")
vim.wait(1000, function()
	return has("right", ":2")
end, 20)
check(has("right", ":2"), "右栏能显示断点列表", text("right"))

-- 输出窗口接 REPL
ui.repl("a + b")
vim.wait(5000, function()
	return has("bottom", "= 3")
end, 20)
check(has("bottom", "> a + b"), "输出窗口回显表达式", text("bottom"))
check(has("bottom", "3"), "输出窗口有求值结果", text("bottom"))

-- 单面板的 section 概念没被破坏（split 下不要互相污染）
check(sm.section("left") == "stack", "左栏固定栈")

core.apply({ type = "session.stop", reason = "terminate" })
vim.wait(5000, function()
	return not sm.is_open()
end, 50)
check(not sm.is_open(), "terminate 后三块一起关")
check(vim.fn.winnr("$") == 1, "窗口数回到 1", vim.fn.winnr("$"))

if #failures > 0 then
	print("FAILURES: " .. #failures)
	for _, f in ipairs(failures) do
		print(" - " .. f)
	end
	os.exit(1)
end
print("integration_ui_split OK")
