-- dap-core/transport.lua
-- 字节流传输。只负责"收发原始字节"，不认识 DAP 协议。
--
-- 为什么不用 vim.fn.jobstart：它的 on_stdout 按行切分并去掉行尾，对 DAP 的
-- "Content-Length 头 + JSON 体" 这种二进制安全的帧格式是有损的（body 里可能有
-- 换行，header 是 \r\n）。用 uv 的 pipe 直接拿原始字节，协议层才不需要猜。

local Err = require("dap-core.error")

local M = {}

local uv = nil
local function get_uv()
	if uv == nil then
		uv = vim and (vim.uv or vim.loop) or false
	end
	if not uv then
		error(Err.new("no_uv", "libuv is not available in this host"), 2)
	end
	return uv
end

local function close_stream(stream)
	if stream and not stream:is_closing() then
		pcall(function()
			stream:close()
		end)
	end
end

local function close_handle(handle)
	if handle and not handle:is_closing() then
		pcall(function()
			handle:close()
		end)
	end
end

local function stop_timer(timer)
	if timer and not timer:is_closing() then
		pcall(function()
			timer:stop()
			timer:close()
		end)
	end
end

local function handle_pid(handle)
	if not handle or handle:is_closing() then
		return nil
	end
	local ok, pid = pcall(function()
		return handle:get_pid()
	end)
	if ok and tonumber(pid) then
		return tonumber(pid)
	end
	return nil
end

--- 向 adapter 及其子进程发信号。
--- 进程以 detached 方式 spawn（自己是进程组组长），所以优先用 -pid
--- 杀掉整个进程组；这样 adapter 派生的 codelldb-launch / debugpy launcher /
--- debuggee 不会在 adapter 退出后变成孤儿继续占 CPU。
local function signal_process(handle, signal)
	if not handle then
		return false
	end
	local luv = get_uv()
	local pid = handle_pid(handle)
	if pid and luv.kill then
		local ok, res = pcall(luv.kill, -pid, signal)
		if ok and res then
			return true
		end
	end
	if not handle:is_closing() then
		local ok = pcall(function()
			handle:kill(signal)
		end)
		return ok
	end
	return false
end

local function cancel_kill_timer(self)
	stop_timer(self._kill_timer)
	self._kill_timer = nil
end

local function schedule_kill_timer(self, on_timeout)
	if self._kill_timer then
		return
	end
	local luv = get_uv()
	local timer = luv.new_timer()
	self._kill_timer = timer
	timer:start(500, 0, function()
		if self._kill_timer == timer then
			self._kill_timer = nil
		end
		stop_timer(timer)
		on_timeout()
	end)
end

local function terminate_adapter(self)
	if self._terminating or self._exited then
		return
	end
	self._terminating = true
	signal_process(self._handle, "sigterm")
	schedule_kill_timer(self, function()
		if self._exited then
			return
		end
		signal_process(self._handle, "sigkill")
		self._exited = true
		-- 不在这里 close handle：留给退出回调回收子进程，提前 close 可能留下 zombie
	end)
end

local function force_kill_adapter(self)
	self._terminating = true
	cancel_kill_timer(self)
	if not self._exited then
		signal_process(self._handle, "sigkill")
		self._exited = true
	end
end

local Transport = {}
Transport.__index = Transport

-- ── kind 注册表 ──────────────────────────────────────────────────────────
-- core 只认"kind 名字 → 打开函数"这张表，不认识任何具体传输方式背后的名字：
-- stdio / tcp / spawn_tcp 都只是内建条目，websocket、named pipe 之类可以
-- 从外面 register_kind 进来，session 那边不用改一行。
local kinds = {}

--- 打开一个传输。
---@param name string
---@param open fun(spec:table, handlers:table): table?, table?
function M.register_kind(name, open)
	if type(name) ~= "string" or name == "" then
		error(Err.new("invalid_kind", "transport kind name is required"), 2)
	end
	if type(open) ~= "function" then
		error(Err.new("invalid_kind", "transport kind opener must be a function", { kind = name }), 2)
	end
	kinds[name] = open
	return M
end

