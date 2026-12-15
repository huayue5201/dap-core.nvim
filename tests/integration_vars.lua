-- tests/integration_vars.lua
-- 改变量的值 + 运行到光标，接真实 debugpy。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_vars.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
require("dap-ext.adapters").install()

local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({
	"a = 1",
	"b = 2",
	"c = a + b", -- 3：第一个断点
	"d = a * b", -- 4：运行到光标的目标
	"print(c, d)",
}, script)

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what)
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

core.setup({})
core.apply({
	type = "config.add",
	config = { name = "vars-demo", type = "python", request = "launch", program = script },
})
vim.cmd("edit " .. vim.fn.fnameescape(script))
core.apply({ type = "breakpoint.add", kind = "source", payload = { source = { path = script }, line = 3 } })

local stops = 0
local stop_lines = {}
local last_stop
core.on("session.stopped", function(p)
	stops = stops + 1
	last_stop = p
	table.insert(stop_lines, p.line)
end)

core.apply({ type = "session.launch", name = "vars-demo" })
vim.wait(20000, function()
	return stops >= 1
end, 50)
check(stops >= 1, "第一次命中")

-- 找一个 Locals 容器
local locals_ref
core.query("stack_trace", { thread_id = last_stop.thread_id }, function(_err, frames)
	local top = frames and frames[1]
	if not top then
		return
	end
	core.query("scopes", { frame_id = top.id }, function(_serr, scopes)
		for _, sc in ipairs(scopes or {}) do
			if sc.name:lower():find("local", 1, true) then
				locals_ref = sc.variablesReference
			end
		end
	end)
end)
vim.wait(10000, function()
	return locals_ref ~= nil
end, 50)
check(locals_ref ~= nil, "拿到 Locals 容器")

local changed
core.on("variable.changed", function(p)
	changed = p
end)
local out, err = core.apply({
	type = "variable.set",
	variables_reference = locals_ref,
	name = "a",
	value = "10",
})
check(err == nil, "variable.set 没报错", err and err.message)
check(out ~= nil, "返回了写入结果")
vim.wait(5000, function()
	return changed ~= nil
end, 50)
check(changed ~= nil, "发出了 variable.changed")
check(changed and changed.value == "10", "adapter 回报的新值是 10", changed and changed.value)

-- 改完再读：adapter 说的才算
local a_value
core.query("variables", { reference = locals_ref }, function(_verr, vars)
	for _, v in ipairs(vars or {}) do
		if v.name == "a" then
			a_value = v.value
		end
	end
end)
vim.wait(10000, function()
	return a_value ~= nil
end, 50)
check(a_value == "10", "重新读取 a 是 10", a_value)

-- 运行到光标：第 4 行
core.run_to_cursor(4, { path = script })
vim.wait(20000, function()
	return stops >= 2
end, 50)
check(stops >= 2, "运行到光标后停住了")
local frame_line
core.query("stack_trace", { thread_id = last_stop.thread_id }, function(_err2, frames)
	frame_line = frames and frames[1] and frames[1].line
end)
vim.wait(10000, function()
	return frame_line ~= nil
end, 50)
check(frame_line == 4, "停在目标行 4", frame_line)
check(#core.snapshot().breakpoints.list == 1, "一次性断点已经被回收", #core.snapshot().breakpoints.list)

core.apply({ type = "session.stop", reason = "terminate" })
if #failures > 0 then
	print(#failures .. " failure(s)")
	os.exit(1)
end
print("integration_vars OK")
