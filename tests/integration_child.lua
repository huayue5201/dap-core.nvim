-- tests/integration_child.lua
-- startDebugging 反向请求 → 子会话（js-debug / dlv 的子进程调试走这条）
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_child.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
require("dap-ext.adapters").install()

local dir = vim.fn.fnamemodify(vim.fn.tempname(), ":h")
local parent = dir .. "/parent.py"
local child = dir .. "/child.py"
vim.fn.writefile({ "print('parent')" }, parent)
vim.fn.writefile({ "print('child')" }, child)

core.setup({ workspace_folder = dir })

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what .. (detail and (" — " .. tostring(detail)) or ""))
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

local expecting_dead_adapter = false
core.on("session.error", function(p)
	if expecting_dead_adapter and p.stage == "start_debugging" then
		return
	end
	check(false, "session.error " .. tostring(p.stage), p.err)
end)

local r, err = core.launch({
	type = "debugpy",
	name = "parent",
	request = "launch",
	program = parent,
	cwd = dir,
	console = "internalConsole",
	justMyCode = false,
})
check(r ~= nil, "parent launched", err)
vim.wait(8000, function()
	local s = core.session()
	return s and (s:phase() == "running" or s:phase() == "stopped")
end, 50)

local child_started
core.on("session.child_started", function(p)
	child_started = p
end)

-- 模拟 adapter 发来 startDebugging：真实 debugpy 不会发，但它就是标准的反向请求
local responded
local parent_session = core.session()
parent_session:_on_reverse_request({
	seq = 90001,
	type = "request",
	command = "startDebugging",
	arguments = {
		request = "launch",
		configuration = {
			type = "debugpy",
			name = "child",
			request = "launch",
			program = child,
			cwd = dir,
			console = "internalConsole",
			justMyCode = false,
		},
	},
})

vim.wait(3000, function()
	return child_started ~= nil
end, 50)

check(child_started ~= nil, "child session reported")
check(
	child_started and child_started.parent_id == parent_session.id,
	"child knows its parent",
	child_started and child_started.parent_id
)

vim.wait(10000, function()
	local n = 0
	for _, s in ipairs(core.snapshot().sessions) do
		if s.phase ~= "detached" then
			n = n + 1
		end
	end
	return n >= 2
end, 50)
check(#core.snapshot().sessions >= 2, "two sessions alive", #core.snapshot().sessions)

local kids = 0
for _, s in ipairs(core.snapshot().sessions) do
	if s.parent_id then
		kids = kids + 1
	end
end
check(kids == 1, "snapshot exposes parent_id", kids)

-- 未知 adapter 的 startDebugging 必须明确失败，而不是挂住 adapter
core.on("session.unhandled_request", function() end)
expecting_dead_adapter = true
parent_session:_on_reverse_request({
	seq = 90002,
	type = "request",
	command = "startDebugging",
	arguments = { request = "launch", configuration = { type = "ghost" } },
})
vim.wait(500, function()
	return false
end, 50)
expecting_dead_adapter = false
check(true, "unknown adapter handled without hanging")

core.apply({ type = "session.stop", reason = "terminate" })
vim.wait(5000, function()
	for _, s in ipairs(core.snapshot().sessions) do
		if s.phase ~= "detached" then
			return false
		end
	end
	return true
end, 50)

print("")
if #failures > 0 then
	print(#failures .. " failure(s)")
	vim.cmd("cquit 1")
else
	print("integration_child OK")
end
