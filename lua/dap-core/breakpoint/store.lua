-- dap-core/breakpoint/store.lua
-- 唯一事实来源（P1）。
--
-- 不变量：
--   * 每个断点有稳定 id，由 store 分配，永不复用；
--   * enabled 与 status 正交：enabled 是用户意图，status 是 adapter 反馈；
--   * 删除/禁用不改变 id，UI 可以安全地持有 id 做增量更新；
--   * store 不认识 sign、buffer 变量、窗口。位置信息只是 payload 里的数据。

local Err = require("dap-core.error")
local util = require("dap-core.util")

local M = {}

local Store = {}
Store.__index = Store

local STATUS = {
	pending = true,
	verified = true,
	rejected = true,
	error = true,
	unsupported = true,
}

M.STATUS = STATUS

---@param opts table? { registry = Registry, bus = Bus }
function M.new(opts)
	opts = opts or {}
	return setmetatable({
		_registry = opts.registry,
		_bus = opts.bus,
		_by_id = {},
		_by_kind = {}, -- kind -> { bp, ... } 有序
		-- bp.id -> { session_id|'' -> 命中次数 }：按会话记账，停止/关闭时只清该会话
		_hit_sessions = {},
		_version = 0,
		_seq = 0,
	}, Store)
end

function Store:version()
	return self._version
end

function Store:_bump(kind, ev, bp)
	self._version = self._version + 1
	if self._bus then
		self._bus:emit(ev, { version = self._version, kind = kind, breakpoint = bp })
	end
end

---@return dap_core.Breakpoint? bp, table? err
function Store:add(kind, payload, opts)
	opts = opts or {}
	local d = self._registry and self._registry:get(kind)
	if not d then
		return nil, Err.new("unknown_kind", "unknown breakpoint kind: " .. tostring(kind))
	end
	for _, f in ipairs(d.required) do
		if payload[f] == nil or payload[f] == "" then
			return nil, Err.new("invalid_payload", "missing required field: " .. f, { kind = kind, field = f })
		end
	end
	local ok, msg = d.validate(payload)
	if not ok then
		return nil, Err.new("invalid_payload", msg or "invalid payload", { kind = kind })
	end
	-- 去重：同 kind 同 payload 的等价断点合并（避免连按两次产生两条）
	for _, bp in ipairs(self._by_kind[kind] or {}) do
		if self:_same(bp, payload) then
			return bp, Err.new("duplicate", "equivalent breakpoint already exists", { id = bp.id })
		end
	end

	self._seq = self._seq + 1
	-- 多会话答复按 session 分开存，聚合值见 _aggregate
	local bp = {
		id = opts.id or string.format("%s:%d", kind, self._seq),
		kind = kind,
		payload = util.copy(payload),
		status = opts.status or "pending",
		verified = false,
		-- adapter 在 stopped 事件里报的 hitBreakpointIds 累计命中次数
		hit_count = 0,
		enabled = opts.enabled ~= false,
		-- 一次性断点（运行到光标）：命中或下一次停住后由 core 自己删掉，不落盘
		temporary = opts.temporary or nil,
		origin = opts.origin, -- { bufnr, line, column } | { source = "ai" } | ...
		adapter_id = opts.adapter_id,
		session_id = opts.session_id,
		sessions = {}, -- session_id -> { status, message, adapter_id }（多会话时各会话自己的答复）
		-- 运行期由 adapter 解析出的位置（函数断点可能对应多个同名函数/位置；不持久化）
		instances = {},
		anchor = opts.anchor,
		created_at = opts.created_at,
		updated_at = opts.updated_at,
	}
	local list = self._by_kind[kind]
	if not list then
		list = {}
		self._by_kind[kind] = list
	end
	table.insert(list, bp)
	self._by_id[bp.id] = bp
	self:_bump(kind, "breakpoint.added", bp)
	return bp
end

