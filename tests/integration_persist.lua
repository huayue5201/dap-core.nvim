-- tests/integration_persist.lua
-- 断点持久化端到端：建断点 → 落盘（目录自动创建）→ 新 nvim 进程启动 → 断点恢复。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_persist.lua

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

local project = vim.fn.tempname() .. "_proj"
vim.fn.mkdir(project .. "/src", "p")
local script = project .. "/src/a.py"
vim.fn.writefile({ "def f(x):", "    return x + 1", "", "print(f(1))" }, script)

-- 让 state 目录不存在，验证自动创建
local state_dir = vim.fn.tempname() .. "/nested/state/breakpoints"
vim.fn.mkdir(vim.fn.fnamemodify(state_dir, ":h"), "p")

vim.cmd("cd " .. vim.fn.fnameescape(project))
local core = require("dap-core")
local bs = require("dap-ext.breakpoint_state")
-- 插件默认开启断点持久化：只取消测试脚本的全局关闭，用临时目录作为持久化目录
vim.g.dap_core_no_persist = nil
core.setup({ breakpoint_state = { dir = state_dir, root = project, notify = false } })
check(bs._state().enabled == true, "插件默认启用断点持久化")

local ok_add, err_add = core.apply({
	type = "breakpoint.add_at",
	anchor = { path = script, line = 2 },
	payload = { condition = "x > 0", hit_condition = "3", log_message = "hit" },
})
check(ok_add ~= nil and err_add == nil, "断点已建立", err_add and err_add.message)

-- 等防抖保存
vim.wait(1200, function()
	return vim.fn.filereadable(bs._state() and require("dap-ext.breakpoint_state").file_for(project, state_dir) or "")
		== 1
end, 50)
local file = bs.file_for(project, state_dir)
check(vim.fn.filereadable(file) == 1, "断点文件已写入（目录自动创建）", file)
local raw = io.open(file, "r") and io.open(file, "r"):read("*a") or ""
check(
	raw:find('"condition":"x > 0"', 1, true) ~= nil or raw:find('"condition": "x > 0"', 1, true) ~= nil,
	"文件里只有用户意图（condition）",
	raw
)

-- 回归：真实启动顺序是先有隐式 setup（如 register_adapter 触发），随后显式 core.setup。
-- 旧实现会在第二次 setup 时把已落盘的断点文件覆盖成空文件。
core.setup({ breakpoint_state = { dir = state_dir, root = project, notify = false } })
local snap_resetup = core.snapshot()
check(snap_resetup.breakpoints.count == 1, "显式 core.setup 重载后断点仍在", snap_resetup.breakpoints.count)
local raw2 = io.open(file, "r") and io.open(file, "r"):read("*a") or ""
check(raw2:find('"condition"', 1, true) ~= nil, "重复 setup 不会把断点文件写空", raw2)

-- 再模拟一次进程内"重启"：先关掉旧状态（会把当前断点存盘），重建 core 状态，再从文件恢复
bs.disable()
core.setup({ breakpoint_state = false })
bs.setup({ dir = state_dir, root = project, notify = false })
local snap = core.snapshot()
check(snap.breakpoints.count == 1, "恢复后断点数量为 1", snap.breakpoints.count)
local bp = snap.breakpoints.list[1]
check(
	bp ~= nil and bp.kind == "source" and bp.payload.line == 2,
	"恢复断点位置正确",
	bp and vim.inspect(bp.payload)
)
check(bp ~= nil and bp.payload.condition == "x > 0" and bp.payload.hit_condition == "3", "恢复条件与命中次数")
check(bp ~= nil and bp.status == "pending", "恢复后状态为 pending（无会话）", bp and bp.status)

-- 再用子进程真正重启一次，证明跨进程有效
local child = vim.fn.tempname() .. ".lua"
vim.fn.writefile({
	"local project = " .. vim.inspect(project),
	"local file = " .. vim.inspect(file),
	"vim.cmd('cd ' .. vim.fn.fnameescape(project))",
	"local core = require('dap-core')",
	"core.setup({ breakpoint_state = false })",
	"local bs = require('dap-ext.breakpoint_state')",
	"bs.setup({ dir = " .. vim.inspect(state_dir) .. ", root = project, notify = false })",
	"local snap = core.snapshot()",
	"local bp = snap.breakpoints.list[1]",
	"if snap.breakpoints.count == 1 and bp and bp.payload.condition == 'x > 0' and bp.payload.line == 2 then",
	"  print('CHILD_OK')",
	"else",
	"  print('CHILD_FAIL ' .. vim.inspect(snap.breakpoints))",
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
check(out:find("CHILD_OK", 1, true) ~= nil, "新进程启动后恢复断点", out)

if #failures > 0 then
	print("FAILURES: " .. #failures)
	for _, f in ipairs(failures) do
		print(" - " .. f)
	end
	os.exit(1)
end
print("integration_persist OK")
