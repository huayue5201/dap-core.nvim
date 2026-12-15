-- tests/integration_sourcemap.lua
-- 远程调试的路径映射：adapter 看到远端路径，用户看本地 buffer。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_sourcemap.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
require("dap-ext.adapters").install()

local code = {
	"def add(a, b):",
	"    total = a + b", -- 2
	"    return total",
	"",
	"print(add(1, 2))",
}

-- 远端目录：debugpy 实际跑的那份代码；本地目录：用户 buffer 所在
local remote_dir = vim.fn.tempname() .. "_remote"
local local_dir = vim.fn.tempname() .. "_local"
vim.fn.mkdir(remote_dir, "p")
vim.fn.mkdir(local_dir, "p")
local remote_file = remote_dir .. "/app.py"
local local_file = local_dir .. "/app.py"
vim.fn.writefile(code, remote_file)
vim.fn.writefile(code, local_file)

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
	config = {
		name = "remote-demo",
		type = "python",
		request = "launch",
		program = remote_file,
		pathMappings = { { remote = remote_dir, ["local"] = local_dir } },
	},
})

-- 用户在**本地**路径上下的断点，adapter 那边必须是远端路径
vim.cmd("edit " .. vim.fn.fnameescape(local_file))
local bp = core.apply({
	type = "breakpoint.add",
	kind = "source",
	payload = { source = { path = local_file }, line = 2 },
}).breakpoint
check(bp ~= nil, "断点建在本地路径上")
check(bp.payload.source.path == local_file, "store 里存本地路径", bp.payload.source.path)

local stops = {}
core.on("session.stopped", function(p)
	table.insert(stops, p)
end)

core.apply({ type = "session.launch", name = "remote-demo" })
vim.wait(20000, function()
	return #stops >= 1
end, 50)
check(#stops >= 1, "远端的程序命中了本地路径的断点")

vim.wait(5000, function()
	local list = core.snapshot().breakpoints.list
	return list[1] and list[1].status == "verified"
end, 50)
local list = core.snapshot().breakpoints.list
check(list[1] and list[1].status == "verified", "adapter 回报的断点是 verified", list[1] and list[1].status)
check(
	list[1] and list[1].payload.source.path == local_file,
	"状态回写后 store 仍是本地路径",
	list[1] and list[1].payload.source.path
)

-- 栈帧的 source.path 必须是本地路径（否则 UI 找不到 buffer、jump 会失败）
local frame_path
core.query("stack_trace", { thread_id = stops[1].thread_id }, function(err, frames)
	if err or not frames or not frames[1] then
		return
	end
	frame_path = frames[1].source and frames[1].source.path
end)
vim.wait(10000, function()
	return frame_path ~= nil
end, 50)
check(frame_path == local_file, "栈帧源路径翻译回本地", frame_path)

-- 全局默认映射同样生效（启动配置里不写）
core.apply({ type = "session.stop", reason = "terminate" })
-- 注意 setup 会重建状态（断点 store 也跟着重建），所以要重新下断点
core.setup({ path_mappings = { { remote = remote_dir, ["local"] = local_dir } } })
core.apply({ type = "breakpoint.add", kind = "source", payload = { source = { path = local_file }, line = 2 } })
-- setup 换了 bus，监听器要重挂
stops = {}
core.on("session.stopped", function(p)
	table.insert(stops, p)
end)
core.apply({
	type = "config.add",
	config = { name = "remote-global", type = "python", request = "launch", program = remote_file },
})
stops = {}
core.apply({ type = "session.launch", name = "remote-global" })
vim.wait(20000, function()
	return #stops >= 1
end, 50)
check(#stops >= 1, "全局 path_mappings 也能命中")
core.apply({ type = "session.stop", reason = "terminate" })

if #failures > 0 then
	print(#failures .. " failure(s)")
	os.exit(1)
end
print("integration_sourcemap OK")
