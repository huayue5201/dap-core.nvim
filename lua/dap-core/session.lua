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
local Sourcemap = require("dap-core.sourcemap")
local Transport = require("dap-core.transport")
local bus_mod = require("dap-core.bus")
local env_mod = require("dap-core.env")
local util = require("dap-core.util")

local M = {}

--- 只有这些状态允许发请求（DAP 的请求大多是状态相关的）
local REQUEST_STATES = { initializing = true, configuring = true, running = true, stopped = true }

--- 默认 per-command 超时（毫秒）。nil = 用 session 默认；0 = 永不超时。
--- launch / attach 不设超时：它们的响应可能一直挂到调试结束（规范并未禁止）。
local DEFAULT_TIMEOUTS = {
	initialize = 15000,
	launch = 0,
	attach = 0,
	configurationDone = 15000,
	disconnect = 3000,
	terminate = 5000,
}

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
		-- 注意：字段不能叫 threads，否则会遮住 Session:threads 方法
		threads_by_id = {},
		-- 最近一次 stopped 的语义快照（UI 只读；resumed 时清空）
		stopped = nil,
		_configure_hooks = {},
		_configured = false,
		_closed = false,
		-- 请求超时：adapter 不回时不让调用方永久 pending。0 = 不超时。
		request_timeout = opts.request_timeout == nil and 30000 or opts.request_timeout,
		timeouts = {}, -- per-command 覆盖（set_command_timeout）
		-- 反向请求（runInTerminal 等）的处理器；见 Session:on_request
		_request_handlers = {},
		-- 会话代际：重启后旧的 transport/定时器回调一律失效
		_gen = 0,
		_close_hooks = {},
		-- 进度事件（supportsProgressReporting）：只保留当前活跃项，end 即删
		progress = {},
		_caps_override = opts.caps,
	}, Session)
	self.state = State.new({
		on_transition = function(from, to, meta)
			bus:emit("session.state", { from = from, to = to, meta = meta })
		end,
	})
	return self
end

function Session:is_active()
	return self.protocol ~= nil and not self._closed and REQUEST_STATES[self.state:get()] == true
end

function Session:phase()
	return self.state:get()
end

---@param ms integer? n 毫秒；0 或 nil 关闭超时
function Session:set_request_timeout(ms)
	self.request_timeout = ms or 0
end

---@param command string
---@param ms integer? 0 = 该命令永不超时
function Session:set_command_timeout(command, ms)
	self.timeouts[command] = ms
end

--- 注册一个关闭钩子（只触发一次）。已经关闭时立即执行。
function Session:once_closed(fn)
	if self._closed then
		pcall(fn)
		return
	end
	table.insert(self._close_hooks, fn)
end

--- 路径映射（没配置时是空映射，两个方向都是恒等）。
function Session:_pathmap()
	if not self.path_map then
		self.path_map = Sourcemap.new(nil)
	end
	return self.path_map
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
---   type = "<adapterID>", name = "my-config",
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
	self.exited = nil
	self.exit_code = nil
	self._stop_reason = nil
	-- 远程调试：adapter 说远端路径、本地 buffer 用本地路径。翻译只发生在协议边界，
	-- store/snapshot 里永远是本地路径（否则 UI 找不到 buffer、断点对不上）。
	self.path_map = Sourcemap.from_config(spec.arguments, spec.path_mappings or self.path_mappings)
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
		-- 只有 env 真的能执行 runInTerminal 时才声明支持（对 adapter 撒谎只会让它等死）
		supportsRunInTerminalRequest = self.env.run_in_terminal ~= nil,
		supportsVariableType = true,
		supportsVariablePaging = true,
		supportsMemoryReferences = true,
		supportsProgressReporting = true,
	}
	for k, v in pairs(init_args) do
		merged[k] = v
	end

	self:request("initialize", merged, function(ierr, body)
		if ierr then
			self:_emit("session.error", { stage = "initialize", err = ierr })
			self:_shutdown("initialize_failed")
			return
		end
		-- InitializeResponse 的 body 就是 capabilities（部分实现会多包一层）
		self.caps:merge(body and (body.capabilities or body) or {})
		self:_emit("session.capabilities", { capabilities = self.caps:raw() })
		local verb = spec.request == "attach" and "attach" or "launch"
		self:request(verb, spec.arguments or {}, function(lerr, lbody)
			if lerr then
				self:_emit("session.error", { stage = verb, err = lerr })
				self:_shutdown(verb .. "_failed")
				return
			end
			self:_emit("session." .. verb .. "ed", { body = lbody })
		end)
	end)
	return self
