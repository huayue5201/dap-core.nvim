-- tests/integration_persist.lua
-- 断点持久化端到端：按源文件路径分片落盘，重启（改 cwd 也）恢复；旧版按 cwd 文件迁移；多实例写前合并。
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
local persist = require("dap-core.breakpoint.persist")
-- 插件默认开启断点持久化：只取消测试脚本的全局关闭，用临时目录作为持久化目录
vim.g.dap_core_no_persist = nil
core.setup({ breakpoint_state = { dir = state_dir, root = project, notify = false }, watch_state = false })
check(bs._state().enabled == true, "插件默认启用断点持久化")
check(bs.root() == bs.canonical_source(project), "workspace root 已记录", bs.root())

local ok_add, err_add = core.apply({
	type = "breakpoint.add_at",
	anchor = { path = script, line = 2 },
	payload = { condition = "x > 0", hit_condition = "3", log_message = "hit" },
})
check(ok_add ~= nil and err_add == nil, "断点已建立", err_add and err_add.message)

local file = bs.shard_for(script, state_dir)
check(file:find("/files/", 1, true) ~= nil, "分片位于 files/ 目录下", file)
vim.wait(1200, function()
	return vim.fn.filereadable(file) == 1
end, 50)
check(vim.fn.filereadable(file) == 1, "按源文件路径的分片已写入（目录自动创建）", file)
local raw = io.open(file, "r") and io.open(file, "r"):read("*a") or ""
check(
	raw:find('"condition":"x > 0"', 1, true) ~= nil or raw:find('"condition": "x > 0"', 1, true) ~= nil,
	"文件里只有用户意图（condition）",
	raw
)
check(raw:find('"source"', 1, true) ~= nil, "分片带 source 元数据", raw)

-- 回归：真实启动顺序是先有隐式 setup（如 register_adapter 触发），随后显式 core.setup。
-- 旧实现会在第二次 setup 时把已落盘的断点文件覆盖成空文件。
core.setup({ breakpoint_state = { dir = state_dir, root = project, notify = false }, watch_state = false })
local snap_resetup = core.snapshot()
check(snap_resetup.breakpoints.count == 1, "显式 core.setup 重载后断点仍在", snap_resetup.breakpoints.count)
local raw2 = io.open(file, "r") and io.open(file, "r"):read("*a") or ""
check(raw2:find('"condition"', 1, true) ~= nil, "重复 setup 不会把断点文件写空", raw2)

-- 再模拟一次进程内"重启"：先关掉旧状态（会把当前断点存盘），重建 core 状态，再从分片恢复
bs.disable()
core.setup({ breakpoint_state = false, watch_state = false })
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

-- 子进程真正重启：cwd=/、root=/ 且未打开该项目 buffer 时，失活分片不加载（但磁盘文件保留）。
local canonical_script = bs.canonical_source(script)
local child_nobuf = vim.fn.tempname() .. ".lua"
vim.fn.writefile({
	"vim.cmd('cd /')",
	"local core = require('dap-core')",
	"core.setup({ breakpoint_state = false, watch_state = false })",
	"local bs = require('dap-ext.breakpoint_state')",
	"bs.setup({ dir = " .. vim.inspect(state_dir) .. ", root = '/', notify = false })",
	"local snap = core.snapshot()",
	"if snap.breakpoints.count == 0 and vim.fn.filereadable(" .. vim.inspect(file) .. ") == 1 then",
	"  print('CHILD_OK')",
	"else",
	"  print('CHILD_FAIL ' .. vim.inspect(snap.breakpoints))",
	"end",
	"vim.cmd('qa!')",
}, child_nobuf)
local out_nobuf = vim.fn.system({
	vim.v.progpath,
	"--headless",
	"-u",
	"NONE",
	"--cmd",
	"set rtp+=" .. repo,
	"-l",
	child_nobuf,
})
check(out_nobuf:find("CHILD_OK", 1, true) ~= nil, "无活动 buffer/会话时不同 cwd 不恢复失活分片", out_nobuf)

-- 子进程打开源文件 buffer 后，即使 cwd=/、root=/ 也能恢复该文件断点。
local child_buf = vim.fn.tempname() .. ".lua"
vim.fn.writefile({
	"vim.cmd('cd /')",
	"vim.cmd('edit ' .. vim.fn.fnameescape(" .. vim.inspect(script) .. "))",
	"local core = require('dap-core')",
	"core.setup({ breakpoint_state = false, watch_state = false })",
	"local bs = require('dap-ext.breakpoint_state')",
	"bs.setup({ dir = " .. vim.inspect(state_dir) .. ", root = '/', notify = false })",
	"local snap = core.snapshot()",
	"local bp = snap.breakpoints.list[1]",
	"if snap.breakpoints.count == 1 and bp and bp.payload.condition == 'x > 0' and bp.payload.line == 2",
	"  and bp.payload.source.path == " .. vim.inspect(canonical_script) .. " then",
	"  print('CHILD_OK')",
	"else",
	"  print('CHILD_FAIL ' .. vim.inspect(snap.breakpoints))",
	"end",
	"vim.cmd('qa!')",
}, child_buf)
local out_buf = vim.fn.system({
	vim.v.progpath,
	"--headless",
	"-u",
	"NONE",
	"--cmd",
	"set rtp+=" .. repo,
	"-l",
	child_buf,
})
check(out_buf:find("CHILD_OK", 1, true) ~= nil, "打开源文件 buffer 后跨 cwd 可恢复断点", out_buf)

