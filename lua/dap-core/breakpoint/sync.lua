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
	return setmetatable({
		store = opts.store,
		registry = opts.registry,
		bus = opts.bus,
		env = opts.env or require("dap-core.env").get(),
		session = opts.session, -- 可后置 attach
		debounce_ms = opts.debounce_ms or 40,
		_dirty = {},
		_cancel = nil,
		_last_sent = {}, -- group_key -> scope_key -> { bp_id, ... }
		_inflight = false,
		_pending_cb = nil,
	}, Sync)
end

function Sync:attach(session)
	self.session = session
	self:invalidate()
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
function Sync:_buckets(group)
	local buckets = {}
	local caps = self.session and self.session.caps or nil
	for _, d in ipairs(group.kinds) do
		-- capability 不满足的类型不下发（状态由 flush 标记为 unsupported）
		if self.registry:enabled_for(d.name, caps) then
			for _, bp in
				ipairs(self.store:list(d.name, function(b)
					return b.enabled
				end))
			do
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

function Sync:_payload(group, scope_key, entries)
	-- 组级 payload：请求参数不是"每断点一个元素"的 adapter（如 exception filters）
	if group.payload_fn then
		return group.payload_fn(entries, {
			scope_key = scope_key,
			caps = self.session and self.session.caps or nil,
		})
	end
	local elements = {}
	for _, e in ipairs(entries) do
		table.insert(elements, e.kind.encode(e.bp))
	end
	if group.scope == "buffer" then
		local lines = {}
		for _, e in ipairs(entries) do
			if e.bp.payload.line then
				table.insert(lines, e.bp.payload.line)
			end
		end
		return {
			source = { path = scope_key, name = basename(scope_key) },
			sourceModified = false,
			breakpoints = elements,
			lines = lines,
		}
	end
	return { breakpoints = elements }
end

function Sync:_set_status(entries, status, detail)
	for _, e in ipairs(entries) do
		self.store:set_status(e.bp.id, status, detail)
	end
end

--- 发送一个 (group, scope_key) 批次
function Sync:_send(group, scope_key, entries, cb)
	local session = self.session
	local ready = false
	if session then
		if session.accepts_breakpoints then
			ready = session:accepts_breakpoints()
		else
			ready = session:is_active()
		end
	end
	if not ready then
		cb()
		return
	end
	local payload = self:_payload(group, scope_key, entries)
	local order = {}
	for _, e in ipairs(entries) do
		table.insert(order, e)
	end
	self._last_sent[group.key] = self._last_sent[group.key] or {}
	local ids = {}
	for i, e in ipairs(order) do
		ids[i] = e.bp.id
	end
	self._last_sent[group.key][scope_key] = ids
	if self.bus then
		self.bus:emit("sync.sent", { group = group.key, scope = scope_key, count = #order })
	end
	session:request(group.request, payload, function(err, resp)
		if err then
			self:_set_status(order, "error", err)
			if self.bus then
				self.bus:emit("sync.failed", { group = group.key, scope = scope_key, err = err })
			end
			cb()
			return
		end
		local elements = resp and resp.breakpoints or {}
		for i, e in ipairs(order) do
			local el = elements[i]
			if not el and group.batch then
				-- 组级反馈没有逐条答案：请求成功即说明这组过滤条件被接受了
				self.store:set_status(e.bp.id, "verified", nil)
			elseif el then
				if el.id then
					e.bp.adapter_id = el.id
				end
				local status = el.verified and "verified" or "rejected"
				self.store:set_status(e.bp.id, status, el.message)
				if e.kind.decode then
					e.kind.decode(el, e.bp)
				end
			else
				-- adapter 未返回对应元素：视为未被接受
				self.store:set_status(e.bp.id, "rejected", "no response element")
			end
		end
		if self.bus then
			self.bus:emit("sync.done", { group = group.key, scope = scope_key, count = #order })
		end
		cb()
	end)
end

--- 清理 adapter 端残留：store 里已没有的 scope 也要发一次空表
function Sync:_cleanup(group, active_keys, cb)
	local sent = self._last_sent[group.key]
	if not sent then
		cb()
		return
	end
	local targets = {}
	for scope_key in pairs(sent) do
		if not active_keys[scope_key] and #sent[scope_key] > 0 then
			table.insert(targets, scope_key)
		end
	end
	if #targets == 0 then
		cb()
		return
	end
	local remaining = #targets
	for _, scope_key in ipairs(targets) do
		self:_send(group, scope_key, {}, function()
			self._last_sent[group.key][scope_key] = {}
			remaining = remaining - 1
			if remaining == 0 then
				cb()
			end
		end)
	end
end

--- 同步所有 dirty group。cb 在所有请求结束后调用（含空表清理）。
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
	-- 首次 flush 也要处理能力不足的类型
	for _, g in ipairs(work) do
		for _, d in ipairs(g.kinds) do
			if not self.registry:enabled_for(d.name, self.session and self.session.caps or nil) then
				for _, bp in ipairs(self.store:list(d.name)) do
					self.store:set_status(bp.id, "unsupported", "adapter lacks " .. tostring(d.capability))
				end
			end
		end
	end

	if #work == 0 then
		if cb then
			cb()
		end
		return
	end

	local remaining = #work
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

	for _, g in ipairs(work) do
		local buckets = self:_buckets(g)
		local keys = util.keys(buckets)
		if #keys == 0 then
			self:_cleanup(g, {}, done)
		else
			local pending = #keys
			local active = {}
			for _, scope_key in ipairs(keys) do
				active[scope_key] = true
				self:_send(g, scope_key, buckets[scope_key], function()
					pending = pending - 1
					if pending == 0 then
						self:_cleanup(g, active, done)
					end
				end)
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
