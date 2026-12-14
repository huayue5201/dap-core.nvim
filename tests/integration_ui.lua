-- tests/integration_ui.lua
-- dap-ui 第一刀端到端：断点 sign 出现、停住行高亮、状态栏文本、continued 后清掉。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_ui.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
local ui = require("dap-ui")

local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({
	"def add(a, b):",
	"    return a + b",
	"",
	"total = 0",
	"for i in range(2):",
	"    total = add(total, i)",
	"print(total)",
}, script)

core.setup({})
ui.setup({ stopped = { jump = false } })

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what .. (detail and (" — " .. tostring(detail)) or ""))
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

-- 先把文件打开：signs 默认只贴"已加载"的 buffer
vim.cmd("edit " .. vim.fn.fnameescape(script))
local bufnr = vim.api.nvim_get_current_buf()

assert(core.apply({ type = "breakpoint.toggle_at", anchor = { path = script, line = 6 } }))
vim.wait(500, function()
	return false
end, 10) -- 让 refresh 的 schedule 跑一轮

local ns = vim.api.nvim_create_namespace("dap-ui-signs")
local function marks()
	return vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
end

local ms = marks()
check(#ms == 1, "断点 sign 已放置", #ms)
check(ms[1] and vim.trim(ms[1][4].sign_text) == "◐", "pending 显示 ◐", ms[1] and ms[1][4].sign_text)
check(ms[1] and ms[1][2] == 5, "sign 在 0-based 第 5 行", ms[1] and ms[1][2])

-- 断点变成 verified 后 sign 要跟着变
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

vim.wait(2000, function()
	local m = marks()
	return m[1] and vim.trim(m[1][4].sign_text) == "●"
end, 20)
ms = marks()
check(ms[1] and vim.trim(ms[1][4].sign_text) == "●", "verified 显示 ●", ms[1] and ms[1][4].sign_text)

-- 停住行：等 stack_trace 回来贴高亮
local ns_stopped = vim.api.nvim_create_namespace("dap-ui-stopped")
vim.wait(3000, function()
	return #vim.api.nvim_buf_get_extmarks(bufnr, ns_stopped, 0, -1, { details = true }) > 0
end, 20)
local sm = vim.api.nvim_buf_get_extmarks(bufnr, ns_stopped, 0, -1, { details = true })
check(#sm == 1, "停住行高亮", #sm)
check(sm[1] and sm[1][2] == 5, "停住行就是断点行", sm[1] and sm[1][2])

check(ui.status():find("⏸") ~= nil, "状态栏显示暂停", ui.status())

-- continue → 高亮必须清掉
core.session():continue(1)
vim.wait(2000, function()
	return #vim.api.nvim_buf_get_extmarks(bufnr, ns_stopped, 0, -1, { details = true }) == 0
end, 20)
check(#vim.api.nvim_buf_get_extmarks(bufnr, ns_stopped, 0, -1, { details = true }) == 0, "continue 后高亮清除")

-- 禁用 UI 之后 sign 也要清干净（防止用户关掉插件后残留）
ui.disable()
check(#marks() == 0, "disable 后 sign 清空", #marks())

core.apply({ type = "session.stop", reason = "terminate" })
vim.wait(5000, function()
	return core.snapshot().phase == "detached"
end, 50)

print("")
if #failures > 0 then
	print(#failures .. " failure(s)")
	vim.cmd("cquit 1")
else
	print("integration_ui OK")
end
