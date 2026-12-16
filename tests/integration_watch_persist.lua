-- tests/integration_watch_persist.lua
-- watch 持久化端到端：添加/开关 → 落盘（目录自动创建）→ 新进程启动 → 恢复；
-- 另覆盖重复 setup 不写空、重复 load 去重、项目切换、显式 watch_file、损坏文件容错。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_watch_persist.lua

local repo = vim.fn.getcwd()
vim.opt.rtp:append(repo)

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what .. (detail and (" — " .. tostring(detail)) or ""))
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

local function read_file(path)
	local f = io.open(path, "r")
	if not f then
		return ""
	end
	local text = f:read("*a")
	f:close()
	return text
end

local project = vim.fn.tempname() .. "_watch_proj"
vim.fn.mkdir(project, "p")
local state_dir = vim.fn.tempname() .. "/nested/state/watches"
vim.fn.mkdir(vim.fn.fnamemodify(state_dir, ":h"), "p")

vim.cmd("cd " .. vim.fn.fnameescape(project))
local core = require("dap-core")
local ws = require("dap-ext.watch_state")
vim.g.dap_core_no_persist = nil
core.setup({ breakpoint_state = false, watch_state = { dir = state_dir, root = project, notify = false } })
check(ws._state().enabled == true, "watch 持久化默认启用")

local r1, e1 = core.apply({ type = "watch.add", expression = "x + 1", label = "X" })
check(r1 ~= nil and e1 == nil, "watch 已添加", e1 and e1.message)
core.apply({ type = "watch.add", expression = "obj", label = "OBJ" })
local list = core.snapshot().watches.list
local obj = list[2]
check(obj and obj.expression == "obj", "第二条 watch 已添加")
check(core.apply({ type = "watch.toggle", id = obj.id }) ~= nil, "停用 watch 触发 toggled")

local file = ws.file_for(project, state_dir)
vim.wait(1500, function()
	return vim.fn.filereadable(file) == 1
end, 50)
check(vim.fn.filereadable(file) == 1, "watch 文件已写入（目录自动创建）", file)
local raw = read_file(file)
check(raw:find("x + 1", 1, true) ~= nil, "文件包含表达式", raw)
check(raw:find('"label"%s*:%s*"X"') ~= nil, "文件包含 label", raw)
check(raw:find('"enabled"%s*:%s*false') ~= nil, "文件包含 enabled=false", raw)
check(raw:find('"result"', 1, true) == nil and raw:find('"error"', 1, true) == nil, "文件不含求值结果/错误", raw)

-- 回归：先有隐式 setup / 重复 setup 时，旧实现可能把已落盘的 watch 文件覆盖成空。
core.setup({ breakpoint_state = false, watch_state = { dir = state_dir, root = project, notify = false } })
local snap_resetup = core.snapshot()
check(snap_resetup.watches.count == 2, "重复 setup 后 watch 仍在", snap_resetup.watches.count)
check(snap_resetup.watches.list[2].enabled == false, "重复 setup 保留 enabled=false")
local raw2 = read_file(file)
check(raw2:find("x + 1", 1, true) ~= nil, "重复 setup 不会把 watch 文件写空", raw2)

-- 同 expression 重复 load 合并而不是追加
local again = core.load_watches(file)
check(again == 2, "重复 load 返回 2", again)
local snap_dedupe = core.snapshot()
check(snap_dedupe.watches.count == 2, "重复 load 不产生重复 watch", snap_dedupe.watches.count)
check(snap_dedupe.watches.list[1].label == "X", "重复 load 更新 label")

-- 项目切换：各自独立文件，切回不丢
local project2 = vim.fn.tempname() .. "_watch_proj2"
vim.fn.mkdir(project2, "p")
local switched = ws.switch(project2)
check(switched == 0, "切到新项目时列表为空", switched)
core.apply({ type = "watch.add", expression = "y", label = "Y" })
local file2 = ws.file_for(project2, state_dir)
vim.wait(1500, function()
	return vim.fn.filereadable(file2) == 1
end, 50)
check(file2 ~= file, "不同项目对应不同 watch 文件")
check(vim.fn.filereadable(file2) == 1, "新项目 watch 文件已写入", file2)
ws.switch(project)
local snap_back = core.snapshot()
check(
	snap_back.watches.count == 2
		and snap_back.watches.list[1].expression == "x + 1"
		and snap_back.watches.list[2].expression == "obj",
	"切回旧项目恢复原 watches",
	vim.inspect(snap_back.watches.list)
)
local raw_p2 = read_file(file2)
check(raw_p2:find("y", 1, true) ~= nil and raw_p2:find("x + 1", 1, true) == nil, "项目间数据不串", raw_p2)

-- 跨进程恢复
local child = vim.fn.tempname() .. ".lua"
vim.fn.writefile({
	"local project = " .. vim.inspect(project),
	"local file = " .. vim.inspect(file),
	"vim.cmd('cd ' .. vim.fn.fnameescape(project))",
	"local core = require('dap-core')",
	"core.setup({ breakpoint_state = false, watch_state = { dir = " .. vim.inspect(state_dir) .. ", root = project, notify = false } })",
	"local snap = core.snapshot()",
	"local a, b = snap.watches.list[1], snap.watches.list[2]",
	"if snap.watches.count == 2 and a and b and a.expression == 'x + 1' and a.label == 'X' and b.expression == 'obj' and b.enabled == false then",
	"  print('CHILD_OK')",
	"else",
	"  print('CHILD_FAIL ' .. vim.inspect(snap.watches))",
	"end",
	"vim.cmd('qa!')",
}, child)
local out = vim.fn.system({
	vim.v.progpath,
	"--headless",
	"-u",
	"NONE",
	"--cmd",
	"set rtp+=" .. repo,
	"-l",
	child,
})
check(out:find("CHILD_OK", 1, true) ~= nil, "新进程启动后恢复 watch", out)

-- 显式 watch_file：单文件模式自动读写，即使 watch_state=false
local wf = vim.fn.tempname() .. "/nested/watches.json"
core.setup({ breakpoint_state = false, watch_state = false, watch_file = wf })
check(ws._state().enabled == true and ws._state().file == wf, "显式 watch_file 启用单文件模式")
core.apply({ type = "watch.add", expression = "z", label = "Z" })
vim.wait(1500, function()
	return vim.fn.filereadable(wf) == 1
end, 50)
check(vim.fn.filereadable(wf) == 1, "watch_file 自动写入", wf)
core.setup({ breakpoint_state = false, watch_state = false, watch_file = wf })
local snap_wf = core.snapshot()
check(
	snap_wf.watches.count == 1 and snap_wf.watches.list[1].expression == "z",
	"watch_file 重启恢复",
	vim.inspect(snap_wf.watches)
)

-- 损坏文件容错：不崩溃，按空列表启动
local bad = vim.fn.tempname() .. ".json"
vim.fn.writefile({ "{not json" }, bad)
local ok_bad = pcall(function()
	core.setup({ breakpoint_state = false, watch_file = bad })
end)
check(ok_bad and core.snapshot().watches.count == 0, "损坏 watch 文件容错")

if #failures > 0 then
	print("FAILURES: " .. #failures)
	for _, f in ipairs(failures) do
		print(" - " .. f)
	end
	os.exit(1)
end
print("integration_watch_persist OK")
