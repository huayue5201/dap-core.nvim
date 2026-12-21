-- tests/integration_exception.lua
-- 异常断点 + 变量分页 + output 分类，跑真实 debugpy：
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_exception.lua
--
-- 验证：capabilities 暴露 exceptionBreakpointFilters → 用 anchor={filter=...} 建
--       exception 断点 → setExceptionBreakpoints(filters) → stopped reason=exception
--       → scopes/variables 分页参数被接受 → session.output 有 category

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
require("dap-ext.adapters").install()

local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({
	"def boom():",
	'    raise ValueError("kaboom")',
	"",
	"try:",
	"    boom()",
	"except ValueError as e:",
	'    print("caught", e)',
}, script)

core.setup({ workspace_folder = vim.fn.fnamemodify(script, ":h"), file = script })

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what .. (detail and (" — " .. tostring(detail)) or ""))
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

core.on("session.error", function(p)
	check(false, "session.error " .. tostring(p.stage), p.err)
end)

local output = {}
core.on("session.output", function(e)
	table.insert(output, e)
end)

-- 在 initialize 之前就建异常断点：caps 未知时按"暂定可用"处理（本地意图优先），
-- 真正不支持会在 sync 阶段被跳过
local r, rerr = core.apply({ type = "breakpoint.toggle_at", anchor = { filter = "raised" } })
check(r ~= nil, "exception breakpoint recorded before initialize", rerr and rerr.code)

local stopped = {}
local done = false
local exception_event = nil
core.on("session.exception", function(p)
	exception_event = p
end)
core.on("session.stopped", function(e)
	table.insert(stopped, e.reason)
	if #stopped == 1 then
		local snap = core.snapshot()
		local exception_bps = {}
		for _, bp in ipairs(snap.breakpoints.list or snap.breakpoints) do
			if bp.kind == "exception" then
				table.insert(exception_bps, bp)
			end
		end
		check(#exception_bps >= 1, "exception breakpoint in store")
		check(#snap.exception_filters >= 1, "adapter exposed exception filters", #snap.exception_filters)

		-- 变量分页：start/count 被 adapter 接受（不报错即通过）
		core.query("stack_trace", { thread_id = e.thread_id }, function(err, frames)
			check(err == nil and #frames > 0, "stack frames", err)
			if not frames or not frames[1] then
				done = true
				return
			end
			core.query("scopes", { frame_id = frames[1].id }, function(serr, scopes)
				check(serr == nil and #scopes > 0, "scopes", serr)
				if not scopes or not scopes[1] then
					done = true
					return
				end
				core.query("variables", {
					reference = scopes[1].variablesReference,
					start = 0,
					count = 2,
				}, function(verr, vars)
					check(verr == nil, "paged variables accepted", verr)
					check(type(vars) == "table", "paged variables returned")
					done = true
				end)
			end)
		end)
	end
end)

core.launch({
	type = "debugpy",
	name = "exception",
	request = "launch",
	program = script,
	cwd = vim.fn.fnamemodify(script, ":h"),
	console = "internalConsole",
	justMyCode = false,
})

local ok, msg = pcall(vim.wait, 20000, function()
	return done
end, 50)
check(ok and done, "reached exception stop and paged variables", msg)
check(stopped[1] == "exception" or stopped[1] == "raise", "stopped for exception", stopped[1])

vim.wait(3000, function()
	local s = core.snapshot().sessions[1]
	return exception_event ~= nil or (s and s.stopped and s.stopped.exception ~= nil)
end, 50)
check(exception_event ~= nil, "exceptionInfo arrived automatically", exception_event)
local exception_body = exception_event and exception_event.exception or nil
check(exception_body ~= nil, "exceptionInfo event carries body", exception_event)
check(
	exception_body ~= nil and (exception_body.description ~= nil or exception_body.exceptionId ~= nil),
	"exceptionInfo has description/exceptionId",
	exception_body
)
local stopped_snap = core.snapshot().sessions[1] and core.snapshot().sessions[1].stopped or nil
check(stopped_snap and stopped_snap.exception ~= nil, "exceptionInfo attached to stopped snapshot")

-- stdout 分类：脚本里 print("caught", e) 会以 category=stdout 到达
pcall(vim.wait, 2000, function()
	return #output > 0
end, 50)
check(#output > 0, "output events observed", #output)
if #output > 0 then
	check(output[1].category ~= nil, "output has a category", output[1].category)
end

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
	print("integration_exception OK")
end
