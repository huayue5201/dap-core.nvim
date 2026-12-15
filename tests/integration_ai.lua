-- tests/integration_ai.lua
-- dap-ai 的读/写投影：真实 debugpy，验证模型会拿到的文本与能调用的工具。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_ai.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
require("dap-ext.adapters").install()
local ai = require("dap-ai")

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
ai.setup({ frames = 2, vars = 5 })

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what)
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

local function has(text, needle)
	return type(text) == "string" and text:find(needle, 1, true) ~= nil
end

-- 没会话时：只读上下文也要能出（不能因为没 stop 就报错）
local sync = ai.sync_context()
check(has(sync, "Session: none"), "无会话时 sync_context 可用", sync)

-- 工具列表与能力说明
check(#ai.tools() >= 18, "工具数量", #ai.tools())
local desc = ai.describe()
check(has(desc, "breakpoint_add_at") or has(desc, "breakpoint.add_at"), "describe 列出工具", desc)
local res, err = ai.call("breakpoint.teleport", {})
check(res == nil and err and err.code == "unknown_tool", "未知工具被拒绝", err and err.code)

-- 用工具新建断点（走 core.apply，与 UI 完全同一条路）
local r2, e2 = ai.call("breakpoint_toggle_at", { anchor = { path = script, line = 2 } })
check(r2 ~= nil and e2 == nil, "tool 调用建断点", e2 and e2.code)
local snap = core.snapshot()
check(#(snap.breakpoints and snap.breakpoints.list or {}) == 1, "断点已存在", #snap.breakpoints.list)

vim.cmd("edit " .. vim.fn.fnameescape(script))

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

-- 异步上下文：停住后应带栈 + 一层变量
local text
ai.context({ vars = 5 }, function(t)
	text = t
end)
vim.wait(5000, function()
	return text ~= nil
end, 30)
check(text ~= nil, "context 回调")
check(has(text, "Stopped: breakpoint"), "带停住原因", text)
check(has(text, "Stack ("), "带栈", text)
check(has(text, "#0 add"), "栈顶是被调函数", text)
check(has(text, "Locals"), "带 Locals", text)
check(has(text, "a = 0"), "Locals 有变量值", text)
check(has(text, "read-only projection"), "带回写约束提示", text)
check(has(text, script:match("[^/]+$")), "位置用文件名", text)
check(not has(text, vim.fn.fnamemodify(script, ":h")), "不塞完整目录", text)

-- 超长上下文会被截断而不是无限增长
ai.context({ vars = 5, max_lines = 3 }, function(t)
	text = t
end)
vim.wait(5000, function()
	return has(text, "truncated")
end, 30)
check(has(text, "truncated"), "max_lines 生效", text)

-- 写：改条件走工具 → core 里能读到
local bp = core.snapshot().breakpoints.list[1]
local r3, e3 = ai.call("breakpoint_patch", { id = bp.id, payload = { condition = "i == 0" } })
check(r3 ~= nil and e3 == nil, "tool 调用改条件", e3 and e3.code)
check(core.snapshot().breakpoints.list[1].payload.condition == "i == 0", "条件已写入")

-- 结构化错误原样透传（不是抛异常）
local r4, e4 = ai.call("breakpoint_add_at", { anchor = { path = script, line = 2 }, kind = "function" })
check(r4 == nil and e4 and e4.code == "kind_not_applicable", "core 的结构化错误透传", e4 and e4.code)

core.apply({ type = "session.stop", reason = "terminate" })

if #failures > 0 then
	print(#failures .. " failure(s)")
	os.exit(1)
end
print("integration_ai OK")
