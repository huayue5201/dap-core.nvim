-- dap-core/breakpoint/sync.lua
-- 一致性层（P4）。调用方只需要改 store，不需要知道什么时候、以什么粒度发请求。
--
-- 规则：
--   1. 变更 → 标记 group dirty（同步，零成本）；
--   2. 去抖（默认 40ms）后合并成一次 flush；
--   3. 每个 group 用**整表替换**语义发送：adapter 侧状态永远等于 store 的投影；
--   4. 空集合也要发一次，用于清除 adapter 端残留（这是最常见的坑）；
--   5. 失败只标记 status=error，不回滚用户意图；last_sent 供重试对账；
--   6. capability 不满足的 kind 不下发，直接标 unsupported。

local Err = require("dap-core.error")
local util = require("dap-core.util")

local M = {}

local Sync = {}
Sync.__index = Sync

local function basename(path)
	return (path:gsub("^.*[/\\]", ""))
end

---@param opts { store:table, registry:table, bus:table?, env:table, debounce_ms:integer? }
function M.new(opts)
	for _, k in ipairs({ "store", "registry" }) do
		if not opts[k] then
			error(Err.new("invalid_argument", "sync requires " .. k), 2)
		end
	end
	local self = setmetatable({
		store = opts.store,
		registry = opts.registry,
		bus = opts.bus,
		env = opts.env or require("dap-core.env").get(),
		session = opts.session, -- 可后置 attach
		_sessions = {}, -- 多会话：每个活跃会话各发一遍断点
		debounce_ms = opts.debounce_ms or 40,
		_dirty = {},
		_cancel = nil,
		_last_sent = {}, -- group_key -> session_id -> scope_key -> { bp_id, ... }
		_inflight = false,
		_pending_cb = nil,
	}, Sync)
	if opts.session then
		table.insert(self._sessions, opts.session)
	end
	return self
end

function Sync:attach(session)
	if not session then
		return
	end
	if not self._sessions then
		self._sessions = {}
	end
	local found = false
	for _, s in ipairs(self._sessions) do
		if s == session then
			found = true
		end
	end
	if not found then
		table.insert(self._sessions, session)
	end
	self.session = session
	self:invalidate()
end

--- 会话关闭/重启时摘掉它（否则会给死会话发请求）
function Sync:detach(session)
	for i, s in ipairs(self._sessions or {}) do
		if s == session then
			table.remove(self._sessions, i)
			break
		end
	end
	if self.session == session then
		self.session = self._sessions[1]
	end
end

--- 当前能接受断点的会话：已 initialize 且没断开
function Sync:sessions_ready()
	local out = {}
	for _, s in ipairs(self._sessions or {}) do
		local ready
		if s.accepts_breakpoints then
			ready = s:accepts_breakpoints()
		elseif s.is_active then
			ready = s:is_active()
		end
		if ready then
			table.insert(out, s)
		end
	end
	return out
end

--- 标记某个 kind 所属 group 需要重新同步
function Sync:mark_dirty(kind)
	local key = self.registry:group_of(kind)
	if not key then
		return
	end
	self._dirty[key] = true
	if self._cancel then
		self._cancel()
		self._cancel = nil
	end
	self._cancel = self.env.set_timeout(function()
		self._cancel = nil
		self:flush()
	end, self.debounce_ms)
end

function Sync:invalidate()
	for _, g in ipairs(self.registry:groups()) do
		self._dirty[g.key] = true
	end
	if self.session then
		self:flush()
	end
end

function Sync:_scope_key(scope, bp)
	if scope == "buffer" then
		local p = bp.payload.source
		return type(p) == "table" and p.path or nil
	end
	return "*"
end

--- 把一个 group 的断点按 scope 分桶（buffer → 按 source path；global → 单桶）
--- caps 是"针对哪个会话"：同一种断点在 A 会话可用、B 会话不可用是正常的
function Sync:_buckets(group, caps)
	local buckets = {}
	for _, d in ipairs(group.kinds) do
		-- capability 不满足的类型不下发（状态由 flush 标记为 unsupported）
		if self.registry:enabled_for(d.name, caps) then
			for _, bp in
				ipairs(self.store:list(d.name, function(b)
					return b.enabled
				end))
			do
				if #self.registry:missing_for(d.name, bp.payload, caps) == 0 then
					local key = self:_scope_key(group.scope, bp)
					if key then
						local b = buckets[key]
						if not b then
							b = {}
							buckets[key] = b
						end
						table.insert(b, { bp = bp, kind = d })
					end
				end
			end
		end
	end
	for _, b in pairs(buckets) do
		table.sort(b, function(x, y)
			local lx, ly = x.bp.payload.line or 0, y.bp.payload.line or 0
			if lx ~= ly then
				return lx < ly
			end
			if x.kind.order ~= y.kind.order then
				return x.kind.order < y.kind.order
			end
			return (x.bp.payload.column or 0) < (y.bp.payload.column or 0)
		end)
	end
	return buckets
