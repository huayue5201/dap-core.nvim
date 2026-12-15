-- tests/integration_debugpy.lua
-- 真实 adapter 端到端验证（不是 mock）：
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_debugpy.lua
--
-- 验证链路：spawn → initialize → launch → initialized → 同步断点 → configurationDone
--          → stopped → stackTrace → continue → stopped → disconnect
-- 仅依赖本机的 python3 + debugpy。

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
require("dap-ext.adapters").install()
core.setup({})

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

local log = {}
local function note(fmt, ...)
	local line = string.format(fmt, ...)
	table.insert(log, line)
	print(line)
end

core.on("session.state", function(p)
	note("state: %s → %s", p.from, p.to)
end)
core.on("session.error", function(p)
	note("ERROR %s: %s", p.stage, tostring(p.err))
end)
core.on("sync.sent", function(p)
	note("sync sent %s (%d) phase=%s", p.group, p.count, core.snapshot().phase)
end)
core.on("sync.done", function(p)
	note("sync done %s", p.group)
end)

-- 用锚点 API：调用方只说"在这个文件的第 6 行"，由描述符决定成哪种断点
local bp = assert(core.apply({
	type = "breakpoint.toggle_at",
	anchor = { path = script, line = 6 },
}).breakpoint)

local stops = 0
local finished = false

core.on("session.stopped", function(e)
	stops = stops + 1
	note("stopped #%d reason=%s", stops, tostring(e.reason))
	core.query("stack_trace", { thread_id = e.thread_id }, function(err, frames)
		if err then
			note("stackTrace failed: %s", tostring(err))
			return
		end
		local top = frames and frames[1]
		note("top frame: %s:%s %s", top and top.source and top.source.path, top and top.line, top and top.name)
		if stops >= 2 then
			finished = true
			core.stop()
			return
		end
		core.session():continue(e.thread_id)
	end)
end)

local ok, err = core.start({
	type = "debugpy",
	request = "launch",
	transport = { kind = "stdio", command = "python3", args = { "-m", "debugpy.adapter" } },
	arguments = { program = script, console = "internalConsole", justMyCode = false },
})
if not ok then
	print("start failed: " .. tostring(err))
	os.exit(1)
end

local reached = vim.wait(30000, function()
	return finished
end, 100)

local snap = core.snapshot()
print("---")
print(
	"reached="
		.. tostring(reached)
		.. " stops="
		.. stops
		.. " bp_status="
		.. tostring(snap.breakpoints.kinds.source[1].status)
		.. " sessions="
		.. #snap.sessions
		.. " session_id="
		.. tostring(snap.active_session)
)

vim.fn.delete(script)

if not reached or stops < 2 or snap.breakpoints.kinds.source[1].status ~= "verified" then
	os.exit(1)
end
print("OK")
os.exit(0)