end

function Session:_spawn(spec)
	-- 代际守卫：重启后旧 transport 的 on_data/on_exit 必须安静地失效，
	-- 否则旧进程退出会把新会话一起关掉。
	local gen = self._gen
	local function on_data(bytes)
		if self._gen ~= gen then
			return
		end
		if self.protocol then
			self.protocol:receive(bytes)
		end
	end
	local function on_exit(code, reason)
		if self._gen ~= gen then
			return
		end
		self:_shutdown(reason .. ":" .. tostring(code))
	end
	local function on_error(e)
		if self._gen ~= gen then
			return
		end
		self:_emit("session.error", { stage = "transport", err = e })
	end
	-- core 不认识具体的传输方式：名字 → 开放函数这张表在 transport.lua 里，
	-- 各 kind 自己决定 on_exit 的 reason（本地进程退出 vs 远端断开）。
	local t, terr = Transport.open(spec, {
		on_data = on_data,
		on_exit = function(code, reason)
			on_exit(code, reason)
		end,
		on_error = on_error,
	})
	if not t then
		return nil, terr
	end
	return t:start()
end

-- ── 请求 ────────────────────────────────────────────────────────────────────

--- 请求 + 超时策略。
--- 超时不属于 DAP 协议（adapter 完全可以不回），所以只在 client 侧兜底：
--- 到点后用 request_timeout 错误回调一次，并把 seq 从 pending 表里摘掉，
--- 迟到的响应于是被协议层直接丢弃，不会二次触发回调。
---@param command string
---@param args table?
---@param cb fun(err:table?, body:table?)?
---@param opts { timeout_ms:integer? }?  timeout_ms = 0 表示这次不超时
function Session:request(command, args, cb, opts)
	if not self.protocol then
		local e = Err.new("not_active", "session is not running")
		if cb then
			cb(e)
		end
		return nil, e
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

	local ms = opts and opts.timeout_ms or nil
	if ms == nil then
		ms = self.timeouts[command]
	end
	if ms == nil then
		ms = DEFAULT_TIMEOUTS[command]
	end
	if ms == nil then
		ms = self.request_timeout
	end

	local gen = self._gen
	local finished = false
	local cancel_timer = nil
	local function finish(err, body)
		if finished or self._gen ~= gen then
			return
		end
		finished = true
		if cancel_timer then
			cancel_timer()
			cancel_timer = nil
		end
		if cb then
			cb(err, body)
		end
	end

	local seq, rerr = self.protocol:request(command, args, finish)
	if not seq then
		return nil, rerr
	end
	if ms and ms > 0 then
		cancel_timer = self.env.set_timeout(function()
			if finished then
				return
			end
			finished = true
			self.protocol:forget(seq)
			local e = Err.new("request_timeout", "adapter did not answer in " .. ms .. "ms", {
				command = command,
				timeout_ms = ms,
			})
			self:_emit("session.error", { stage = "timeout", command = command, err = e })
			if cb then
				cb(e)
			end
		end, ms)
	end
	return seq
end

--- 所有会话事件都带 session_id：多会话时 UI/AI 靠它区分来源，
--- 而不用给 25 个 emit 点各加一次字段。
function Session:_emit(event, payload)
	payload = payload or {}
	payload.session_id = self.id
	self.bus:emit(event, payload)
end

--- 便捷包装（都属于协议层，不含 UI 语义）
function Session:threads(cb)
	return self:request("threads", {}, function(err, body)
		if body and body.threads then
			self.threads_by_id = {}
			for _, t in ipairs(body.threads) do
				self.threads_by_id[t.id] = t
			end
		end
		if cb then
			cb(err, body and body.threads)
		end
	end)
