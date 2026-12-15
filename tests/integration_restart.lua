-- tests/integration_restart.lua
-- 真实 adapter 端到端验证 restart（整轮重启）：
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_restart.lua
--
-- 验证：start → 断点命中 → restart() → 新会话 → 断点重新同步并再次命中。
-- 关键点：断点真值在 store 里（跨会话事实），重启后必须自己回来，不能靠调用方重设。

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

local function note(fmt, ...)
	print(string.format(fmt, ...))
end

core.on("session.error", function(p)
	note("ERROR %s: %s", p.stage, tostring(p.err))
end)
core.on("session.restarted", function(p)
	note("restarted mode=%s", tostring(p.mode))
end)

assert(core.apply({
	type = "breakpoint.toggle_at",
	anchor = { path = script, line = 6 },
}))

local stops, restarted, done = 0, false, false

core.on("session.stopped", function(e)
	stops = stops + 1
	note("stopped #%d reason=%s phase=%s", stops, tostring(e.reason), core.snapshot().phase)
	if stops == 1 and not restarted then
		restarted = true
		local ok, err = core.restart()
		note("restart -> %s %s", tostring(ok), tostring(err))
		return
	end
	done = true
	core.stop()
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

local reached = vim.wait(40000, function()
	return done
end, 100)

local snap = core.snapshot()
local bp = snap.breakpoints.kinds.source[1]
print("---")
print(
	string.format(
		"reached=%s stops=%d restarted=%s bp_status=%s sessions=%d",
		tostring(reached),
		stops,
		tostring(restarted),
		tostring(bp and bp.status),
		#snap.sessions
	)
)

vim.fn.delete(script)

if not reached or stops < 2 or not restarted or not bp or bp.status ~= "verified" then
	os.exit(1)
end
print("OK")
os.exit(0)
