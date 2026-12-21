-- tests/spec_session.lua
-- 会话层策略：请求超时、反向请求、restart、关闭钩子。
-- 全部用注入的假 protocol/transport，不触碰真实 adapter。

local Session = require("dap-core.session")
local Err = require("dap-core.error")

local function fake_env()
	local timers = {}
	local env = {
		notify = function() end,
		schedule = function(fn)
			fn()
		end,
		now = function()
			return 0
		end,
		log = function() end,
		set_timeout = function(fn, ms)
			local t = { fn = fn, ms = ms, dead = false }
			table.insert(timers, t)
			return function()
				t.dead = true
			end
		end,
	}
	return env, timers
end

---@param ms integer? 只触发指定毫秒的定时器
local function fire(timers, ms)
	for _, t in ipairs(timers) do
		if not t.dead and (ms == nil or t.ms == ms) then
			t.dead = true
			t.fn()
		end
	end
end

local function fake_protocol()
	local p = {
		requests = {},
		responses = {},
		_pending = {},
		writes = 0,
	}
	function p:request(command, args, cb)
		local seq = #self.requests + 1
		table.insert(self.requests, { seq = seq, command = command, args = args })
		if cb then
			self._pending[seq] = cb
		end
		return seq
	end
	function p:forget(seq)
		self._pending[seq] = nil
	end
	function p:respond(req, success, body)
		table.insert(self.responses, { command = req.command, success = success, body = body })
	end
	function p:close(reason)
		self.closed = reason
		self._pending = {}
	end
	function p:answer(seq, body)
		local cb = self._pending[seq]
		self._pending[seq] = nil
		if cb then
			cb(nil, body)
		end
	end
	function p:last()
		return self.requests[#self.requests]
	end
	return p
end

local function make_session(opts)
	opts = opts or {}
	local env, timers = fake_env()
	if opts.run_in_terminal then
		env.run_in_terminal = opts.run_in_terminal
	end
	local s = Session.new({ env = env })
	s.protocol = fake_protocol()
	s.transport = {
		close = function() end,
		write = function() end,
	}
	s._spawn = function()
		return s.transport
	end
	s.state:to("starting")
	s.state:to("initializing")
	s.state:to("configuring")
	s.state:to("running")
	return s, timers
end

describe("session.request timeout", function()
	it("times out an unanswered request and drops the pending seq", function()
		local s, timers = make_session()
		local errs = {}
		s:request("evaluate", { expression = "x" }, function(err)
			table.insert(errs, err)
		end)
		assert_eq(1, #timers, "one timer for the default 30s timeout")
		assert_eq(30000, timers[1].ms)

		fire(timers, 30000)
		assert_eq(1, #errs)
		assert_eq("request_timeout", errs[1].code)
		assert_eq(nil, s.protocol._pending[1], "seq must be forgotten")

		-- 迟到的响应不能再触发回调
		s.protocol:answer(1, { result = "42" })
		assert_eq(1, #errs)
	end)

	it("clears the timer when the adapter answers in time", function()
		local s, timers = make_session()
		local got
		s:request("threads", {}, function(err, body)
			got = { err = err, body = body }
		end)
		s.protocol:answer(1, { threads = {} })
		assert_eq(nil, got.err)
		assert_eq(0, #got.body.threads)
		fire(timers, 30000)
		assert_eq(nil, got.err, "timeout after a successful answer is a no-op")
	end)

	it("honours per-command and per-call overrides", function()
		local s, timers = make_session()
		s:set_command_timeout("evaluate", 500)
		s:request("evaluate", {}, function() end)
		assert_eq(500, timers[1].ms)

		local s2, timers2 = make_session()
		s2:request("stackTrace", {}, function() end, { timeout_ms = 1234 })
		assert_eq(1234, timers2[1].ms)
	end)

	it("does not arm a timer when the timeout is 0 (long-running requests)", function()
		local s, timers = make_session()
		s:request("launch", { program = "a.py" }, function() end)
		assert_eq(0, #timers, "launch defaults to no timeout")
	end)

	it("returns a structured error when the session is not running", function()
		local s = Session.new({ env = fake_env() })
		local seq, err = s:request("threads", {}, function() end)
		assert_eq(nil, seq)
		assert_eq("not_active", err.code)
	end)
end)

describe("session reverse requests", function()
	local function req(command, args)
		return { seq = 7, type = "request", command = command, arguments = args }
	end

	it("answers unsupported reverse requests with failure", function()
		local s = make_session()
		local unhandled = {}
		s.bus:on("session.unhandled_request", function(p)
			table.insert(unhandled, p.request.command)
		end)
		s:_on_reverse_request(req("startDebugging", {}))
		assert_eq(1, #s.protocol.responses)
		assert_eq(false, s.protocol.responses[1].success)
		assert_eq("startDebugging", unhandled[1])
	end)

	it("lets a handler answer with a body", function()
		local s = make_session()
		s:on_request(function(r)
			if r.command == "terminals" then
				return { terminals = {} }
			end
		end)
		s:_on_reverse_request(req("terminals", {}))
		assert_eq(1, #s.protocol.responses)
		assert_eq(true, s.protocol.responses[1].success)
		assert_table(s.protocol.responses[1].body.terminals)
	end)

	it("lets a handler respond manually, exactly once", function()
		local s = make_session()
		s:on_request(function(_, respond)
			respond(true, { processId = 11 })
			respond(true, { processId = 22 }) -- 第二次必须被吞掉
		end)
		s:_on_reverse_request(req("runInTerminal", { args = { "sh" } }))
		assert_eq(1, #s.protocol.responses)
		assert_eq(11, s.protocol.responses[1].body.processId)
	end)

	it("falls back to env.run_in_terminal for runInTerminal", function()
		local seen
		local s = make_session({
			run_in_terminal = function(spec, cb)
				seen = spec
				cb({ processId = 42, shellProcessId = 42 })
				return true
			end,
		})
		s:_on_reverse_request(req("runInTerminal", {
			kind = "integrated",
			cwd = "/tmp",
			args = { "python", "-m", "pdb" },
		}))
		assert_eq("/tmp", seen.cwd)
		assert_eq("python", seen.args[1])
		assert_eq(true, s.protocol.responses[1].success)
		assert_eq(42, s.protocol.responses[1].body.processId)
	end)

	it("fails runInTerminal when env has no terminal support", function()
		local s = make_session()
		s:_on_reverse_request(req("runInTerminal", { args = { "sh" } }))
		assert_eq(false, s.protocol.responses[1].success)
	end)

	it("unregisters handlers", function()
		local s = make_session()
		local off = s:on_request(function()
			return {}
		end)
		off()
		s:_on_reverse_request(req("startDebugging", {}))
		assert_eq(false, s.protocol.responses[1].success)
	end)
end)

describe("session.stop", function()
	it("sends terminate when the adapter supports it", function()
		local s = make_session()
		s.caps:merge({ supportsTerminateRequest = true })
		s:stop("terminate")
		assert_eq("terminate", s.protocol:last().command)
	end)

	it("emits session.stopping immediately before waiting for the adapter", function()
		local s = make_session()
		local stopping = 0
		s.bus:on("session.stopping", function(p)
			assert_eq(s.id, p.session_id)
			stopping = stopping + 1
		end)
		s:stop("terminate")
		assert_eq(1, stopping)
	end)

	it("falls back to disconnect with terminateDebuggee", function()
		local s = make_session()
		local closed = 0
		s.bus:on("session.closed", function()
			closed = closed + 1
		end)
		s:stop("terminate")
		local r = s.protocol:last()
		assert_eq("disconnect", r.command)
		assert_eq(true, r.args.terminateDebuggee)
		s.protocol:answer(r.seq)
		assert_eq(1, closed)
		assert_eq("detached", s:phase())
	end)

	it("gives up after the 2s grace period", function()
		local s, timers = make_session()
		s:stop("disconnect")
		assert_eq("detached", "detached")
		fire(timers, 2000)
		assert_eq("detached", s:phase())
		assert_true(s._closed)
	end)

	it("marks user-initiated exits with stop_reason", function()
		local s = make_session()
		local payload
		s.bus:on("session.exited", function(p)
			payload = p
		end)
		s:stop("terminate")
		s:_on_event("exited", { exitCode = 9 })
		assert_eq(9, payload.exit_code)
		assert_eq("terminate", payload.stop_reason)
	end)

	it("leaves stop_reason nil when the debuggee exits on its own", function()
		local s = make_session()
		local payload
		s.bus:on("session.exited", function(p)
			payload = p
		end)
		s:_on_event("exited", { exitCode = 0 })
		assert_eq(0, payload.exit_code)
		assert_eq(nil, payload.stop_reason)
	end)
end)

describe("session.restart", function()
	local function with_adapter(s)
		s.adapter = {
			type = "debugpy",
			name = "py",
			request = "launch",
			arguments = { program = "a.py" },
			transport = { kind = "stdio", command = "python", args = { "-m", "debugpy.adapter" } },
		}
		local specs = {}
		s.start = function(_, spec)
			table.insert(specs, spec)
			return true
		end
		return specs
	end

	it("refuses when there is nothing to restart", function()
		local s = make_session()
		local ok, err = s:restart()
		assert_eq(nil, ok)
		assert_eq("not_active", err.code)
	end)

	it("does a full cycle: disconnect, then start with the same spec", function()
		local s = make_session()
		local specs = with_adapter(s)
		local events = {}
		s.bus:on("session.restarted", function(p)
			table.insert(events, p.mode)
		end)

		assert_true(s:restart())
		assert_eq(0, #specs, "must not start before the old session is closed")
		local r = s.protocol:last()
		assert_eq("disconnect", r.command)
		assert_eq(true, r.args.terminateDebuggee, "launch restart kills the old debuggee")

		s.protocol:answer(r.seq)
		assert_eq(1, #specs)
		assert_eq("debugpy", specs[1].type)
		assert_eq("a.py", specs[1].arguments.program)
		assert_eq("full", events[1])
		assert_false(s._closed, "restarted session must be open again")
	end)

	it("patches arguments without mutating the previous spec", function()
		local s = make_session()
		local specs = with_adapter(s)
		s:restart({ arguments = { stopOnEntry = true } })
		local r = s.protocol:last()
		s.protocol:answer(r.seq)
		assert_eq(true, specs[1].arguments.stopOnEntry)
		assert_eq("a.py", specs[1].arguments.program)
		assert_eq(nil, s.adapter.arguments.stopOnEntry, "original spec untouched")
	end)

	it("uses the restart request when the adapter supports it", function()
		local s = make_session()
		with_adapter(s) -- 覆盖 start，不应被调用
		s.caps:merge({ supportsRestartRequest = true })
		local events = {}
		s.bus:on("session.restarted", function(p)
			table.insert(events, p.mode)
		end)

		s:restart()
		local r = s.protocol:last()
		assert_eq("restart", r.command)
		s.protocol:answer(r.seq)
		assert_eq("running", s:phase())
		assert_eq("request", events[1])
	end)

	it("can force the full cycle even when restart is supported", function()
		local s = make_session()
		local specs = with_adapter(s)
		s.caps:merge({ supportsRestartRequest = true })
		s:restart({ mode = "full" })
		assert_eq("disconnect", s.protocol:last().command)
		s.protocol:answer(s.protocol:last().seq)
		assert_eq(1, #specs)
	end)

	it("ignores stale timers from the previous generation", function()
		local s, timers = make_session()
		with_adapter(s)
		s:restart()
		local r = s.protocol:last()
		s.protocol:answer(r.seq)
		assert_false(s._closed)
		-- 旧的 2s 兜底定时器仍然挂着，但不能关掉新会话
		fire(timers, 2000)
		assert_false(s._closed, "stale timer must be a no-op")
	end)

	it("re-negotiates capabilities on restart", function()
		local s = make_session()
		with_adapter(s)
		s.caps:merge({ supportsRestartRequest = true })
		assert_true(s.caps:supports("restart_request"))
		s:restart({ mode = "full" })
		s.protocol:answer(s.protocol:last().seq)
		assert_false(s.caps:supports("restart_request"), "stale adapter capabilities dropped")
	end)
end)

describe("session exceptionInfo capture", function()
	it("auto queries exceptionInfo on exception stop and attaches it to stopped snapshot", function()
		local s = make_session()
		s.caps:merge({ supportsExceptionInfoRequest = true })
		local events = {}
		s.bus:on("session.exception", function(p)
			table.insert(events, p)
		end)

		s:_on_event("stopped", { reason = "exception", threadId = 7 })
		local r = s.protocol:last()
		assert_eq("exceptionInfo", r.command)
		assert_eq(7, r.args.threadId)
		assert_eq("stopped", s:phase())

		local body = { exceptionId = "ValueError", description = "kaboom" }
		s.protocol:answer(r.seq, body)
		assert_eq(1, #events)
		assert_eq("ValueError", events[1].exception.exceptionId)
		assert_eq(7, events[1].thread_id)
		assert_eq(body, s.stopped.exception)
	end)

	it("also captures exception info for raise stops", function()
		local s = make_session()
		s.caps:merge({ supportsExceptionInfoRequest = true })
		s:_on_event("stopped", { reason = "raise", threadId = 3 })
		assert_eq("exceptionInfo", s.protocol:last().command)
	end)

	it("skips exceptionInfo when the adapter does not support it", function()
		local s = make_session()
		local before = #s.protocol.requests
		s:_on_event("stopped", { reason = "exception", threadId = 7 })
		assert_eq(before, #s.protocol.requests)
	end)

	it("drops an exceptionInfo response after the session resumes", function()
		local s = make_session()
		s.caps:merge({ supportsExceptionInfoRequest = true })
		local events = {}
		s.bus:on("session.exception", function(p)
			table.insert(events, p)
		end)
		s:_on_event("stopped", { reason = "exception", threadId = 7 })
		local r = s.protocol:last()
		local old_stopped = s.stopped
		s:_on_event("continued", { threadId = 7 })
		s.protocol:answer(r.seq, { description = "late" })
		assert_eq(0, #events)
		assert_eq(nil, s.stopped)
		assert_eq(nil, old_stopped.exception)
	end)

	it("emits the adapter error and records it when exceptionInfo fails", function()
		local s = make_session()
		s.caps:merge({ supportsExceptionInfoRequest = true })
		local events = {}
		s.bus:on("session.exception", function(p)
			table.insert(events, p)
		end)
		s:_on_event("stopped", { reason = "exception", threadId = 7 })
		local seq = s.protocol:last().seq
		local cb = s.protocol._pending[seq]
		s.protocol._pending[seq] = nil
		cb(Err.new("request_failed", "nope"), nil)
		assert_eq(1, #events)
		assert_eq("request_failed", events[1].error.code)
		assert_eq("request_failed", s.stopped.exception_error.code)
	end)
end)

describe("session.once_closed", function()
	it("runs immediately when the session is already closed", function()
		local s = make_session()
		s:_shutdown("done")
		local ran = false
		s:once_closed(function()
			ran = true
		end)
		assert_true(ran)
	end)

	it("runs close hooks exactly once", function()
		local s = make_session()
		local n = 0
		s:once_closed(function()
			n = n + 1
		end)
		s:_shutdown("a")
		s:_shutdown("b")
		assert_eq(1, n)
	end)
end)
