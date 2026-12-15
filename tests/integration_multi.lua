-- tests/integration_multi.lua
-- 多会话：两个真实 debugpy 会话同时活着，断点各自同步、各自回填状态。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_multi.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
require("dap-ext.adapters").install()

local dir = vim.fn.fnamemodify(vim.fn.tempname(), ":h")
local a = dir .. "/a.py"
local b = dir .. "/b.py"
vim.fn.writefile({ "x = 1", "print('a', x)" }, a)
vim.fn.writefile({ "y = 2", "print('b', y)" }, b)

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

core.on("session.error", function(p)
	check(false, "session.error " .. tostring(p.stage), p.err)
end)

-- 两个断点，属于两个不同文件（buffer scope → 两个 setBreakpoints 批次）
core.apply({ type = "breakpoint.add_at", anchor = { path = a, line = 2 } })
core.apply({ type = "breakpoint.add_at", anchor = { path = b, line = 2 } })

local sent_sessions = {}
core.on("sync.sent", function(e)
	sent_sessions[e.session_id] = (sent_sessions[e.session_id] or 0) + 1
end)

local function launch(program)
	local res, err = core.launch({
		type = "debugpy",
		name = program,
		request = "launch",
		program = program,
		cwd = dir,
		console = "internalConsole",
		justMyCode = false,
	})
	return res, err
end

local r1, e1 = launch(a)
check(r1 ~= nil, "first launch", e1)
vim.wait(8000, function()
	return core.snapshot().phase == "stopped" or core.snapshot().phase == "running"
end, 50)

local r2, e2 = launch(b)
check(r2 ~= nil, "second launch creates another session", e2)
check(r1 and r2 and r1.session_id ~= r2.session_id, "two distinct session ids", r1 and r1.session_id)

vim.wait(10000, function()
	local n = 0
	for _, s in ipairs(core.snapshot().sessions) do
		if s.phase == "stopped" then
			n = n + 1
		end
	end
	return n >= 2
end, 50)

local snap = core.snapshot()
check(#snap.sessions >= 2, "snapshot lists both sessions", #snap.sessions)
check(#core.sessions() >= 2, "core.sessions() lists both")

local verified = 0
for _, bp in ipairs(snap.breakpoints.list) do
	if bp.verified then
		verified = verified + 1
	end
end
check(verified >= 2, "breakpoints verified in both sessions", verified)
check((sent_sessions[r1.session_id] or 0) > 0, "session 1 received breakpoints", sent_sessions[r1.session_id])
check((sent_sessions[r2.session_id] or 0) > 0, "session 2 received breakpoints", sent_sessions[r2.session_id])

-- 每个断点都有自己的按会话状态
local bp = snap.breakpoints.list[1]
if bp then
	local per = 0
	for _ in pairs(bp.sessions or {}) do
		per = per + 1
	end
	check(per >= 2, "breakpoint carries per-session status", per)
end

-- 指定 session 查询：只查其中一个的线程
local got
core.query("threads", { session_id = r1.session_id }, function(err, threads)
	got = { err = err, threads = threads }
end)
vim.wait(3000, function()
	return got ~= nil
end, 50)
check(got and got.err == nil and #got.threads > 0, "query targets a specific session")

-- 主动结束第一个，第二个仍活着
core.apply({ type = "session.stop", session_id = r1.session_id, reason = "terminate" })
vim.wait(5000, function()
	return core.session(r1.session_id) == nil or core.session(r1.session_id):phase() == "detached"
end, 50)
check(core.session(r1.session_id) == nil or core.session(r1.session_id):phase() == "detached", "first session detached")
local alive = 0
for _, s in ipairs(core.snapshot().sessions) do
	if s.phase ~= "detached" then
		alive = alive + 1
	end
end
check(alive >= 1, "second session still alive", alive)

core.apply({ type = "session.stop", reason = "terminate" })
vim.wait(5000, function()
	local n = 0
	for _, s in ipairs(core.snapshot().sessions) do
		if s.phase ~= "detached" then
			n = n + 1
		end
	end
	return n == 0
end, 50)
check(#core.snapshot().sessions == 0, "all sessions closed", #core.snapshot().sessions)

print("")
if #failures > 0 then
	print(#failures .. " failure(s)")
	vim.cmd("cquit 1")
else
	print("integration_multi OK")
end