function M.kind_names()
	local out = {}
	for name in pairs(kinds) do
		out[#out + 1] = name
	end
	table.sort(out)
	return out
end

--- 按 spec.kind 打开传输。handlers 是 { on_data, on_error, on_exit(code, reason) }。
--- 各 kind 自己决定 exit 的 reason（本地子进程退出和远端连接断开不是一回事）。
---@return table? transport, table? err
function M.open(spec, handlers)
	local open = kinds[spec.kind]
	if not open then
		return nil,
			Err.new("invalid_spec", "unknown transport kind", {
				kind = spec.kind,
				kinds = M.kind_names(),
			})
	end
	return open(spec, handlers)
end

---@param opts { on_data: fun(bytes:string), on_exit: fun(code:integer), on_error: fun(err:table) }
function M.base(opts)
	return setmetatable({
		on_data = opts.on_data,
		on_exit = opts.on_exit or function() end,
		on_error = opts.on_error or function() end,
		_closed = false,
	}, Transport)
end

function Transport:is_open()
	return not self._closed
end

function Transport:close()
	self._closed = true
end

-- ── stdio：spawn 一个 adapter 进程 ────────────────────────────────────────────

local Stdio = setmetatable({}, { __index = Transport })
Stdio.__index = Stdio

---@param cmd string
---@param args string[]?
---@param opts { cwd:string?, env:table?, on_data:fun(bytes:string), on_exit:fun(code:integer), on_error:fun(err:table) }
function M.stdio(cmd, args, opts)
	local self = M.base(opts)
	self.cmd = cmd
	self.args = args or {}
	self.cwd = opts.cwd
	self.env = opts.env
	self._buf = ""
	return setmetatable(self, Stdio)
end

function Stdio:start()
	local luv = get_uv()
	local stdin = luv.new_pipe(false)
	local stdout = luv.new_pipe(false)
	local stderr = luv.new_pipe(false)
	self._stdin = stdin

	local env = self.env
	if env then
		-- uv.spawn 要求 env 为 {"K=V"} 数组
		if env[1] == nil then
			local list = {}
			for k, v in pairs(env) do
				table.insert(list, string.format("%s=%s", k, tostring(v)))
			end
			env = list
		end
	end

	local handle
	local ok, err = pcall(function()
		handle = luv.spawn(self.cmd, {
			args = self.args,
			cwd = self.cwd,
			env = env,
			-- 独立进程组：close/退出时可以连同 adapter 派生的子进程一起回收
			detached = true,
			stdio = { stdin, stdout, stderr },
		}, function(code)
			self._exited = true
			self._terminating = true
			cancel_kill_timer(self)
			close_stream(self._stdin)
			close_stream(self._stdout)
			close_stream(self._stderr)
			close_handle(handle)
			if not self._closed then
				self._closed = true
				self.on_exit(code)
			end
		end)
	end)

	if not ok or not handle then
		self._closed = true
		close_stream(stdin)
		close_stream(stdout)
		close_stream(stderr)
		self.on_error(Err.new("spawn_failed", "failed to spawn " .. tostring(self.cmd), { err = tostring(err) }))
		return nil, err
	end
	if handle == 0 or handle == nil then
		self._closed = true
		close_stream(stdin)
		close_stream(stdout)
		close_stream(stderr)
		self.on_error(Err.new("spawn_failed", "spawn returned no handle: " .. tostring(self.cmd)))
		return nil
	end
	self._handle = handle
	self._stdout = stdout
	self._stderr = stderr

	stdout:read_start(function(read_err, data)
		if read_err then
			if not self._closed then
				self.on_error(Err.new("read_failed", tostring(read_err)))
			end
			return
		end
		if data then
			self.on_data(data)
		end
	end)
	stderr:read_start(function(read_err, data)
		if read_err then
			if not self._closed then
				self.on_error(Err.new("read_failed", tostring(read_err)))
			end
			return
		end
		if data then
			self.on_data(data) -- adapter 的 stderr 常用于日志，交给上层决定怎么处理
		end
	end)
	return self
end

function Stdio:write(bytes)
	if self._closed or not self._stdin then
		return false, Err.new("transport_closed", "cannot write to closed transport")
	end
	self._stdin:write(bytes)
	return true
end

function Stdio:close()
	self._closed = true
	close_stream(self._stdin)
	if self._exited then
		close_stream(self._stdout)
		close_stream(self._stderr)
		close_handle(self._handle)
		return
	end
	terminate_adapter(self)
	close_stream(self._stdout)
	close_stream(self._stderr)
end

function Stdio:force_close()
	self._closed = true
	cancel_kill_timer(self)
	close_stream(self._stdin)
	close_stream(self._stdout)
	close_stream(self._stderr)
	force_kill_adapter(self)
end

-- ── tcp：连接一个已经在监听端口的 adapter（attach 模式）──────────────────────

local Tcp = setmetatable({}, { __index = Transport })
Tcp.__index = Tcp

function M.tcp(host, port, opts)
	local self = M.base(opts)
	self.host = host
	self.port = port
	return setmetatable(self, Tcp)
end

function Tcp:start()
	local luv = get_uv()
	local pipe = luv.new_tcp()
	self._pipe = pipe
	local function on_connect(err)
		if err then
			self._closed = true
			self.on_error(Err.new("connect_failed", err, { host = self.host, port = self.port }))
			return
		end
		pipe:read_start(function(read_err, data)
			if read_err then
				self.on_error(Err.new("read_failed", tostring(read_err)))
				return
			end
			if data then
				self.on_data(data)
			else
				self._closed = true
				self.on_exit(0)
			end
		end)
	end
	pipe:connect(self.host, self.port, on_connect)
	return self
end

-- ── spawn_tcp：起 adapter（它自己监听端口），再连上去 ────────────────────────
--
-- delve 就是这样：`dlv dap --listen=127.0.0.1:PORT` 是个 TCP server，不走 stdio。
--
-- 两个坑，都在这里消化：
--   1. 端口要自己挑（bind 0 让内核给），把 {port} 替换进参数；
--   2. **连接成功不等于 adapter 准备好读了**。listen 一执行，内核就替它接
--      transmission 的三次握手，dlv 这时还没进自己的读循环，早到的字节会被丢掉
--      （表现为 initialize 永远没有响应，然后 client 侧超时）。
--      所以先等 adapter 自己在输出里报"在听了"（ready_pattern），连上去之后再
--      flush 之前排队的写。等不到就按 ready_timeout 兜底。

local SpawnTcp = setmetatable({}, { __index = Tcp })
SpawnTcp.__index = SpawnTcp

---@param cmd string
---@param args string[]?  参数里的 {port} 会被替换成实际端口
---                       （用单花括号：${...} 是配置层的变量替换，这里不能抢）
---@param opts { cwd:string?, env:table?, ready_pattern:string?, ready_timeout:integer?,
---               retries:integer?, on_data:fun(bytes:string), on_exit:fun(code:integer), on_error:fun(err:table) }
function M.spawn_tcp(cmd, args, opts)
	local self = M.base(opts)
	self.cmd = cmd
	self.args = args or {}
	self.cwd = opts.cwd
	self.env = opts.env
	self.ready_pattern = opts.ready_pattern
	self.ready_timeout = opts.ready_timeout or 5000
	self._tries = opts.retries or 100
	self._queue = {}
	self._ready = false
	self._starting = false
	return setmetatable(self, SpawnTcp)
end

-- 内建 kind：三个开放函数都长成 (spec, handlers) -> transport|nil, err
M.register_kind("stdio", function(spec, h)
	return M.stdio(spec.command, spec.args or {}, {
		cwd = spec.cwd,
		env = spec.env,
		on_data = h.on_data,
		on_exit = function(code)
			h.on_exit(code, "adapter_exited")
		end,
		on_error = h.on_error,
	})
end)

M.register_kind("tcp", function(spec, h)
	return M.tcp(spec.host or "127.0.0.1", spec.port, {
		on_data = h.on_data,
		on_exit = function(code)
			h.on_exit(code, "remote_closed")
		end,
		on_error = h.on_error,
	})
end)

M.register_kind("spawn_tcp", function(spec, h)
	return M.spawn_tcp(spec.command, spec.args or {}, {
		cwd = spec.cwd,
		env = spec.env,
		port_placeholder = spec.port_placeholder,
		ready_pattern = spec.ready_pattern,
		ready_timeout = spec.ready_timeout,
		retries = spec.retries,
		on_data = h.on_data,
		on_exit = function(code)
			h.on_exit(code, "adapter_exited")
		end,
		on_error = h.on_error,
	})
end)

local function pick_port()
	local luv = get_uv()
	local probe = luv.new_tcp()
	local ok, err = pcall(function()
		probe:bind("127.0.0.1", 0)
	end)
	if not ok then
		probe:close()
		return nil, err
	end
	local sock = probe:getsockname()
	local port = type(sock) == "table" and sock.port or nil
	probe:close()
	return port
end

function SpawnTcp:write(bytes)
	if not self._ready then
		-- 还没连上/还没确认 adapter 在读：排队，连上后一次写出去
		self._queue[#self._queue + 1] = bytes
		return true
	end
	self._pipe:write(bytes)
	return true
end

function SpawnTcp:_flush()
	local q = self._queue
	self._queue = {}
	for _, bytes in ipairs(q) do
		self._pipe:write(bytes)
	end
end

function SpawnTcp:_connect()
	if self._starting or self._closed or self._ready then
		return
	end
	self._starting = true
	local luv = get_uv()
	local port = self.port
	local tries = 0
	local timer = luv.new_timer()
	local function attempt()
		if self._closed then
			return
		end
		-- libuv 的 tcp handle 连接失败后不能复用，每次重试换一个 handle
		local pipe = luv.new_tcp()
		self._pipe = pipe
		pipe:connect("127.0.0.1", port, function(err)
			if self._closed then
				if not pipe:is_closing() then
					pipe:close()
				end
				return
			end
			if err then
				if not pipe:is_closing() then
					pipe:close()
				end
				tries = tries + 1
				if tries >= self._tries then
					self:close()
					self.on_error(Err.new("connect_failed", err, { host = "127.0.0.1", port = port }))
					return
				end
				timer:start(50, 0, attempt)
				return
			end
			timer:stop()
			timer:close()
			self._ready = true
			self._starting = false
			pipe:read_start(function(read_err, data)
				if read_err then
					self.on_error(Err.new("read_failed", tostring(read_err)))
					return
				end
				if data then
					self.on_data(data)
				else
					self._closed = true
					self.on_exit(0)
				end
			end)
			self:_flush()
		end)
	end
	attempt()
end

function SpawnTcp:start()
	local luv = get_uv()
	local port, perr = pick_port()
	if not port then
		self._closed = true
		self.on_error(Err.new("no_port", "cannot pick a free port: " .. tostring(perr)))
		return self
	end
	self.port = port
	local args = {}
	for _, v in ipairs(self.args) do
		args[#args + 1] = (tostring(v):gsub("%{port}", tostring(port)))
	end

	-- adapter 的 stdout/stderr 拿来判断"它在听了"。注意 luv 不允许同一个 pipe
	-- 同时占两个 stdio 槽位（会 spawn 失败），所以两个管道各看一遍。
	local out = luv.new_pipe(false)
	local errp = luv.new_pipe(false)
	self._out = out
	self._err = errp
	local buf = ""
	local requested = false
	local connect_timer = luv.new_timer()
	self._connect_timer = connect_timer
	local function connect_now()
		if requested then
			return
		end
		requested = true
		connect_timer:stop()
		self:_connect()
	end
	connect_timer:start(self.ready_timeout, 0, function()
		-- 没等到就绪提示（不是所有 adapter 都会打印）：直接连
		connect_now()
	end)

	local handle, spawn_err = luv.spawn(self.cmd, {
		args = args,
		cwd = self.cwd,
		env = self.env,
		-- 独立进程组：退出时连同 adapter 派生的子进程一起清理
		detached = true,
		stdio = { nil, out, errp },
	}, function(code)
		self._exited = true
		self._terminating = true
		cancel_kill_timer(self)
		close_stream(self._out)
		close_stream(self._err)
		close_handle(handle)
		if not self._closed then
			self._closed = true
			self.on_exit(code or 0)
		end
	end)
	self._handle = handle
	if not self._handle then
		self._closed = true
		stop_timer(connect_timer)
		close_stream(out)
		close_stream(errp)
		self.on_error(Err.new("spawn_failed", "cannot spawn adapter", { command = self.cmd, err = tostring(spawn_err) }))
		return self
	end

	local function watch(pipe)
		pipe:read_start(function(err, data)
			if err or not data or requested then
				return
			end
			if not self.ready_pattern then
				-- 没有就绪提示：看到第一行输出就开始连（比死等超时快）
				connect_now()
				return
			end
			buf = buf .. data
			if buf:find(self.ready_pattern, 1, true) then
				connect_now()
			elseif #buf > 16384 then
				-- 只需要匹配就绪提示，不让 adapter 的日志无限堆积
				local keep = #self.ready_pattern + 32
				buf = buf:sub(-math.min(#buf, keep))
			end
		end)
	end
	watch(out)
	watch(errp)
	return self
end

function SpawnTcp:close()
	self._closed = true
	self._ready = false
	stop_timer(self._connect_timer)
	self._connect_timer = nil
	close_stream(self._pipe)
	close_stream(self._out)
	close_stream(self._err)
	if self._exited then
		close_handle(self._handle)
		return
	end
	terminate_adapter(self)
end

function SpawnTcp:force_close()
	self._closed = true
	self._ready = false
	stop_timer(self._connect_timer)
	self._connect_timer = nil
	cancel_kill_timer(self)
	close_stream(self._pipe)
	close_stream(self._out)
	close_stream(self._err)
	force_kill_adapter(self)
end

function Tcp:write(bytes)
	if self._closed or not self._pipe then
		return false, Err.new("transport_closed", "cannot write to closed transport")
	end
	self._pipe:write(bytes)
	return true
end

function Tcp:close()
	if self._pipe and not self._pipe:is_closing() then
		self._pipe:close()
	end
	self._closed = true
end

return M
