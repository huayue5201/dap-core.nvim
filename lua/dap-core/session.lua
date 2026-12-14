-- dap-core/session.lua
-- 会话 = 传输 + 协议 + 显式状态机 + 请求门禁。
--
-- 与 nvim-dap 的差别：
--   * 状态由 state.lua 的转移表决定，不存在"若干个布尔字段各行其是"；
--   * 请求受状态门禁约束，非法时立刻返回结构化错误，而不是静默发出；
--   * core 不打开窗口、不跳光标、不弹输入框；所有"用户可见"的行为都以事件形式外发。

local Err = require("dap-core.error")
local Caps = require("dap-core.capabilities")
local State = require("dap-core.state")
local Protocol = require("dap-core.protocol")
local Transport = require("dap-core.transport")
local bus_mod = require("dap-core.bus")
local env_mod = require("dap-core.env")
local util = require("dap-core.util")

local M = {}

--- 只有这些状态允许发请求（DAP 的请求大多是状态相关的）
local REQUEST_STATES = { initializing = true, configuring = true, running = true, stopped = true }

local Session = {}
Session.__index = Session

---@param opts { bus:table?, env:table?, caps:table? }
function M.new(opts)
	opts = opts or {}
	local bus = opts.bus or bus_mod.new()
	local env = opts.env or env_mod.get()
	local self = setmetatable({
		-- 会话标识：UI/AI 用它做多会话路由（当前同一时间只有一个活跃会话，但 id 已就位）
		id = opts.id or util.uid("session"),
		bus = bus,
		env = env,
		caps = opts.caps or Caps.new(nil),
		protocol = nil,
		transport = nil,
		adapter = nil,
		threads = {},
		-- 最近一次 stopped 的语义快照（UI 只读；resumed 时清空）
		stopped = nil,
		_configure_hooks = {},
		_configured = false,
		_closed = false,
	}, Session)
	self.state = State.new({
		on_transition = function(from, to, meta)
			bus:emit("session.state", { from = from, to = to, meta = meta })
		end,
	})
	return self
end

function Session:is_active()
	return self.protocol ~= nil
		and not self._closed
		and REQUEST_STATES[self.state:get()] == true
end

function Session:phase()
	return self.state:get()
end

--- 是否已经可以下发断点。initializing 阶段 adapter 还没准备好，
--- 此时发 setBreakpoints 会被某些 adapter 直接拒绝。
function Session:accepts_breakpoints()
	return self:is_active() and self.state:get() ~= "initializing"
end

--- 注册"配置阶段"钩子：`initialized` 事件之后、`configurationDone` 之前依次执行。
--- 断点同步就挂在这里，从而不需要和 adapter 抢时序。
function Session:on_configure(fn, priority)
	table.insert(self._configure_hooks, { fn = fn, priority = priority or 50 })
	table.sort(self._configure_hooks, function(a, b)
		return a.priority < b.priority
	end)
end

-- ── 启动 ────────────────────────────────────────────────────────────────────

---@param spec table
--- {
---   type = "debugpy", name = "py",
---   request = "launch"|"attach",
---   arguments = {...},
---   transport = { kind = "stdio", command = ..., args = {...}, cwd = ..., env = ... }
---             | { kind = "tcp", host = ..., port = ... },
---   initialize = { ... }  -- 可覆盖默认 initialize arguments
--- }
function Session:start(spec)
	if not self.state:is("detached") then
		return nil, Err.new("already_started", "session already started", { phase = self.state:get() })
	end
	if type(spec) ~= "table" or type(spec.transport) ~= "table" then
		return nil, Err.new("invalid_spec", "spec.transport is required")
	end
	self.adapter = spec
	local ok, err = self.state:to("starting")
	if not ok then
		return nil, err
	end

	local sp_ok, handle, terr = pcall(self._spawn, self, spec.transport)
	if not sp_ok then
		handle, terr = nil, Err.new("transport_failed", tostring(handle))
	end
	if not handle then
		self.state:to("detached", { reason = "spawn_failed" })
		return nil, terr
	end
	self.transport = handle

	self.protocol = Protocol.new({
		write = function(bytes)
			handle:write(bytes)
		end,
		on_event = function(event, body)
			self:_on_event(event, body)
		end,
		on_request = function(req)
			self:_on_reverse_request(req)
		end,
	})

	self.state:assert("initializing")
	local init_args = spec.initialize or {}
	local merged = {
		clientID = "dap-core",
		clientName = "dap-core.nvim",
		adapterID = spec.type,
		locale = "en-us",
		linesStartAt1 = true,
		columnsStartAt1 = true,
		pathFormat = "path",
		supportsRunInTerminalRequest = false,
		supportsVariableType = true,
		supportsVariablePaging = true,
		supportsMemoryReferences = true,
		supportsProgressReporting = true,
	}
	for k, v in pairs(init_args) do
		merged[k] = v
	end

	self.protocol:request("initialize", merged, function(ierr, body)
		if ierr then
			self.bus:emit("session.error", { stage = "initialize", err = ierr })
			self:_shutdown("initialize_failed")
			return
		end
		-- InitializeResponse 的 body 就是 capabilities（部分实现会多包一层）
		self.caps:merge(body and (body.capabilities or body) or {})
		self.bus:emit("session.capabilities", { capabilities = self.caps:raw() })
		local verb = spec.request == "attach" and "attach" or "launch"
		self.protocol:request(verb, spec.arguments or {}, function(lerr, lbody)
			if lerr then
				self.bus:emit("session.error", { stage = verb, err = lerr })
				self:_shutdown(verb .. "_failed")
				return
			end
			self.bus:emit("session." .. verb .. "ed", { body = lbody })
		end)
	end)
	return self