end

function Sync:_payload(group, scope_key, entries, caps, session)
	-- 组级 payload：请求参数不是"每断点一个元素"的 adapter（如 exception filters）
	if group.payload_fn then
		return group.payload_fn(entries, { scope_key = scope_key, caps = caps })
	end
	local elements = {}
	for _, e in ipairs(entries) do
		table.insert(elements, e.kind.encode(e.bp))
	end
	if group.scope == "buffer" then
		-- 远程调试：本地路径换成 adapter 认识的远端路径
		local remote_path = scope_key
		if session and session.path_map then
			remote_path = session.path_map:to_remote(scope_key)
		end
		local lines = {}
		for _, e in ipairs(entries) do
			if e.bp.payload.line then
				table.insert(lines, e.bp.payload.line)
			end
		end
		return {
			source = { path = remote_path, name = basename(remote_path) },
			sourceModified = false,
			breakpoints = elements,
			lines = lines,
		}
	end
	return { breakpoints = elements }
end

function Sync:_set_status(entries, status, detail, session)
	local sid = session and session.id or nil
	for _, e in ipairs(entries) do
		self.store:set_status(e.bp.id, status, detail, { session_id = sid })
	end
end

local function session_key(session)
	return session and session.id or "default"
end

--- 发送一个 (group, scope_key) 批次到某个会话
function Sync:_send(group, scope_key, entries, session, cb)
	local payload = self:_payload(group, scope_key, entries, session and session.caps or nil, session)
	local order = {}
	for _, e in ipairs(entries) do
		table.insert(order, e)
	end
	self._last_sent[group.key] = self._last_sent[group.key] or {}
	local sid = session_key(session)
	self._last_sent[group.key][sid] = self._last_sent[group.key][sid] or {}
	local ids = {}
	for i, e in ipairs(order) do
		ids[i] = e.bp.id
	end
	self._last_sent[group.key][sid][scope_key] = ids
	if self.bus then
		self.bus:emit("sync.sent", {
			group = group.key,
			scope = scope_key,
			count = #order,
			session_id = session and session.id or nil,
		})
	end
	session:request(group.request, payload, function(err, resp)
		if err then
			self:_set_status(order, "error", err, session)
			if self.bus then
				self.bus:emit("sync.failed", {
					group = group.key,
					scope = scope_key,
					err = err,
					session_id = session and session.id or nil,
				})
			end
			cb()
			return
		end
		local elements = resp and resp.breakpoints or {}
		for i, e in ipairs(order) do
			local el = elements[i]
			if not el and group.batch then
				-- 组级反馈没有逐条答案：请求成功即说明这组过滤条件被接受了
				self.store:set_status(e.bp.id, "verified", nil, {
					session_id = session and session.id or nil,
				})
			elseif el then
				if el.id then
					e.bp.adapter_id = el.id
				end
				-- verified=false 有两种含义：adapter 还没绑定（"Unbound breakpoint" /
				-- "provisional"）或者明确拒绝。前者是 pending，别显示成 ✕ 误导用户。
				local status
				if el.verified then
					status = "verified"
				elseif type(el.message) == "string" and el.message:lower():find("provisional", 1, true) then
					status = "pending"
				elseif type(el.message) == "string" and el.message:lower():find("unbound", 1, true) then
					status = "pending"
				else
					status = "rejected"
				end
				self.store:set_status(e.bp.id, status, el.message, {
					session_id = session and session.id or nil,
					adapter_id = el.id,
				})
				local line_kind = e.bp.kind == "source" or e.bp.kind == "column"
				if not line_kind and ((type(el.source) == "table" and el.source.path) or el.line ~= nil) then
					self.store:add_instance(e.bp.id, {
						session_id = session and session.id or nil,
						adapter_id = el.id,
						source = el.source,
						line = el.line,
						verified = status == "verified",
						message = el.message,
					})
				end
				if e.kind.decode then
					e.kind.decode(el, e.bp)
				end
			else
				-- adapter 未返回对应元素：保持 pending（例如 js-debug 的子会话不负责断点，
				-- 会返回空的 breakpoints 数组；不能因此把已由父会话验证的断点打成 rejected）
				self.store:set_status(e.bp.id, "pending", "adapter returned no breakpoint entry", {
					session_id = session and session.id or nil,
				})
			end
		end
		-- 只有一个请求项、adapter 却返回了多个位置（多 location 的函数断点响应）：
		-- 额外项都挂到同一个逻辑断点上作为 instances。
		if #order == 1 then
			for i = #order + 1, #elements do
				local el = elements[i]
				local base_kind = order[1].bp.kind
				if
					base_kind ~= "source"
					and base_kind ~= "column"
					and type(el) == "table"
					and ((type(el.source) == "table" and el.source.path) or el.line ~= nil)
				then
					self.store:add_instance(order[1].bp.id, {
						session_id = session and session.id or nil,
						adapter_id = el.id,
						source = el.source,
						line = el.line,
						verified = el.verified == true,
						message = el.message,
					})
				end
			end
		end
		if self.bus then
			self.bus:emit("sync.done", {
				group = group.key,
				scope = scope_key,
				count = #order,
				session_id = session and session.id or nil,
			})
		end
		cb()
	end)