end

function Session:stack_trace(thread_id, cb)
	return self:request("stackTrace", { threadId = thread_id }, function(err, body)
		local frames = body and body.stackFrames
		if frames and not self:_pathmap():is_empty() then
			for _, f in ipairs(frames) do
				if type(f.source) == "table" then
					self:_pathmap():source_to_local(f.source)
				end
			end
		end
		cb(err, frames)
	end)
end

function Session:scopes(frame_id, cb)
	return self:request("scopes", { frameId = frame_id }, function(err, body)
		cb(err, body and body.scopes)
	end)
end

--- 变量分页：adapter 支持 paging 时，大集合不要一次全拉。
--- 兼容旧签名 variables(ref, cb)；新签名 variables(ref, { start, count, filter }, cb)
function Session:variables(reference, opts, cb)
	if type(opts) == "function" then
		cb, opts = opts, nil
	end
	opts = opts or {}
	local args = { variablesReference = reference }
	if opts.start then
		args.start = opts.start
	end
	if opts.count then
		args.count = opts.count
	end
	if opts.filter and opts.filter ~= "" then
		args.filter = opts.filter
	end
	return self:request("variables", args, function(err, body)
		if cb then
			cb(err, body and body.variables, body)
		end
	end)
end

--- 源码内容（按 sourceReference 从 adapter 取；没有 reference 时返回 source.path 让调用方自己读）
function Session:source(args, cb)
	return self:request("source", {
		source = self:_pathmap():source_to_remote(args.source),
		sourceReference = args.source_reference or args.sourceReference,
	}, cb)
end

--- 已加载模块列表（supportsModulesRequest）
function Session:modules(opts, cb)
	if type(opts) == "function" then
		cb, opts = opts, nil
	end
	opts = opts or {}
	return self:request("modules", { start = opts.start, count = opts.count }, cb)
end

--- 已加载源码列表（supportsLoadedSourcesRequest）
function Session:loaded_sources(cb)
	return self:request("loadedSources", {}, function(err, body)
		local sources = body and body.sources
		if sources and not self:_pathmap():is_empty() then
			for _, src in ipairs(sources) do
				self:_pathmap():source_to_local(src)
			end
		end
		if cb then
			cb(err, sources, body)
		end
	end)
end

--- 跳转目标（supportsGotoTargetsRequest）—— 只取数据，不跳
function Session:goto_targets(args, cb)
	return self:request("gotoTargets", {
		source = args.source,
		line = args.line,
		column = args.column,
	}, cb)
end

--- 补全（supportsCompletionsRequest）
function Session:completions(args, cb)
	return self:request("completions", {
		text = args.text,
		column = args.column,
		line = args.line,
		frameId = args.frame_id or args.frameId,
	}, cb)
end

--- 单步目标（supportsStepInTargetsRequest）：UI 用它做"step into 哪一个"的选择
function Session:step_in_targets(frame_id, cb)
	return self:request("stepInTargets", { frameId = frame_id }, function(err, body)
		if cb then
			cb(err, body and body.targets, body)
		end
	end)
end

--- 当前异常的详细信息（supportsExceptionInfoRequest）
function Session:exception_info(thread_id, cb)
	return self:request("exceptionInfo", { threadId = thread_id }, cb)
end

--- 反汇编（supportsDisassembleRequest）
function Session:disassemble(args, cb)
	-- DAP 要求 memoryReference + instructionCount 必填；这里兼容多种参数命名
	-- （视图层用 count/offset，调用方也可能直接给 instruction_count）
	return self:request("disassemble", {
		memoryReference = args.memory_reference or args.memoryReference,
		offset = args.offset,
		instructionOffset = args.instruction_offset or args.instructionOffset or args.offset,
		instructionCount = args.instruction_count or args.instructionCount or args.count,
		resolveSymbols = args.resolve_symbols or args.resolveSymbols,
	}, cb)
end