end

function Session:_spawn(spec)
	if spec.kind == "tcp" then
		local t = Transport.tcp(spec.host or "127.0.0.1", spec.port, {
			on_data = function(bytes)
				if self.protocol then
					self.protocol:receive(bytes)
				end
			end,
			on_exit = function(code)
				self:_shutdown("remote_closed:" .. tostring(code))
			end,
			on_error = function(e)
				self.bus:emit("session.error", { stage = "transport", err = e })
			end,
		})
		return t:start()
	end
	if spec.kind ~= "stdio" then
		return nil, Err.new("invalid_spec", "transport.kind must be stdio|tcp")
	end
	local t = Transport.stdio(spec.command, spec.args, {
		cwd = spec.cwd,
		env = spec.env,
		on_data = function(bytes)
			if self.protocol then
				self.protocol:receive(bytes)
			end
		end,
		on_exit = function(code)
			self:_shutdown("adapter_exited:" .. tostring(code))
		end,
		on_error = function(e)
			self.bus:emit("session.error", { stage = "transport", err = e })
		end,
	})
	return t:start()
end

-- ── 请求 ────────────────────────────────────────────────────────────────────

---@param command string
---@param args table?
---@param cb fun(err:table?, body:table?)?
function Session:request(command, args, cb)
	if not self.protocol then
		if cb then
			cb(Err.new("not_active", "session is not running"))
		end
		return nil, Err.new("not_active", "session is not running")
	end
	if not REQUEST_STATES[self.state:get()] then
		local e = Err.new("illegal_request", "request not allowed in phase " .. self.state:get(), {
			command = command,
			phase = self.state:get(),
		})
		if cb then
			cb(e)
		end
		return nil, e
	end
	return self.protocol:request(command, args, cb)
end

--- 便捷包装（都属于协议层，不含 UI 语义）
function Session:threads(cb)
	return self:request("threads", {}, function(err, body)
		if body and body.threads then
			self.threads = {}
			for _, t in ipairs(body.threads) do
				self.threads[t.id] = t
			end
		end
		if cb then
			cb(err, body and body.threads)
		end
	end)
end

function Session:stack_trace(thread_id, cb)
	return self:request("stackTrace", { threadId = thread_id }, function(err, body)
		cb(err, body and body.stackFrames)
	end)
end

function Session:scopes(frame_id, cb)
	return self:request("scopes", { frameId = frame_id }, function(err, body)
		cb(err, body and body.scopes)
	end)
end

function Session:variables(reference, cb)
	return self:request("variables", { variablesReference = reference }, function(err, body)
		cb(err, body and body.variables)
	end)
end

function Session:evaluate(expression, frame_id, context, cb)
	return self:request("evaluate", {
		expression = expression,
		frameId = frame_id,
		context = context or "repl",
	}, cb)
end

function Session:continue(thread_id, cb)
	self.state:to("running")
	return self:request("continue", { threadId = thread_id }, cb)
end

function Session:step(kind, thread_id, cb)
	self.state:to("running")
	return self:request(kind, { threadId = thread_id }, cb)
end

function Session:pause(thread_id, cb)
	return self:request("pause", { threadId = thread_id }, cb)
end

function Session:set_exception_breakpoints(filters, cb)
	return self:request("setExceptionBreakpoints", { filters = filters or {} }, cb)
end

-- ── 事件 ────────────────────────────────────────────────────────────────────

