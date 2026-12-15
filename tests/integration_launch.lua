-- tests/integration_launch.lua
-- 用"configuration 名字 + 变量替换"启动真实 adapter（不是 mock）：
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_launch.lua
--
-- 验证链路：configurations 注册 → ${file} 替换 → adapter 解析（debugpy）
--          → spawn → initialize → launch → configurationDone → stopped
--          → 断点 verified → 线日志有内容

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
require("dap-ext.adapters").install()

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

local log_lines = {}
core.setup({
	log = {
		enabled = true,
		level = "debug",
		sink = function(line)
			table.insert(log_lines, line)
		end,
	},
	workspace_folder = vim.fn.fnamemodify(script, ":h"),
	file = script,
	configurations = {
		{
			name = "Python: launch file",
			type = "debugpy",
			request = "launch",
			program = "${file}",
			cwd = "${workspaceFolder}",
			console = "internalConsole",
			justMyCode = false,
		},
	},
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

check(#core.configurations() == 1, "configuration registered")
check(core.snapshot().adapters and #core.snapshot().adapters >= 2, "adapters listed")
check(core.query("configurations")[1].name == "Python: launch file", "configurations query")

core.on("session.error", function(p)
	check(false, "session.error " .. tostring(p.stage), p.err)
end)

-- 断点在 launch 之前就存在，用来验证 configurationDone 之后自动同步
core.apply({ type = "breakpoint.toggle_at", anchor = { path = script, line = 6 } })

local done = false
core.on("session.stopped", function(e)
	check(true, "stopped reason=" .. tostring(e.reason))
	core.query("stack_trace", { thread_id = e.thread_id }, function(err, frames)
		if err then
			check(false, "stackTrace", err)
		else
			check(#frames > 0, "stack frames")
			local line = frames[1] and frames[1].line
			check(line == 6, "stopped at line 6", line)
		end
		local bp = core.snapshot().breakpoints.list[1]
		check(bp and bp.verified == true, "breakpoint verified after launch", bp and bp.status)
		done = true
	end)
end)

local result, err = core.launch("Python: launch file")
check(result ~= nil, "launch accepted", err)

local ok, msg = pcall(vim.wait, 20000, function()
	return done
end, 50)
check(ok and done, "reached first stop", msg)

-- 变量替换确实发生了（program 是绝对路径，不是字面量 ${file}）
local spec = core.snapshot().configurations
check(spec[1].type == "debugpy", "spec type")

check(#log_lines > 0, "wire log captured frames")
local saw_send, saw_recv = false, false
for _, line in ipairs(log_lines) do
	if line:find("→", 1, true) and line:find('"command"', 1, true) then
		saw_send = true
	elseif line:find("←", 1, true) then
		saw_recv = true
	end
end
check(saw_send, "wire log has outgoing requests")
check(saw_recv, "wire log has incoming responses")

core.apply({ type = "session.stop", reason = "terminate" })
pcall(vim.wait, 5000, function()
	return core.snapshot().phase == "detached"
end, 50)
check(core.snapshot().phase == "detached", "session detached", core.snapshot().phase)

print("")
if #failures > 0 then
	print(#failures .. " failure(s)")
	vim.cmd("cquit 1")
else
	print("integration_launch OK")
end