--- adapter 在 stopped 事件里告知"命中了这些断点 id"（DAP hitBreakpointIds）。
--- 只累计计数，不改 status/enabled；没有认领到的 id 静默忽略（可能是 adapter 自己造的）。
---@param adapter_ids any[]
---@param opts table? { session_id:string? }
function Store:hit(adapter_ids, opts)
	opts = opts or {}
	if type(adapter_ids) ~= "table" then
		return {}
	end
	local function matches(bp, id)
		if bp.adapter_id == id then
			return true
		end
		for _, st in pairs(bp.sessions or {}) do
			if st.adapter_id == id then
				return true
			end
		end
		for _, it in ipairs(bp.instances or {}) do
			if it.adapter_id == id then
				return true
			end
		end
		return false
	end
	local hit = {}
	for _, id in ipairs(adapter_ids) do
		local found
		for _, list in pairs(self._by_kind) do
			for _, bp in ipairs(list) do
				if matches(bp, id) then
					found = bp
					break
				end
			end
			if found then
				break
			end
		end
		if found then
			local key = opts.session_id or ""
			local buckets = self._hit_sessions[found.id]
			if not buckets then
				buckets = {}
				self._hit_sessions[found.id] = buckets
			end
			buckets[key] = (buckets[key] or 0) + 1
			found.hit_count = (found.hit_count or 0) + 1
			found.last_hit = {
				adapter_id = id,
				session_id = opts.session_id,
				at = os.time(),
			}
			-- 被命中的断点一定是已绑定：adapter 可能只说 provisional/unbound 而不再发事件
			if opts.session_id then
				self:set_status(found.id, "verified", nil, {
					session_id = opts.session_id,
					adapter_id = id,
				})
			elseif found.status ~= "verified" then
				self:set_status(found.id, "verified", nil)
			end
			table.insert(hit, found)
			self:_bump(found.kind, "breakpoint.hit", found)
		end
	end
	return hit
end

--- 记录/更新断点在 adapter 侧解析出的一个位置实例（函数断点同名多位置等）。
--- 仅运行期信息，不持久化。
---@param id string breakpoint id
---@param inst table { session_id?, adapter_id?, source?, line?, verified?, message? }
function Store:add_instance(id, inst)
	local bp = self._by_id[id]
	if not bp or type(inst) ~= "table" then
		return nil
	end
	bp.instances = bp.instances or {}
	local function same(it)
		if inst.adapter_id ~= nil and it.adapter_id ~= nil then
			return it.adapter_id == inst.adapter_id
		end
		local ap = type(it.source) == "table" and it.source.path or nil
		local bp_path = type(inst.source) == "table" and inst.source.path or nil
		return ap == bp_path and it.line == inst.line and it.session_id == inst.session_id
	end
	local found
	for _, it in ipairs(bp.instances) do
		if same(it) then
			found = it
			break
		end
	end
	if found then
		found.session_id = inst.session_id or found.session_id
		found.adapter_id = inst.adapter_id or found.adapter_id
		found.source = inst.source or found.source
		found.line = inst.line or found.line
		found.verified = inst.verified
		found.message = inst.message
	else
		table.insert(bp.instances, {
			session_id = inst.session_id,
			adapter_id = inst.adapter_id,
			source = inst.source,
			line = inst.line,
			verified = inst.verified,
			message = inst.message,
		})
	end
	bp.updated_at = os.time()
	self:_bump(bp.kind, "breakpoint.runtime", bp)
	return bp
end

--- 把本次停住时的栈顶位置写入命中记录（UI 显示 "last hit at path:line"）。
function Store:set_hit_location(session_id, frame)
	if type(frame) ~= "table" then
		return 0
	end
	local count = 0
	for _, bp in pairs(self._by_id) do
		local lh = bp.last_hit
		if lh and (session_id == nil or lh.session_id == session_id) then
			if type(frame.source) == "table" and frame.source.path then
				lh.path = frame.source.path
			end
			lh.line = frame.line
			lh.name = frame.name
			if lh.adapter_id ~= nil then
				for _, it in ipairs(bp.instances or {}) do
					if it.adapter_id == lh.adapter_id then
						it.last_hit = true
					end
				end
			end
			count = count + 1
			self:_bump(bp.kind, "breakpoint.runtime", bp)
		end
	end
	return count