function Session:_on_event(event, body)
	self.bus:emit("session.event", { event = event, body = body })
	self.bus:emit("session.event." .. event, body)

	if event == "initialized" then
		if not self.state:is("initializing") then
			return
		end
		self.state:to("configuring")
		self:_run_configure_hooks(1)

	elseif event == "stopped" then
		if self.state:is("running") or self.state:is("configuring") then
			self.state:to("stopped", { reason = body.reason })
		end
		self.stopped = {
			reason = body.reason,
			description = body.description,
			thread_id = body.threadId,
			all_threads_stopped = body.allThreadsStopped,
			hit_breakpoint_ids = body.hitBreakpointIds,
		}
		self.bus:emit("session.stopped", {
			reason = body.reason,
			description = body.description,
			thread_id = body.threadId,
			all_threads_stopped = body.allThreadsStopped,
			hit_breakpoint_ids = body.hitBreakpointIds,
		})

	elseif event == "continued" then
		self.stopped = nil
		if self.state:is("stopped") then
			self.state:to("running", { reason = body.reason })
		end
		self.bus:emit("session.continued", { thread_id = body.threadId, all_threads = body.allThreadsContinued })

	elseif event == "exited" then
		self.bus:emit("session.exited", { exit_code = body.exitCode })

	elseif event == "terminated" then
		self.bus:emit("session.terminated", { restart = body.restart })
		if not self.state:is("terminated") then
			self.state:to("terminating", { reason = "terminated" })
			self.state:to("terminated")
		end

	elseif event == "breakpoint" then
		self.bus:emit("session.breakpoint", {
			reason = body.reason,
			breakpoint = body.breakpoint,
		})

	elseif event == "capabilities" then
		self.caps:merge(body.capabilities)
		self.bus:emit("session.capabilities", { capabilities = self.caps:raw() })

	elseif event == "thread" then
		if body.reason == "started" then
			self.threads[body.threadId] = { id = body.threadId, name = "Unknown" }
		elseif body.reason == "exited" then
			self.threads[body.threadId] = nil
		end
		self.bus:emit("session.thread", { reason = body.reason, thread_id = body.threadId })

	elseif event == "output" then
		self.bus:emit("session.output", {
			category = body.category,
			output = body.output,
			source = body.source,
			line = body.line,
		})
	end
end

function Session:_run_configure_hooks(index)
	local hook = self._configure_hooks[index]
	if not hook then
		self:_finish_configure()
		return
	end
	local called = false
	local function next_hook()
		if called then
			return
		end
		called = true
		self:_run_configure_hooks(index + 1)
	end
	local ok, err = pcall(hook.fn, next_hook)
	if not ok then
		self.bus:emit("session.error", { stage = "configure", err = err })
		next_hook()
	end
end

function Session:_finish_configure()
	if self._configured then
		return
	end
	self._configured = true
	local function done()
		if self.state:is("configuring") then
			self.state:to("running", { reason = "configured" })
			self.bus:emit("session.running", {})
		end
	end
	if self.caps:supports("configuration_done") then
		self.protocol:request("configurationDone", nil, function(err)
			if err then
				self.bus:emit("session.error", { stage = "configurationDone", err = err })
			end
			done()
		end)
	else
		done()
	end
end

--- adapter 反向请求（runInTerminal / startDebugging 等）。core 只发事件，不实现终端。
function Session:_on_reverse_request(req)
	self.bus:emit("session.reverse_request", { request = req })
	if req.command ~= "runInTerminal" then
		if self.protocol then
			self.protocol:respond(req, false)
		end
	end
end

-- ── 关闭 ────────────────────────────────────────────────────────────────────

function Session:_shutdown(reason)
	if self._closed then
		return
	end
	self._closed = true
	if self.protocol then
		self.protocol:close(reason)
	end
	if self.transport then
		self.transport:close()
	end
	if not self.state:is("detached") then
		if self.state:is("terminated") then
			self.state:to("detached", { reason = reason })
		elseif self.state:can("terminating") then
			self.state:to("terminating", { reason = reason })
			self.state:to("detached", { reason = reason })
		else
			self.state:to("detached", { reason = reason })
		end
	end
	self.bus:emit("session.closed", { reason = reason })
end

--- 主动停止：先尝试 DAP disconnect（让 adapter 有机会清理），再关闭传输。
function Session:stop(reason)
	if not self.protocol or self._closed then
		return
	end
	local finish = function()
		self:_shutdown(reason or "client_disconnect")
	end
	if self.state:is("terminating") or self.state:is("terminated") then
		finish()
		return
	end
	if self.caps:supports("terminate_request") and reason == "terminate" then
		self.protocol:request("terminate", {}, finish)
	else
		self.protocol:request("disconnect", { terminateDebuggee = reason == "terminate" }, finish)
	end
	-- adapter 不响应也不至于卡死
	self.env.set_timeout(finish, 2000)
end

return M
