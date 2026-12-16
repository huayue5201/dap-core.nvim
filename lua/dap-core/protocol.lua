-- dap-core/protocol.lua
-- DAP 帧协议：Content-Length 头 + JSON 体。
-- 只做三件事：分帧、编解码、seq → 回调的多路复用。不含任何语义。

local Err = require("dap-core.error")
local log = require("dap-core.log")

local M = {}

local Proto = {}
Proto.__index = Proto

---@param opts { write: fun(bytes:string), on_event: fun(event:string, body:table), on_request: fun(req:table)?, decoder:table?, encoder:table? }
function M.new(opts)
	local decode = opts.decoder
	if not decode then
		if vim and vim.json then
			decode = function(body)
				return vim.json.decode(body)
			end
		else
			error(Err.new("no_json", "no JSON decoder available; inject opts.decoder"), 2)
		end
	end
	if type(decode) == "table" then
		decode = decode.decode
	end
	local encode = opts.encoder
	if not encode then
		if vim and vim.json then
			encode = function(msg)
				return vim.json.encode(msg)
			end
		else
			error(Err.new("no_json", "no JSON encoder available; inject opts.encoder"), 2)
		end
	end
	if type(encode) == "table" then
		encode = encode.encode
	end
	return setmetatable({
		write = opts.write,
		on_event = opts.on_event or function() end,
		on_request = opts.on_request,
		decode = decode,
		encode = encode,
		-- 未消费字节分片队列：避免每次 receive 都拼接整段 _buf 造成 O(n²) 拷贝
		_chunks = {},
		_chunk_head = 1,
		_chunk_off = 1,
		_chunks_len = 0,
		_seq = 0,
		_pending = {},
		_closed = false,
	}, Proto)
end

function Proto:next_seq()
	self._seq = self._seq + 1
	return self._seq
end

