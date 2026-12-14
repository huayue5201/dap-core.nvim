-- tests/integration_watch.lua
-- watch 表达式 + 会话控制意图 + 标准键位，接真实 debugpy。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_watch.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
local keymaps = require("dap-ui.keymaps")

local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({
	"def add(a, b):",
	"    total = a + b",
	"    return total",
	"",
	"print(add(1, 2))",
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
	config = { name = "watch-demo", type = "python", request = "launch", program = script },
})

vim.cmd("edit " .. vim.fn.fnameescape(script))
core.apply({ type = "breakpoint.add", kind = "source", payload = { source = { path = script }, line = 2 } })

local stops = 0
core.on("session.stopped", function()
	stops = stops + 1
end)

core.apply({ type = "session.launch", name = "watch-demo" })
vim.wait(20000, function()
	return stops >= 1
end, 50)
check(stops >= 1, "第一次命中")

-- 停止时加 watch → core 自动求值
local w1 = assert(core.apply({ type = "watch.add", expression = "a + b" }).watch)
check(w1 ~= nil, "watch 加进去了")
vim.wait(10000, function()
	local list = core.snapshot().watches.list
	return list[1] and list[1].result ~= nil
end, 50)
local snap = core.snapshot()
check(snap.watches.count == 1, "snapshot 里有 1 条 watch")
check(
	snap.watches.list[1].result and snap.watches.list[1].result.value == "3",
	"stop 时自动求值 a + b = 3",
	snap.watches.list[1].result and snap.watches.list[1].result.value
)

-- 错误表达式：写成 error，不是崩溃
local w2 = assert(core.apply({ type = "watch.add", expression = "nope_undefined" }).watch)
vim.wait(10000, function()
	local w = core.snapshot().watches.list[2]
	return w and w.error ~= nil
end, 50)
snap = core.snapshot()
check(
	snap.watches.list[2].error and snap.watches.list[2].error:find("nope_undefined", 1, true) ~= nil,
	"错误表达式写成 error",
	snap.watches.list[2].error
)

-- 停用的不求值
core.apply({ type = "watch.toggle", id = w2.id })
check(core.snapshot().watches.list[2].enabled == false, "toggle 停用")
core.refresh_watches({}, function() end)
vim.wait(2000, function()
	return false
end, 50)
check(core.snapshot().watches.list[2].result == nil, "停用后没有结果")

-- 单步：键位动作 → 命令意图 → 再停在下一行，watch 跟着刷新
keymaps.actions.step_over()
vim.wait(20000, function()
	return stops >= 2
end, 50)
check(stops >= 2, "F10 单步后又停下")
vim.wait(10000, function()
	local list = core.snapshot().watches.list
	return list[1] and list[1].result ~= nil
end, 50)
snap = core.snapshot()
check(
	snap.watches.list[1].result and snap.watches.list[1].result.value == "3",
	"单步后 watch 仍为 3（total 未变）",
	snap.watches.list[1].result and snap.watches.list[1].result.value
)

-- 继续运行（F5）→ 结果清空
keymaps.actions.continue_or_launch()
vim.wait(10000, function()
	return core.snapshot().stopped == nil
end, 50)
check(core.snapshot().watches.list[1].result == nil, "继续运行后结果被清掉（不留过期值）")

-- 落盘/读回
local path = vim.fn.tempname() .. "-watches.json"
check(core.save_watches(path) ~= nil, "save_watches")
local before = core.snapshot().watches.count
core.apply({ type = "watch.clear" })
check(core.snapshot().watches.count == 0, "clear 清空")
local loaded = core.load_watches(path)
check(loaded == before, "load_watches 读回条数", loaded)

core.apply({ type = "session.stop", reason = "terminate" })

if #failures > 0 then
	print(#failures .. " failure(s)")
	os.exit(1)
end
print("integration_watch OK")
