-- dap-core/error.lua
-- 结构化错误：core 内部与对外一律传 table，不传字符串。
-- 理由：调用方（UI / AI / 测试）需要按 code 分支，字符串匹配是脆弱的。

local M = {}

local function render(v)
	if type(v) ~= "table" then
		return tostring(v)
	end
	local parts = {}
	for _, k in
		ipairs((function()
			local ks = {}
			for kk in pairs(v) do
				table.insert(ks, kk)
			end
			table.sort(ks, function(a, b)
				return tostring(a) < tostring(b)
			end)
			return ks
		end)())
	do
		table.insert(parts, tostring(k) .. "=" .. render(v[k]))
	end
	return "{" .. table.concat(parts, ", ") .. "}"
end

local mt = {
	__tostring = function(e)
		local s = string.format("[%s] %s", e.code, e.message)
		if e.detail then
			s = s .. " :: " .. render(e.detail)
		end
		return s
	end,
}

---@param code string   机器可读，如 "invalid_intent" / "illegal_transition"
---@param message string 人类可读
---@param detail table?  附加上下文
function M.new(code, message, detail)
	return setmetatable({ __dap_core_error = true, code = code, message = message, detail = detail }, mt)
end

function M.is(e)
	return type(e) == "table" and e.__dap_core_error == true
end

--- 断言失败即抛结构化错误（用于内部不变量）
function M.assert(cond, code, message, detail)
	if not cond then
		error(M.new(code, message, detail), 2)
	end
end

return M