end

--- 继续运行/会话结束时清掉 last_hit 标记（instances 保留到会话结束/下次协商）。
function Store:clear_last_hit(session_id)
	for _, bp in pairs(self._by_id) do
		local lh = bp.last_hit
		if lh and (session_id == nil or lh.session_id == session_id) then
			bp.last_hit = nil
			for _, it in ipairs(bp.instances or {}) do
				it.last_hit = nil
			end
			self:_bump(bp.kind, "breakpoint.runtime", bp)
		end
	end
end

--- 清掉命中次数：给定 session_id 只清该会话的记账，nil 清空全部。
--- 继续运行/单步不清（同一会话内累计）；停止/关闭/新启动时清。
function Store:clear_hits(session_id)
	for _, bp in pairs(self._by_id) do
		local buckets = self._hit_sessions[bp.id]
		local changed = false
		if session_id ~= nil then
			local n = buckets and buckets[session_id]
			if n then
				buckets[session_id] = nil
				bp.hit_count = math.max(0, (bp.hit_count or 0) - n)
				changed = true
			end
		else
			if (bp.hit_count or 0) > 0 or (buckets and next(buckets) ~= nil) then
				changed = true
			end
			bp.hit_count = 0
			self._hit_sessions[bp.id] = {}
		end
		if changed then
			self:_bump(bp.kind, "breakpoint.runtime", bp)
		end
	end
end

function Store:_same(bp, payload)
	return util.deep_equal(bp.payload, payload)
end

function Store:get(id)
	return self._by_id[id]
end

---@param kind string?
---@param filter fun(bp):boolean?
---@return dap_core.Breakpoint[]
function Store:list(kind, filter)
	local out = {}
	local kinds = kind and { kind } or util.keys(self._by_kind)
	for _, k in ipairs(kinds) do
		for _, bp in ipairs(self._by_kind[k] or {}) do
			if not filter or filter(bp) then
				table.insert(out, bp)
			end
		end
	end
	return out
end

--- 按注册表分组返回：group_key -> { bp }
--- 只包含 enabled 的断点：禁用语义 = 不下发给 adapter
function Store:by_group(registry)
	local out = {}
	for _, d in ipairs(registry:kinds()) do
		local g = out[d.group_key]
		if not g then
			g = {}
			out[d.group_key] = g
		end
		for _, bp in ipairs(self._by_kind[d.name] or {}) do
			if bp.enabled then
				table.insert(g, bp)
			end
		end
	end
	return out
end

--- 落在某个锚点上的断点。给 toggle/UI 用：读操作，不改状态。
--- kind 为空时跨所有类型（UI 想知道"这一行有几个断点"）；指定 kind 时只比同类型
--- （source 与 column 在同一行会同时命中，所以写操作必须指定 kind）。
---@param anchor table
---@param kind string?
---@return dap_core.Breakpoint[]
function Store:at(anchor, kind)
	local out = {}
	local registry = self._registry
	if not registry then
		return out
	end
	for _, bp in ipairs(self:list(kind)) do
		local d = registry:get(bp.kind)
		if d and d.matches and d.matches(bp.payload, anchor) then
			table.insert(out, bp)
		end
	end
	table.sort(out, function(a, b)
		return tostring(a.id) < tostring(b.id)
	end)
	return out
end

---@param id string
---@param patch table  payload 字段的浅合并
---@param id string
---@param patch table  payload 字段的浅合并
---@param unset string[]? 要移除的 payload 字段（清空条件这种，不能靠假值表达）
function Store:patch(id, patch, unset)
	local bp = self._by_id[id]
	if not bp then
		return nil, Err.new("unknown_breakpoint", "no breakpoint with id " .. tostring(id))
	end
	local d = self._registry:descriptor(bp.kind)
	local next_payload = util.merge(bp.payload, patch or {})
	for _, k in ipairs(unset or {}) do
		next_payload[k] = nil
	end
	local ok, msg = d.validate(next_payload)
	if not ok then
		return nil, Err.new("invalid_payload", msg or "invalid payload", { id = id })
	end
	bp.payload = next_payload
	bp.updated_at = os.time()
	self:_bump(bp.kind, "breakpoint.updated", bp)
	return bp
