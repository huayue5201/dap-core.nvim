-- dap-core/capabilities.lua
-- DAP 能力协商的唯一入口。
-- 字段、别名和类型来自 dap_spec.lua；这里只负责协商状态与查询语义：
--   * initialize 响应到达前，所有 supports() 都是 false（DAP 规范：缺省即不支持）；
--   * supports() 只回答布尔能力，数组/对象字段用 get()；
--   * `capabilities` 事件可以增量更新（规范允许），此处做浅合并。

local Spec = require("dap-core.dap_spec")

local M = {}

function M.field(key)
	return Spec.capability_field(key)
end

local Caps = {}
Caps.__index = Caps

---@param raw table?  initialize 响应 body.capabilities
function M.new(raw)
	return setmetatable({ _raw = raw or {}, _known = raw ~= nil }, Caps)
end

function Caps:field(key)
	return Spec.capability_field(key)
end

--- supports("function_breakpoints") 或 supports("supportsFunctionBreakpoints")
function Caps:supports(key)
	if not self._known then
		return false
	end
	local field = self:field(key)
	local meta = Spec.capability(field)
	if meta and meta.type ~= "boolean" then
		return false
	end
	return self._raw[field] == true
end

--- 取原始值（可能是 table / 数组），用于 exceptionBreakpointFilters 等
function Caps:get(key)
	return self._raw[self:field(key)]
end

--- 合并增量能力（规范中的 capabilities 事件）
function Caps:merge(raw)
	if not raw then
		return
	end
	for k, v in pairs(raw) do
		self._raw[k] = v
	end
	self._known = true
end

function Caps:raw()
	return self._raw
end

function Caps:known()
	return self._known
end

--- 回到"未协商"状态。重启会话时能力必须重新协商，否则会沿用上一个 adapter 的答案。
function Caps:reset(raw)
	self._raw = raw or {}
	self._known = raw ~= nil
end

--- 供描述符使用：返回缺失的 capability 列表（空表 = 全部可用）
function Caps:missing(keys)
	local out = {}
	for _, k in ipairs(keys or {}) do
		if not self:supports(k) then
			table.insert(out, k)
		end
	end
	return out
end

return M