---@param msg table
function Proto:send(msg)
	if self._closed then
		return false, Err.new("protocol_closed", "protocol is closed")
	end
	local ok, body = pcall(self.encode, msg)
	if not ok then
		return false, Err.new("encode_failed", "failed to encode message", { command = msg.command })
	end
	log.wire("→", body)
	local frame = string.format("Content-Length: %d\r\n\r\n%s", #body, body)
	return self.write(frame)
end

---@param command string
---@param args table?
---@param cb fun(err:table?, body:table?)
---@return integer seq
function Proto:request(command, args, cb)
	local seq = self:next_seq()
	if cb then
		self._pending[seq] = cb
	end
	local msg = {
		seq = seq,
		type = "request",
		command = command,
	}
	-- 空 table 会被 JSON 编码成 []，多数 adapter 会拒绝（要求 object 或省略）。
	-- 省略 arguments 是规范允许的，也最安全。
	if args ~= nil and next(args) ~= nil then
		msg.arguments = args
	end
	self:send(msg)
	return seq
end

--- 放弃一个还没回应的请求：从 pending 表移除，回调不再触发。
--- 超时由 Session 决定（protocol 只负责线），所以这里只提供"忘掉"这一半能力。
function Proto:forget(seq)
	self._pending[seq] = nil
end

function Proto:respond(request, success, body)
	self:send({
		seq = self:next_seq(),
		type = "response",
		request_seq = request.seq,
		success = success,
		command = request.command,
		body = body,
	})
end

local function parse_header(header)
	local len
	for line in header:gmatch("[^\r\n]+") do
		local k, v = line:match("^([%w%-_]+)%s*:%s*(.*)$")
		if k and k:lower() == "content-length" then
			len = tonumber(v)
		end
	end
	return len
end

local function compact_chunks(self)
	local chunks = self._chunks
	local head = self._chunk_head
	if head <= 1 then
		return
	end
	if head <= #chunks and head <= 64 then
		return
	end
	local out = {}
	for i = head, #chunks do
		out[#out + 1] = chunks[i]
	end
	self._chunks = out
	self._chunk_head = 1
end

function Proto:_take(n)
	if n == 0 then
		return ""
	end
	local chunks = self._chunks
	local head = self._chunk_head
	local off = self._chunk_off
	local parts = {}
	local remaining = n
	while remaining > 0 do
		local s = chunks[head]
		local avail = #s - off + 1
		if avail <= remaining then
			parts[#parts + 1] = s:sub(off)
			head = head + 1
			off = 1
			remaining = remaining - avail
		else
			parts[#parts + 1] = s:sub(off, off + remaining - 1)
			off = off + remaining
			remaining = 0
		end
	end
	self._chunk_head = head
	self._chunk_off = off
	self._chunks_len = self._chunks_len - n
	compact_chunks(self)
	if #parts == 1 then
		return parts[1]
	end
	return table.concat(parts)
end

--- 只看不消费，找到完整 header 的结束位置与长度
function Proto:_peek_header()
	local chunks = self._chunks
	local head = self._chunk_head
	local off = self._chunk_off
	local tail = ""
	local header_acc = ""
	local scanned = 0
	for i = head, #chunks do
		local s = chunks[i]
		local start = (i == head) and off or 1
		if start <= #s then
			local p = s:find("\r\n\r\n", start, true)
			if p then
				local header_end = scanned + (p - start + 1)
				local header = header_acc .. s:sub(start, p - 1)
				return header_end, header
			end
			if #tail > 0 then
				local first = s:sub(start, math.min(#s, start + 2))
				local joint = tail .. first
				local jp = joint:find("\r\n\r\n", 1, true)
				if jp then
					local header_end = scanned - #tail + jp
					local header = header_acc:sub(1, #header_acc - #tail) .. joint:sub(1, jp - 1)
					return header_end, header
				end
			end
			local piece = s:sub(start)
			header_acc = header_acc .. piece
			local avail = #piece
			scanned = scanned + avail
			if avail >= 3 then
				tail = piece:sub(-3)
			else
				tail = (tail .. piece):sub(-3)
			end
		end
	end
	return nil
end

--- 喂入原始字节；可处理任意分片
function Proto:receive(chunk)
	if self._closed then
		return
	end
	if chunk and #chunk > 0 then
		self._chunks[#self._chunks + 1] = chunk
		self._chunks_len = self._chunks_len + #chunk
	end
	while true do
		local header_end, header = self:_peek_header()
		if not header_end then
			return
		end
		local len = parse_header(header)
		if not len then
			self._chunks = {}
			self._chunk_head = 1
			self._chunk_off = 1
			self._chunks_len = 0
			error(Err.new("protocol_error", "missing Content-Length header", { header = header }))
		end
		local header_bytes = header_end + 3
		if self._chunks_len < header_bytes + len then
			return -- 体还没收全
		end
		self:_take(header_bytes)
		local body = self:_take(len)

		log.wire("←", body)
		local ok, msg = pcall(self.decode, body)
		if not ok or type(msg) ~= "table" then
			-- 单帧解析失败不应拖死整个会话：上报并继续
			require("dap-core.env").notify("dap-core: failed to decode frame: " .. tostring(msg), 4)
		else
			self:_dispatch(msg)
		end
	end
end

function Proto:_dispatch(msg)
	if msg.type == "response" then
		local cb = self._pending[msg.request_seq]
		self._pending[msg.request_seq] = nil
		if cb then
			if msg.success == false then
				-- 有的 adapter（例如 lldb-dap）不填 response.message，而是把原因放在
				-- body.error.format（VS Code 的 ErroredResponse）里；不回退就会只剩
				-- 一句没用的 "request failed: launch"。
				local reason = msg.message
				if reason == nil and type(msg.body) == "table" and type(msg.body.error) == "table" then
					reason = msg.body.error.format ~= nil and tostring(msg.body.error.format)
						or (msg.body.error.id ~= nil and tostring(msg.body.error.id))
						or nil
				end
				cb(
					Err.new("request_failed", reason or ("request failed: " .. tostring(msg.command)), {
						command = msg.command,
						body = msg.body,
					}),
					msg.body
				)
			else
				cb(nil, msg.body)
			end
		end
	elseif msg.type == "event" then
		self.on_event(msg.event, msg.body or {})
	elseif msg.type == "request" then
		if self.on_request then
			self.on_request(msg)
		else
			self:respond(msg, false, nil)
		end
	end
end

--- 关闭时把未完成的请求全部以错误回调，避免调用方永久挂起
function Proto:close(reason)
	self._closed = true
	local pending = self._pending
	self._pending = {}
	for _, cb in pairs(pending) do
		pcall(cb, Err.new("protocol_closed", reason or "protocol closed"))
	end
end

return M