end

function Store:set_enabled(id, enabled)
	local bp = self._by_id[id]
	if not bp then
		return nil, Err.new("unknown_breakpoint", "no breakpoint with id " .. tostring(id))
	end
	if bp.enabled ~= enabled then
		bp.enabled = enabled
		self:_bump(bp.kind, "breakpoint.updated", bp)
	end
	return bp
end

local RANK = { verified = 5, rejected = 4, error = 3, pending = 2, unsupported = 1 }

--- 多会话时每个会话对一个断点有自己的答复（A 会话 verified、B 会话 rejected 完全正常）。
--- 对外仍给一个聚合后的 bp.status，规则：最好的那个胜出（verified > rejected > error > pending > unsupported）。
function Store:_aggregate(bp)
	local best, best_rank = nil, -1
	local detail
	for _, st in pairs(bp.sessions or {}) do
		local r = RANK[st.status] or 0
		if r > best_rank then
			best, best_rank, detail = st.status, r, st.message
		end
	end
	if not best then
		return
	end
	if bp.status ~= best or bp.status_detail ~= detail then
		bp.status = best
		bp.verified = best == "verified"
		bp.status_detail = detail
		self:_bump(bp.kind, "breakpoint.status", bp)
	end
end

---@param opts { session_id:string?, adapter_id:string?, message:string? }?
function Store:set_status(id, status, detail, opts)
	local bp = self._by_id[id]
	if not bp then
		return nil, Err.new("unknown_breakpoint", "no breakpoint with id " .. tostring(id))
	end
	if not STATUS[status] then
		return nil, Err.new("invalid_status", "unknown status: " .. tostring(status))
	end
	local session_id = opts and opts.session_id
	if session_id then
		bp.sessions = bp.sessions or {}
		bp.sessions[session_id] = {
			status = status,
			message = detail,
			adapter_id = opts and opts.adapter_id or nil,
		}
		self:_aggregate(bp)
		return bp
	end
	-- verified 是 status 的派生布尔（UI 最爱读的字段），保持两者不会互相矛盾
	local verified = status == "verified"
	if bp.status ~= status or detail ~= nil or bp.verified ~= verified then
		bp.status = status
		bp.verified = verified
		bp.status_detail = detail
		self:_bump(bp.kind, "breakpoint.status", bp)
	end
	return bp
end

function Store:remove(id)
	local bp = self._by_id[id]
	if not bp then
		return nil
	end
	self._by_id[id] = nil
	local list = self._by_kind[bp.kind]
	for i = #list, 1, -1 do
		if list[i].id == id then
			table.remove(list, i)
		end
	end
	if #list == 0 then
		self._by_kind[bp.kind] = nil
	end
	self:_bump(bp.kind, "breakpoint.removed", bp)
	return bp
end

function Store:clear(kind)
	local kinds = kind and { kind } or util.keys(self._by_kind)
	local removed = {}
	for _, k in ipairs(kinds) do
		for _, bp in ipairs(self._by_kind[k] or {}) do
			table.insert(removed, bp)
			self._by_id[bp.id] = nil
		end
		self._by_kind[k] = nil
	end
	if #removed > 0 then
		self:_bump(kind, "breakpoint.cleared", nil)
	end
	return removed
end

