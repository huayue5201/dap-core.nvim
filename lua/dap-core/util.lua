-- dap-core/util.lua
-- 纯 Lua 工具。不依赖 vim，便于单测。

local M = {}

---@param v any
---@return boolean
function M.non_empty(v)
	if v == nil then
		return false
	end
	if type(v) == "string" then
		return v ~= ""
	end
	if type(v) == "table" then
		return next(v) ~= nil
	end
	return true
end

function M.copy(v, seen)
	if type(v) ~= "table" then
		return v
	end
	seen = seen or {}
	if seen[v] then
		return seen[v]
	end
	local out = {}
	seen[v] = out
	for k, val in pairs(v) do
		out[k] = M.copy(val, seen)
	end
	return out
end

local counter = 0
--- 短 id：单调递增 + 时间前缀，便于日志中排序，但不要求全局唯一性保证
function M.uid(prefix)
	counter = counter + 1
	return string.format("%s-%d-%d", prefix or "bp", os.time(), counter)
end

--- 是否是“纯数组”（空表算数组：传给 adapter 的 breakpoints 必须编码成 []）
function M.is_array(t)
	local n = 0
	for k in pairs(t) do
		if type(k) ~= "number" then
			return false
		end
		n = n + 1
	end
	return n == #t
end

function M.keys(t)
	local out = {}
	for k in pairs(t) do
		table.insert(out, k)
	end
	table.sort(out, function(a, b)
		return tostring(a) < tostring(b)
	end)
	return out
end

--- 只取白名单字段（用于持久化与 DAP payload 裁剪）
function M.pick(t, fields)
	local out = {}
	for _, f in ipairs(fields) do
		if t[f] ~= nil then
			out[f] = t[f]
		end
	end
	return out
end

--- 浅合并，b 覆盖 a；不修改入参
function M.merge(a, b)
	local out = {}
	for k, v in pairs(a or {}) do
		out[k] = v
	end
	for k, v in pairs(b or {}) do
		out[k] = v
	end
	return out
end

--- 深比较（payload 里可能有嵌套表，如 source = { path = ... }）
function M.deep_equal(a, b)
	if a == b then
		return true
	end
	if type(a) ~= "table" or type(b) ~= "table" then
		return false
	end
	for k, v in pairs(a) do
		if not M.deep_equal(v, b[k]) then
			return false
		end
	end
	for k in pairs(b) do
		if a[k] == nil then
			return false
		end
	end
	return true
end

function M.starts_with(s, prefix)
	return s:sub(1, #prefix) == prefix
end

return M