-- 活动范围切换：切到无关 root 时从 store 移除但磁盘分片保留；打开 buffer 或切回 root 恢复。
local other_root = vim.fn.tempname() .. "_other"
vim.fn.mkdir(other_root, "p")
local switched = bs.switch(other_root)
check(switched == 0 and core.snapshot().breakpoints.count == 0, "切到无关 root 后失活分片从 store 移除")
check(vim.fn.filereadable(file) == 1, "失活不会删除磁盘分片")
local raw_meta = io.open(file, "r") and io.open(file, "r"):read("*a") or ""
check(raw_meta:find('"roots"', 1, true) ~= nil, "分片带 roots 元数据", raw_meta)
vim.cmd("edit " .. vim.fn.fnameescape(script))
check(core.snapshot().breakpoints.count == 1, "打开活动源文件 buffer 后重新加载分片")
vim.cmd("bwipeout!")
check(core.snapshot().breakpoints.count == 0, "关闭 buffer 后失活分片再次移除")
bs.switch(project)
check(core.snapshot().breakpoints.count == 1, "切回原 root 后恢复断点")

-- 多实例合并：模拟另一个 Neovim 在本实例加载后往同一分片追加断点，本实例再写不得覆盖它。
local ok_add2 = core.apply({
	type = "breakpoint.add_at",
	anchor = { path = script, line = 1 },
})
check(ok_add2 ~= nil, "本实例再添加一个断点")
local disk_data = persist.read_data(file)
check(type(disk_data) == "table" and #disk_data.breakpoints == 1, "写前磁盘分片只有原断点", disk_data and vim.inspect(disk_data))
disk_data.breakpoints[#disk_data.breakpoints + 1] = {
	kind = "source",
	enabled = true,
	payload = { source = { path = script }, line = 4 },
}
check(persist.write_data(file, disk_data), "模拟另一实例写入分片")
vim.wait(1200, function()
	local d = persist.read_data(file)
	return type(d) == "table" and #d.breakpoints == 3
end, 50)
local merged_data = persist.read_data(file)
check(
	type(merged_data) == "table" and #merged_data.breakpoints == 3,
	"写前合并保留另一实例追加的断点",
	merged_data and vim.inspect(merged_data)
)
local lines = {}
for _, it in ipairs(type(merged_data) == "table" and merged_data.breakpoints or {}) do
	lines[#lines + 1] = it.payload and it.payload.line
end
table.sort(lines)
check(lines[1] == 1 and lines[2] == 2 and lines[3] == 4, "合并后行号齐全", vim.inspect(lines))

-- 旧版按 cwd 的断点文件迁移：源断点拆到 files/，当前 root 的无源断点进 workspace/，旧文件删除。
local project2 = vim.fn.tempname() .. "_proj2"
vim.fn.mkdir(project2 .. "/src", "p")
local script2 = project2 .. "/src/b.py"
vim.fn.writefile({ "def g():", "    return 2" }, script2)
local state_dir2 = vim.fn.tempname() .. "/migrate/breakpoints"
local legacy = bs.legacy_file_for(project2, state_dir2)
vim.fn.mkdir(vim.fn.fnamemodify(legacy, ":h"), "p")
local legacy_payload = {
	version = 1,
	breakpoints = {
		{ kind = "source", enabled = true, payload = { source = { path = script2 }, line = 2 } },
		{ kind = "function", enabled = true, payload = { name = "g" } },
	},
}
local lf = assert(io.open(legacy, "w"))
lf:write(vim.json.encode(legacy_payload))
lf:close()
core.setup({ breakpoint_state = false, watch_state = false })
bs.setup({ dir = state_dir2, root = project2, notify = false })
local msnap = core.snapshot()
check(msnap.breakpoints.count == 2, "迁移后恢复源断点与无源断点", msnap.breakpoints.count)
check(vim.fn.filereadable(legacy) == 0, "旧版按 cwd 文件已删除", legacy)
check(vim.fn.filereadable(bs.shard_for(script2, state_dir2)) == 1, "源断点已迁移到 files/ 分片")
check(
	vim.fn.filereadable(bs.workspace_file_for(project2, state_dir2)) == 1,
	"无源断点已迁移到 workspace 分片"
)
local wsraw = io.open(bs.workspace_file_for(project2, state_dir2), "r")
local wsjson = wsraw and wsraw:read("*a") or ""
if wsraw then
	wsraw:close()
end
check(wsjson:find('"roots"', 1, true) ~= nil, "迁移后的 workspace 分片带 roots 元数据", wsjson)

if #failures > 0 then
	print("FAILURES: " .. #failures)
	for _, f in ipairs(failures) do
		print(" - " .. f)
	end
	os.exit(1)
end
print("integration_persist OK")