--- 可序列化快照（UI / AI 读这个，不读内部表）
--- 把 adapter 的 Breakpoint 反馈写回 store。
--- adapter 是唯一知道 verified 的人；这里只做"把答案落到唯一的真值上"，
--- 不改用户意图（enabled 与 status 正交）。
---@param el table  DAP Breakpoint（{ id, verified, line, source, message }）
---@param opts { reason:string?, kind:string? }?  reason: changed|new|removed
---@return dap_core.Breakpoint? bp
function Store:reconcile(el, opts)
	opts = opts or {}
	if type(el) ~= "table" then
		return nil
	end
	local found
	if el.id ~= nil then
		for _, bp in pairs(self._by_id) do
			if bp.adapter_id == el.id then
				found = bp
				break
			end
			for _, it in ipairs(bp.instances or {}) do
				if it.adapter_id == el.id then
					found = bp
					break
				end
			end
			if found then
				break
			end
		end
	end
	if not found and type(el.source) == "table" and el.source.path and el.line then
		local kind = opts.kind or "source"
		for _, bp in ipairs(self._by_kind[kind] or {}) do
			local p = bp.payload
			if p.line == el.line and type(p.source) == "table" and p.source.path == el.source.path then
				found = bp
				break
			end
		end
	end
	if not found then
		-- 可能是别的客户端设的断点（或 adapter 自己生成的），core 不擅自认领
		return nil
	end
	if el.id ~= nil then
		found.adapter_id = el.id
	end
	if (type(el.source) == "table" and el.source.path) or el.line ~= nil then
		self:add_instance(found.id, {
			session_id = opts.session_id,
			adapter_id = el.id,
			source = el.source,
			line = el.line,
			verified = el.verified == true,
			message = el.message,
		})
	end
	found.message = el.message
	found.updated_at = os.time()
	if opts.reason == "removed" then
		-- 用户意图还在，只是 adapter 侧没了：回到 pending，下一次 flush 会重发
		found.status = "pending"
		found.verified = false
	else
		found.verified = el.verified == true
		if found.verified then
			found.status = "verified"
		elseif
			type(el.message) == "string"
			and (el.message:lower():find("provisional", 1, true) or el.message:lower():find("unbound", 1, true))
		then
			found.status = "pending"
		else
			found.status = "rejected"
		end
		if el.line and found.payload.line ~= el.line then
			-- adapter 会修正行号（例如停在函数体第一行）；payload 是唯一真值
			found.payload.line = el.line
		end
	end
	self:_bump(found.kind, "breakpoint.updated", found)
	return found
end

function Store:snapshot()
	-- 所有已注册类型都出现（空的给空表）：UI 不必分支判断"这个类型存不存在"。
	local names, seen = {}, {}
	local registry = self._registry
	if registry then
		for _, d in ipairs(registry:kinds()) do
			if not seen[d.name] then
				seen[d.name] = true
				table.insert(names, d.name)
			end
		end
	end
	for _, k in ipairs(util.keys(self._by_kind)) do
		if not seen[k] then
			seen[k] = true
			table.insert(names, k)
		end
	end

	local kinds, list = {}, {}
	for _, k in ipairs(names) do
		local bucket = {}
		for _, bp in ipairs(self._by_kind[k] or {}) do
			local copy = util.copy(bp)
			table.insert(bucket, copy)
			table.insert(list, copy)
		end
		kinds[k] = bucket
	end
	return { version = self._version, kinds = kinds, list = list, count = #list }
end

--- 持久化：只导出描述符白名单内的字段（P2 的 persist）
function Store:export()
	local out = {}
	for _, d in ipairs(self._registry:kinds()) do
		local list = {}
		for _, bp in ipairs(self._by_kind[d.name] or {}) do
			table.insert(list, {
				payload = util.pick(bp.payload, d.persist),
				enabled = bp.enabled,
				origin = bp.origin,
			})
		end
		if #list > 0 then
			out[d.name] = list
		end
	end
	return out
end

---@param data table export() 的产物
---@param strict boolean? 失败是否整体报错
function Store:import(data, strict)
	local added, failed = {}, {}
	for kind, list in pairs(data or {}) do
		if self._registry:get(kind) then
			for _, item in ipairs(list) do
				local bp, err = self:add(kind, item.payload, {
					enabled = item.enabled,
					origin = item.origin,
				})
				if bp and not err then
					table.insert(added, bp)
				elseif err then
					table.insert(failed, { kind = kind, payload = item.payload, err = err })
				end
			end
		end
	end
	if strict and #failed > 0 then
		return nil, Err.new("import_failed", "some breakpoints could not be imported", { failed = failed })
	end
	return { added = added, failed = failed }
end

return M
