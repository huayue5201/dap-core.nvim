-- dap-core/breakpoint/registry.lua
-- 断点类型注册表。
--
-- 这是 P2 原则的落地点：新增断点类型 = 注册一个描述符，不修改 core。
-- 描述符决定：发哪个 DAP 请求、元素怎么编解码、需要哪个 capability、
-- 是否与别的类型合并成同一个请求（同 request + 同 scope 自动合组）。

local Err = require("dap-core.error")

local M = {}

local Registry = {}
Registry.__index = Registry

local POSITIONS = { source = true, named = true, address = true, none = true }
local SCOPES = { buffer = true, global = true }

local function check_fn(name, fn)
	if fn ~= nil and type(fn) ~= "function" then
		error(Err.new("invalid_descriptor", "descriptor." .. name .. " must be a function"), 3)
	end
end

local function normalize(name, d)
	if type(d) ~= "table" then
		error(Err.new("invalid_descriptor", "descriptor must be a table", { name = name }), 3)
	end
	if type(d.request) ~= "string" then
		error(Err.new("invalid_descriptor", "descriptor.request is required", { name = name }), 3)
	end
	local position = d.position or "none"
	if not POSITIONS[position] then
		error(Err.new("invalid_descriptor", "bad position: " .. tostring(position), { name = name }), 3)
	end
	local scope = d.scope or (position == "source" and "buffer" or "global")
	if not SCOPES[scope] then
		error(Err.new("invalid_descriptor", "bad scope: " .. tostring(scope), { name = name }), 3)
	end
	if scope == "buffer" and position ~= "source" then
		error(Err.new("invalid_descriptor", "buffer-scoped kind must be positional (source)", { name = name }), 3)
	end
	check_fn("encode", d.encode)
	-- 锚点解析：编辑器的位置 → payload；反向：payload 是否落在这个位置。
	-- 有这两个函数，UI 才能在不认识断点类型的前提下建断点（见 DESIGN.md P2）。
	check_fn("from_anchor", d.from_anchor)
	check_fn("matches", d.matches)
	check_fn("decode", d.decode)
	-- 组级形状：有的 DAP 请求不是"每断点一个元素"（如 setExceptionBreakpoints 只要 filters）
	-- payload(entries, opts) -> 请求参数；opts = { scope_key, caps }
	check_fn("payload", d.payload)
	check_fn("validate", d.validate)
	if d.available ~= nil and type(d.available) ~= "function" then
		error(Err.new("invalid_descriptor", "descriptor.available must be a function"), 3)
	end
	local persist = d.persist or {}
	if type(persist) ~= "table" then
		error(Err.new("invalid_descriptor", "descriptor.persist must be a string list"), 3)
	end
	return {
		name = name,
		label = d.label or name,
		position = position,
		scope = scope,
		request = d.request,
		capability = d.capability,
		modifiers = d.modifiers,
		-- batch = 响应不是逐条对应（成功即视为全部生效）
		batch = d.batch == true,
		payload = d.payload,
		encode = d.encode or function(bp)
			return bp.payload
		end,
		decode = d.decode,
		validate = d.validate or function()
			return true
		end,
		available = d.available,
		from_anchor = d.from_anchor,
		matches = d.matches,
		persist = persist,
		required = d.required or {},
		-- 同 request + 同 scope 的 kind 合并成一个 DAP 请求（column 与 source 即此例）
		group_key = d.request .. "::" .. scope,
		-- 仅用于展示/排序
		order = d.order or 100,
	}
end

function M.new()
	return setmetatable({ _kinds = {}, _by_group = {} }, Registry)
end

function Registry:register(name, descriptor)
	if type(name) ~= "string" or name == "" then
		error(Err.new("invalid_descriptor", "kind name must be a non-empty string"), 2)
	end
	if self._kinds[name] then
		error(Err.new("duplicate_kind", "kind already registered: " .. name), 2)
	end
	local d = normalize(name, descriptor)
	self._kinds[name] = d
	local g = self._by_group[d.group_key]
	if not g then
		g = {}
		self._by_group[d.group_key] = g
	end
	table.insert(g, d)
	table.sort(g, function(a, b)
		if a.order ~= b.order then
			return a.order < b.order
		end
		return a.name < b.name
	end)
	return d
