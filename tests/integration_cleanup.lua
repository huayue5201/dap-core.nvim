-- tests/integration_cleanup.lua
-- 验证 adapter 进程组回收：普通 stop/close、强制 shutdown、VimLeavePre 注册。
-- 用 /bin/sh 启动一个带子进程的假 adapter，检查父/子孙进程都被清理。

vim.opt.rtp:append(vim.fn.getcwd())

local transport = require("dap-core.transport")
local core = require("dap-core")

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what .. (detail and (" — " .. tostring(detail)) or ""))
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

local uv = vim.uv or vim.loop
local function alive(pid)
	if not pid then
		return false
	end
	local ok, res = pcall(uv.kill, pid, 0)
	return ok and res ~= nil and res ~= false
end

local function wait_for(fn, ms)
	local ok = pcall(vim.wait, ms or 2000, fn, 20)
	return ok and fn()
end

local function spawn_tree(prefix)
	local pidfile = vim.fn.tempname() .. "-" .. prefix .. ".pid"
	local cmd = string.format("sleep 60 & echo $! > %q; wait", pidfile)
	local t = transport.stdio("/bin/sh", { "-c", cmd }, {
		on_data = function() end,
		on_exit = function() end,
		on_error = function() end,
	})
	assert(t and t:start())
	local parent = t._handle and t._handle:get_pid()
	local child
	local function read_child()
		if vim.fn.filereadable(pidfile) ~= 1 then
			return nil
		end
		local ok, lines = pcall(vim.fn.readfile, pidfile)
		return ok and tonumber(lines[1]) or nil
	end
	wait_for(function()
		child = read_child()
		return child ~= nil and alive(child)
	end)
	return t, parent, child, pidfile
end

-- 1) 普通 close：SIGTERM + 超时 SIGKILL，进程组内父子都被回收
do
	local t, parent, child, pidfile = spawn_tree("normal")
	check(parent ~= nil and child ~= nil, "stdio adapter tree started", parent and child)
	t:close()
	check(wait_for(function()
		return not alive(parent) and not alive(child)
	end, 3000), "normal close kills adapter and child", parent .. "/" .. tostring(child))
	pcall(vim.fn.delete, pidfile)
end

-- 2) 忽略 SIGTERM 的 adapter：兜底 SIGKILL 仍能回收整个进程组
do
	local pidfile = vim.fn.tempname() .. "-term-ignore.pid"
	-- 父进程和子进程都忽略 TERM，验证 500ms 后的 SIGKILL 兜底
	local cmd = string.format("trap '' TERM; sleep 60 & echo $! > %q; wait", pidfile)
	local t = transport.stdio("/bin/sh", { "-c", cmd }, {
		on_data = function() end,
		on_exit = function() end,
		on_error = function() end,
	})
	assert(t and t:start())
	local parent = t._handle and t._handle:get_pid()
	local child
	local function read_child()
		if vim.fn.filereadable(pidfile) ~= 1 then
			return nil
		end
		local ok, lines = pcall(vim.fn.readfile, pidfile)
		return ok and tonumber(lines[1]) or nil
	end
	wait_for(function()
		child = read_child()
		return child ~= nil and alive(child)
	end)
	check(parent ~= nil and child ~= nil, "term-ignoring tree started")
	t:close()
	check(wait_for(function()
		return not alive(parent) and not alive(child)
	end, 3000), "SIGKILL fallback kills term-ignoring group")
	pcall(vim.fn.delete, pidfile)
end

-- 3) core.shutdown（VimLeavePre 调用的入口）强制回收活动会话
do
	local pidfile = vim.fn.tempname() .. "-core.pid"
	local cmd = string.format("sleep 60 & echo $! > %q; wait", pidfile)
	core.setup({ breakpoint_state = false, watch_state = false })
	local ok, err = core.start({
		type = "fake",
		name = "fake",
		request = "launch",
		transport = { kind = "stdio", command = "/bin/sh", args = { "-c", cmd } },
		arguments = {},
	})
	check(ok ~= nil, "core.start accepted", err)
	local s = core.session()
	local parent = s and s.transport and s.transport._handle and s.transport._handle:get_pid()
	local child
	local function read_child()
		if vim.fn.filereadable(pidfile) ~= 1 then
			return nil
		end
		local ok, lines = pcall(vim.fn.readfile, pidfile)
		return ok and tonumber(lines[1]) or nil
	end
	wait_for(function()
		child = read_child()
		return child ~= nil and alive(child)
	end)
	check(parent ~= nil and child ~= nil, "core session adapter tree started")
	core.shutdown("test")
	check(wait_for(function()
		return not alive(parent) and not alive(child)
	end, 3000), "core.shutdown kills session adapter group")

	local autocmds = vim.api.nvim_get_autocmds({ event = "VimLeavePre", group = "dap-core-cleanup" })
	check(#autocmds >= 1, "VimLeavePre cleanup autocmd installed")
	pcall(vim.fn.delete, pidfile)
end

print("")
if #failures > 0 then
	print(#failures .. " failure(s)")
	vim.cmd("cquit 1")
else
	print("integration_cleanup OK")
end