--- 读内存（supportsReadMemoryRequest）；返回已解码字节 + hex
--- base64 → 字节数组（DAP readMemory 的 data 字段）。
local B64_MAP = {}
do
	local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	for i = 1, #alphabet do
		B64_MAP[alphabet:sub(i, i)] = i - 1
	end
end

local function decode_base64(text)
	local out = {}
	local buf, bits = 0, 0
	for i = 1, #text do
		local ch = text:sub(i, i)
		local v = B64_MAP[ch]
		if v then
			buf = buf * 64 + v
			bits = bits + 6
			if bits >= 8 then
				bits = bits - 8
				local div = 2 ^ bits
				out[#out + 1] = math.floor(buf / div) % 256
				buf = buf % div
			end
		end
	end
	return out
end

function Session:read_memory(args, cb)
	return self:request("readMemory", {
		memoryReference = args.memory_reference or args.memoryReference,
		offset = args.offset,
		count = args.count,
	}, function(err, body)
		if err or not body then
			return cb and cb(err)
		end
		local raw = body.data or ""
		local bytes
		if raw:match("^%s*0[xX]") then
			-- 有些 adapter 直接给 hex 文本而不是 base64（规范要求 base64，这里两边都认）
			bytes = {}
			local h = raw:gsub("0[xX]", ""):gsub("[^%x]", "")
			for i = 1, #h, 2 do
				bytes[#bytes + 1] = tonumber(h:sub(i, i + 1), 16)
			end
		else
			bytes = decode_base64(raw)
		end
		local hex = {}
		for _, b in ipairs(bytes) do
			hex[#hex + 1] = string.format("%02x", b)
		end
		if cb then
			cb(nil, body, {
				address = body.address,
				bytes = bytes,
				hex = table.concat(hex),
				unreadable_bytes = body.unreadableBytes,
			})
		end
	end)
end

--- 写内存（supportsWriteMemoryRequest）。data 是 base64 编码的字节串。
function Session:write_memory(args, cb)
	return self:request("writeMemory", {
		memoryReference = args.memory_reference or args.memoryReference,
		offset = args.offset,
		data = args.data,
		allowPartial = args.allow_partial or args.allowPartial,
	}, cb)
end

--- 跳到某个跳转目标（goto 请求；targetId 来自 goto_targets / gotoTargets）
function Session:goto_request(args, cb)
	return self:request("goto", {
		threadId = args.thread_id or args.threadId,
		targetId = args.target_id or args.targetId,
	}, cb)
end

--- 将 adapter 给出的 locationReference 解析成源码位置（supportsLocationsRequest）
function Session:locations(args, cb)
	if type(args) == "number" then
		args = { location_reference = args }
	end
	args = args or {}
	return self:request("locations", {
		locationReference = args.location_reference or args.locationReference,
	}, function(err, body)
		if err or not body then
			if cb then
				cb(err, body)
			end
			return
		end
		if type(body.source) == "table" and not self:_pathmap():is_empty() then
			self:_pathmap():source_to_local(body.source)
		end
		if cb then
			cb(nil, body)
		end
	end)
end

--- 某行的可用断点位置（supportsBreakpointLocationsRequest）
function Session:breakpoint_locations(args, cb)
	return self:request("breakpointLocations", {
		source = args.source,
		line = args.line,
		column = args.column,
		endLine = args.end_line or args.endLine,
		endColumn = args.end_column or args.endColumn,
	}, function(err, body)
		if cb then
			cb(err, body and body.breakpoints, body)
		end
	end)
end

--- 修改变量（需要 supportsSetVariable）。成功后 adapter 可能返回新值。
function Session:set_variable(args, cb)
	return self:request("setVariable", {
		variablesReference = args.variables_reference or args.variablesReference,
		name = args.name,
		value = args.value,
	}, cb)
end

--- 求值并赋值（需要 supportsSetExpression）。
function Session:set_expression(args, cb)
	return self:request("setExpression", {
		expression = args.expression,
		value = args.value,
		frameId = args.frame_id or args.frameId,
	}, cb)
end

function Session:evaluate(expression, frame_id, context, cb)
	local ctx = context or "repl"
	-- 有些 adapter 的 repl 上下文是命令模式（codelldb 要求表达式以 ? 开头），
	-- 由描述符声明 repl_context 换一个等价上下文（如 watch）
	if ctx == "repl" and self.adapter and self.adapter.repl_context then
		ctx = self.adapter.repl_context
	end
	return self:request("evaluate", {
		expression = expression,
		frameId = frame_id,
		context = ctx,
	}, cb)
end

function Session:continue(thread_id, cb)
	self.state:to("running")
	return self:request("continue", { threadId = thread_id }, cb)
end

function Session:step(kind, thread_id, cb, opts)
	self.state:to("running")
	local args = { threadId = thread_id }
	if type(opts) == "table" and opts.target_id ~= nil then
		args.targetId = opts.target_id
	end
	return self:request(kind, args, cb)
end

--- 数据断点：问 adapter "这个变量能不能设数据断点"（supportsDataBreakpoints）。
--- 返回 { dataId, description, accessTypes, canPersist }
function Session:data_breakpoint_info(args, cb)
	return self:request("dataBreakpointInfo", {
		variablesReference = args.variables_reference or args.variablesReference,
		name = args.name,
		frameId = args.frame_id or args.frameId,
	}, cb)
end

function Session:pause(thread_id, cb)
	return self:request("pause", { threadId = thread_id }, cb)
end

function Session:set_exception_breakpoints(filters, cb)
	return self:request("setExceptionBreakpoints", { filters = filters or {} }, cb)
end

-- ── 事件 ────────────────────────────────────────────────────────────────────

local EVENT_HANDLERS = {}

EVENT_HANDLERS.initialized = function(self)
	if not self.state:is("initializing") then
		return
	end
	self.state:to("configuring")
	self:_run_configure_hooks(1)
end

local function is_exception_reason(reason)
	return reason == "exception" or reason == "raise"
end

--- 异常停住后自动查询 exceptionInfo，并挂到当前 stopped 快照上。
--- 用 _gen 和 stopped 对象双重校验：继续运行/重启后迟到的响应必须丢弃。
function Session:_capture_exception_info(stopped)
	if self.stopped ~= stopped or not stopped.thread_id or not self.caps:supports("exception_info") then
		return
	end
	local gen = self._gen
	self:exception_info(stopped.thread_id, function(err, body)
		if gen ~= self._gen or self.stopped ~= stopped then
			return
		end
		if err then
			stopped.exception_error = err
			self:_emit("session.exception", { thread_id = stopped.thread_id, error = err })
			return
		end
		stopped.exception = body
		self:_emit("session.exception", { thread_id = stopped.thread_id, exception = body })
	end)
end

EVENT_HANDLERS.stopped = function(self, body)
	if self.state:is("running") or self.state:is("configuring") then
		self.state:to("stopped", { reason = body.reason })
	end
	local stopped = {
		reason = body.reason,
		description = body.description,
		thread_id = body.threadId,
		all_threads_stopped = body.allThreadsStopped,
		hit_breakpoint_ids = body.hitBreakpointIds,
	}
	self.stopped = stopped
	self:_emit("session.stopped", {
		reason = body.reason,
		description = body.description,
		thread_id = body.threadId,
		all_threads_stopped = body.allThreadsStopped,
		hit_breakpoint_ids = body.hitBreakpointIds,
	})
	if is_exception_reason(body.reason) then
		self:_capture_exception_info(stopped)
	end
end

EVENT_HANDLERS.continued = function(self, body)
	self.stopped = nil
	if self.state:is("stopped") then
		self.state:to("running", { reason = body.reason })
	end
	self:_emit("session.continued", { thread_id = body.threadId, all_threads = body.allThreadsContinued })
end

EVENT_HANDLERS.exited = function(self, body)
	self.exited = true
	self.exit_code = body.exitCode
	self:_emit("session.exited", {
		exit_code = body.exitCode,
		-- 非 nil 表示是我们主动结束（stop/terminate/restart/disconnect），
		-- adapter 杀进程常报 signal 9 / 非零退出码，UI 不应把它当异常提示。
		stop_reason = self._stop_reason,
	})
end

EVENT_HANDLERS.terminated = function(self, body)
	self:_emit("session.terminated", { restart = body.restart })
	if not self.state:is("terminated") then
		self.state:to("terminating", { reason = "terminated" })
		self.state:to("terminated")
	end
	-- 调试目标已经结束：有些 adapter（如 lldb-dap）发完 terminated 就一直挂着等
	-- disconnect，不主动收尾的话会话会卡在 terminated 状态，snapshot 里越积越多。
	if not body.restart then
		-- 正在 restart 的话，这次关闭属于"同一会话换 adapter 进程"，
		-- 不能标成 terminated：登记表和断点投递都要保留（restart 的 boot 会复用）
		self:_shutdown(self._restarting and "restart" or "terminated")
	end
end

EVENT_HANDLERS.breakpoint = function(self, body)
	-- adapter 报的可能是远端路径；store 只认本地路径，所以在这里翻译一次
	if type(body.breakpoint) == "table" and type(body.breakpoint.source) == "table" then
		self:_pathmap():source_to_local(body.breakpoint.source)
	end
	self:_emit("session.breakpoint", {
		reason = body.reason,
		breakpoint = body.breakpoint,
	})
end

EVENT_HANDLERS.capabilities = function(self, body)
	self.caps:merge(body.capabilities)
	self:_emit("session.capabilities", { capabilities = self.caps:raw() })
end

EVENT_HANDLERS.thread = function(self, body)
	if body.reason == "started" then
		self.threads_by_id[body.threadId] = { id = body.threadId, name = "Unknown" }
	elseif body.reason == "exited" then
		self.threads_by_id[body.threadId] = nil
	end
	self:_emit("session.thread", { reason = body.reason, thread_id = body.threadId })
end

EVENT_HANDLERS.output = function(self, body)
	-- category 决定"这条输出该去哪"（stdout/stderr/telemetry/console），
	-- core 只标注不筛选：UI 想分流就按 category 分桶
	self:_emit("session.output", {
		category = body.category or "console",
		output = body.output,
		group = body.group,
		source = body.source,
		line = body.line,
	})
end

local function update_progress(self, body)
	local id = body.progressId
	if not id then
		return nil
	end
	local entry = self.progress[id] or { progress_id = id }
	entry.title = body.title or entry.title
	entry.message = body.message or entry.message
	entry.percentage = body.percentage or entry.percentage
	self.progress[id] = entry
	return entry
end

EVENT_HANDLERS.progressStart = function(self, body)
	local entry = update_progress(self, body)
	if entry then
		self:_emit("session.progress", {
			kind = "start",
			progress_id = entry.progress_id,
			title = entry.title,
			message = entry.message,
			percentage = entry.percentage,
		})
	end
end

EVENT_HANDLERS.progressUpdate = function(self, body)
	local entry = update_progress(self, body)
	if entry then
		self:_emit("session.progress", {
			kind = "update",
			progress_id = entry.progress_id,
			title = entry.title,
			message = entry.message,
			percentage = entry.percentage,
		})
	end
end

EVENT_HANDLERS.progressEnd = function(self, body)
	local id = body.progressId
	if not id then
		return
	end
	local entry = self.progress[id]
	self.progress[id] = nil
	self:_emit("session.progress", {
		kind = "end",
		progress_id = id,
		title = entry and entry.title or body.title,
		message = entry and entry.message or body.message,
		percentage = entry and entry.percentage or body.percentage,
	})
end

function Session:_on_event(event, body)
	body = body or {}
	self:_emit("session.event", { event = event, body = body })
	self:_emit("session.event." .. event, body)
	local handler = EVENT_HANDLERS[event]
	if handler then
		handler(self, body)
	end
end

function M.handled_events()
	local out = {}
	for event in pairs(EVENT_HANDLERS) do
		table.insert(out, event)
	end
	table.sort(out)
	return out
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
		self:_emit("session.error", { stage = "configure", err = err })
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
			self:_emit("session.running", {})
		end
	end
	if self.caps:supports("configuration_done") then
		self:request("configurationDone", nil, function(err)
			if err then
				self:_emit("session.error", { stage = "configurationDone", err = err })
			end
			done()
		end)
	else
		done()
	end
end

--- 注册反向请求处理器（runInTerminal / startDebugging / terminals ...）。
---
--- handler(req, respond) 的返回值决定语义：
---   * true              → 我已经调用过 respond()，别再管
---   * table             → 作为 body 自动回成功
---   * nil/false         → 不处理，交给下一个 handler / 默认逻辑
--- 返回一个注销函数。
function Session:on_request(fn)
	table.insert(self._request_handlers, fn)
	return function()
		for i, h in ipairs(self._request_handlers) do
			if h == fn then
				table.remove(self._request_handlers, i)
				return
			end
		end
	end
end

--- adapter 反向请求的统一出口。
--- core 不做终端，但必须能**正确回答**：不回答会让 adapter 永远等下去。
--- 优先级：注册的 handler → env.run_in_terminal（有就支持 runInTerminal）→ 明确失败。
function Session:_on_reverse_request(req)
	if not self.protocol then
		return
	end
	local gen = self._gen
	local responded = false
	local function respond(success, body)
		if responded or self._gen ~= gen or not self.protocol then
			return
		end
		responded = true
		self.protocol:respond(req, success, body)
	end

	self:_emit("session.reverse_request", { request = req, respond = respond })

	for _, h in ipairs(self._request_handlers) do
		local ok, res = pcall(h, req, respond)
		if not ok then
			self:_emit("session.error", { stage = "reverse_request", err = res })
		elseif responded then
			return
		elseif res == true then
			return
		elseif type(res) == "table" then
			respond(true, res)
			return
		end
	end

	if req.command == "runInTerminal" and self.env.run_in_terminal then
		local args = req.arguments or {}
		local ok, res = pcall(self.env.run_in_terminal, {
			kind = args.kind,
			cwd = args.cwd,
			args = args.args,
			env = args.env,
			title = args.title,
		}, function(body)
			self.env.schedule(function()
				respond(true, body or {})
			end)
		end)
		if not ok then
			self:_emit("session.error", { stage = "run_in_terminal", err = res })
			respond(false)
		elseif res == false then
			-- 实现方明确表示没能启动进程：必须立刻回失败，否则 adapter 会一直等它的
			-- runInTerminal 响应超时（codelldb 默认 10s，表现为启动极慢）。
			self:_emit("session.error", {
				stage = "run_in_terminal",
				err = "run_in_terminal failed: " .. tostring(args.args and args.args[1] or "<empty>"),
			})
			respond(false)
		end
		return
	end

	-- 未实现的反向请求：明确回失败，让 adapter 走它的降级路径。
	self:_emit("session.unhandled_request", { request = req })
	respond(false)
end

-- ── 关闭 ────────────────────────────────────────────────────────────────────

function Session:_shutdown(reason, opts)
	if self._closed then
		return
	end
	self._closed = true
	if self.protocol then
		self.protocol:close(reason)
	end
	if self.transport then
		if opts and opts.force and type(self.transport.force_close) == "function" then
			self.transport:force_close()
		else
			self.transport:close()
		end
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
	self:_emit("session.closed", { reason = reason })
	local hooks = self._close_hooks
	self._close_hooks = {}
	for _, fn in ipairs(hooks) do
		local ok, err = pcall(fn)
		if not ok then
			self:_emit("session.error", { stage = "close_hook", err = err })
		end
	end
end

--- 立即强制关闭会话（不做 DAP 往返）。用于 nvim 退出 / 插件重建等不能等待的场景：
--- 关闭协议后强制杀死 adapter 进程组，避免留下孤儿进程。
---@param reason string?
function Session:abort(reason)
	self._stop_reason = reason or "aborted"
	self:_shutdown(reason or "aborted", { force = true })
end

--- 主动停止：先尝试 DAP disconnect/terminate（让 adapter 有机会清理），再关闭传输。
---@param reason string? "terminate"|"disconnect"|"restart"|...
---@param opts { terminate_debuggee:boolean?, restart:boolean?, on_closed:fun()? }?
function Session:stop(reason, opts)
	opts = opts or {}
	self._stop_reason = reason or "client_disconnect"
	-- 用户已表达停止意图：UI/运行时状态立即清，不等 adapter 往返或 2 秒超时。
	self:_emit("session.stopping", { reason = reason or "client_disconnect" })
	if opts.on_closed then
		self:once_closed(opts.on_closed)
	end
	local gen = self._gen
	local function finish()
		if self._gen ~= gen then
			return
		end
		self:_shutdown(reason or "client_disconnect")
	end
	if not self.protocol or self._closed then
		finish()
		return
	end
	if self.state:is("terminating") or self.state:is("terminated") then
		finish()
		return
	end
	-- DAP: terminateDebuggee 缺省为 true（用户点了"停止调试"通常希望进程一起死）
	local args = {
		terminateDebuggee = opts.terminate_debuggee ~= nil and opts.terminate_debuggee or reason == "terminate",
	}

	if self.caps:supports("terminate_request") and reason == "terminate" and not opts.restart then
		if self.caps:supports("suspend_debuggee") then
			args = { restart = false }
		else
			args = {}
		end
		self.protocol:request("terminate", args, finish)
	else
		if opts.restart then
			args.restart = true
		end
		self.protocol:request("disconnect", args, finish)
	end
	-- adapter 不响应也不至于卡死
	self.env.set_timeout(finish, 2000)
end

--- 回到"可以重新 start"的干净状态。
--- 只清会话级状态，不动 adapter spec / 断点（断点在 store 里，属于跨会话事实）。
function Session:_reset()
	self._gen = self._gen + 1
	self._closed = false
	self._restarting = false
	self._stop_reason = nil
	self.protocol = nil
	self.transport = nil
	self.threads_by_id = {}
	self.stopped = nil
	self._configured = false
	self._close_hooks = {}
	if self._caps_override then
		self.caps = self._caps_override
		if self.caps.reset then
			self.caps:reset()
		end
	else
		self.caps:reset()
	end
end

--- 重启。
---@param opts { arguments:table?, mode:string? }?  mode = "request" 时只在 adapter 支持 restart 请求并且会话活着时原地重启；默认整轮重启（断开 + 用同一 spec 重新 spawn）。
---@param cb fun(err:table?, body:table?)?
function Session:restart(opts, cb)
	opts = opts or {}
	local prev = self.adapter
	if not prev then
		local e = Err.new("not_active", "no previous session to restart")
		if cb then
			cb(e)
		end
		return nil, e
	end

	local arguments = opts.arguments or prev.arguments
	-- 1) 原地重启：debuggee 不换进程，断点在 adapter 侧保留。
	if opts.mode ~= "full" and self:is_active() and self.caps:supports("restart_request") then
		self:_emit("session.stopping", { reason = "restart" })
		return self:request("restart", arguments, function(err, body)
			if not err then
				self.state:to("running")
				self:_emit("session.restarted", { mode = "request" })
			end
			if cb then
				cb(err, body)
			end
		end)
	end

	-- 2) 整轮重启：断开旧 adapter，再用同一 spec 启动。
	local spec = util.copy(prev)
	if opts.arguments then
		spec.arguments = util.merge(prev.arguments or {}, opts.arguments)
	end

	local function boot()
		if not self._closed then
			self:_shutdown("restart")
		end
		self:_reset()
		local ok, err = self:start(spec)
		if not ok then
			if cb then
				cb(err)
			end
			return
		end
		self:_emit("session.restarted", { mode = "full", spec = spec })
		if cb then
			cb(nil, { restarted = true })
		end
	end

	if self._closed or not self.protocol or self.state:is("detached") then
		boot()
		return true
	end

	self._restarting = true
	self:once_closed(boot)
	self:stop("restart", {
		-- launch 的 restart 意味着旧 debuggee 该死；attach 只是重新连
		terminate_debuggee = prev.request ~= "attach",
	})
	return true
end

M.Session = Session

return M