end

function Registry:get(name)
	return self._kinds[name]
end

function Registry:descriptor(name)
	local d = self._kinds[name]
	if not d then
		error(Err.new("unknown_kind", "unknown breakpoint kind: " .. tostring(name)), 2)
	end
	return d
end

function Registry:kinds()
	local out = {}
	for _, d in pairs(self._kinds) do
		table.insert(out, d)
	end
	table.sort(out, function(a, b)
		if a.order ~= b.order then
			return a.order < b.order
		end
		return a.name < b.name
	end)
	return out
end

---@return { key:string, request:string, scope:string, kinds:dap_core.BreakpointKind[] }[]
function Registry:groups()
	local out = {}
	for key, kinds in pairs(self._by_group) do
		local payload_fn
		for _, d in ipairs(kinds) do
			if d.payload then
				payload_fn = d.payload
				break
			end
		end
		table.insert(out, {
			key = key,
			request = kinds[1].request,
			scope = kinds[1].scope,
			kinds = kinds,
			-- 组级钩子：优先用第一个声明了它的类型
			payload_fn = payload_fn,
			batch = kinds[1].batch,
		})
	end
	table.sort(out, function(a, b)
		return a.key < b.key
	end)
	return out
end

function Registry:group_of(kind)
	local d = self._kinds[kind]
	return d and d.group_key or nil
end

--- 编辑器锚点 → 候选断点类型。
--- anchor = { path, line, column, name, address, instruction_reference, data_id, bufnr }
--- 返回按 order 排序的候选；第一个即"默认类型"（同一位置默认建哪种断点）。
---@return { kind:string, label:string, payload:table, order:number }[]
function Registry:candidates(anchor, caps)
	local out = {}
	for _, d in ipairs(self:kinds()) do
		if d.from_anchor and self:enabled_for(d.name, caps) then
			local ok, payload = pcall(d.from_anchor, anchor)
			if ok and type(payload) == "table" then
				table.insert(out, { kind = d.name, label = d.label, payload = payload, order = d.order })
			end
		end
	end
	return out
end

--- 该类型在当前能力下是否可用
function Registry:enabled_for(kind, caps)
	local d = self._kinds[kind]
	if not d then
		return false
	end
	-- capabilities 未知（initialize 之前）时不预判：本地意图先记下来，
	-- 真正不支持会在 sync 阶段被跳过（DESIGN.md P4：capability 只影响协商，不影响真值）
	if caps and type(caps.known) == "function" and caps:known() == false then
		return true
	end
	if d.capability and caps and not caps:supports(d.capability) then
		return false
	end
	if d.available and not d.available(caps) then
		return false
	end
	return true
end

--- 返回当前能力下缺失的 capability 列表（kind 自身 + 断点上实际用到的 modifier）。
--- 空表 = 全部可用；caps 未知时视为可用（本地意图优先，sync 再标记）。
---@param kind string
---@param payload table?
---@param caps table?
---@return string[]
function Registry:missing_for(kind, payload, caps)
	local out = {}
	local d = self._kinds[kind]
	if not d then
		return out
	end
	if caps and type(caps.known) == "function" and caps:known() == true then
		if d.capability and not caps:supports(d.capability) then
			out[#out + 1] = require("dap-core.capabilities").ALIAS[d.capability] or d.capability
		end
		if d.modifiers and type(payload) == "table" then
			for field, cap in pairs(d.modifiers) do
				local v = payload[field]
				if v ~= nil and v ~= "" and not caps:supports(cap) then
					out[#out + 1] = require("dap-core.capabilities").ALIAS[cap] or cap
				end
			end
		end
	end
	return out
end

return M