end

--- 清理某个会话 adapter 端的残留：store 里已没有的 scope 也要发一次空表
function Sync:_cleanup(group, active_keys, session, cb)
	local sent = self._last_sent[group.key]
	if not sent then
		cb()
		return
	end
	local by_session = sent[session_key(session)]
	if not by_session then
		cb()
		return
	end
	local targets = {}
	for scope_key in pairs(by_session) do
		if not active_keys[scope_key] and #by_session[scope_key] > 0 then
			table.insert(targets, scope_key)
		end
	end
	if #targets == 0 then
		cb()
		return
	end
	local remaining = #targets
	for _, scope_key in ipairs(targets) do
		self:_send(group, scope_key, {}, session, function()
			by_session[scope_key] = {}
			remaining = remaining - 1
			if remaining == 0 then
				cb()
			end
		end)
	end
end

--- 同步所有 dirty group 到所有活跃会话。cb 在所有请求结束后调用（含空表清理）。
function Sync:flush(cb)
	-- flush 会覆盖本轮所有 dirty group，定时器再来一次只会重复下发
	if self._cancel then
		self._cancel()
		self._cancel = nil
	end
	local groups = self.registry:groups()
	local dirty = self._dirty
	self._dirty = {}
	local work = {}
	for _, g in ipairs(groups) do
		if dirty[g.key] then
			table.insert(work, g)
		end
	end

	local sessions = self:sessions_ready()
	if #work == 0 or #sessions == 0 then
		if cb then
			cb()
		end
		return
	end

	-- 每个会话各自判断能力：A 支持 function 断点、B 不支持，状态按会话记
	for _, g in ipairs(work) do
		for _, session in ipairs(sessions) do
			for _, d in ipairs(g.kinds) do
				for _, bp in ipairs(self.store:list(d.name)) do
					local missing = self.registry:missing_for(d.name, bp.payload, session.caps)
					if #missing > 0 then
						self.store:set_status(bp.id, "unsupported", "adapter lacks " .. table.concat(missing, ", "), {
							session_id = session.id,
						})
					end
				end
			end
		end
	end

	local total = #work * #sessions
	local remaining = total
	local function done()
		remaining = remaining - 1
		if remaining == 0 then
			if cb then
				cb()
			end
			if self.bus then
				local keys = {}
				for i, g in ipairs(work) do
					keys[i] = g.key
				end
				self.bus:emit("sync.flushed", { groups = keys })
			end
		end
	end

	for _, session in ipairs(sessions) do
		for _, g in ipairs(work) do
			local buckets = self:_buckets(g, session.caps)
			local keys = util.keys(buckets)
			if #keys == 0 then
				self:_cleanup(g, {}, session, done)
			else
				local pending = #keys
				local active = {}
				for _, scope_key in ipairs(keys) do
					active[scope_key] = true
					self:_send(g, scope_key, buckets[scope_key], session, function()
						pending = pending - 1
						if pending == 0 then
							self:_cleanup(g, active, session, done)
						end
					end)
				end
			end
		end
	end
end

--- 便捷：把全部 group 标记 dirty 并立即同步。
--- 典型用途：event_initialized 里必须等断点设完再发 configurationDone。
function Sync:flush_now(cb)
	for _, g in ipairs(self.registry:groups()) do
		self._dirty[g.key] = true
	end
	self:flush(cb)
end

return M
