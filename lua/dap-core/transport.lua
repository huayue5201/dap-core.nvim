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

local Transport = {}
Transport.__index = Transport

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
			stdio = { stdin, stdout, stderr },
		}, function(code)
			self._closed = true
			if self._stdin and not self._stdin:is_closing() then
				self._stdin:close()
			end
			self.on_exit(code)
		end)
	end)

	if not ok or not handle then
		self._closed = true
		self.on_error(Err.new("spawn_failed", "failed to spawn " .. tostring(self.cmd), { err = tostring(err) }))
		return nil, err
	end
	if handle == 0 or handle == nil then
		self._closed = true
		self.on_error(Err.new("spawn_failed", "spawn returned no handle: " .. tostring(self.cmd)))
		return nil
	end
	self._handle = handle

	stdout:read_start(function(read_err, data)
		if read_err then
			self.on_error(Err.new("read_failed", tostring(read_err)))
			return
		end
		if data then
			self.on_data(data)
		end
	end)
	stderr:read_start(function(read_err, data)
		if read_err then
			self.on_error(Err.new("read_failed", tostring(read_err)))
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
	if self._stdin and not self._stdin:is_closing() then
		self._stdin:close()
	end
	if self._handle and not self._handle:is_closing() then
		self._handle:close()
	end
	self._closed = true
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
