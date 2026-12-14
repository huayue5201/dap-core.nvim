-- dap-core/breakpoint/types/function.lua
-- 函数断点：setFunctionBreakpoints，请求元素与源码位置无关。

local util = require("dap-core.util")

return {
	name = "function",
	label = "Function Breakpoint",
	position = "named",
	scope = "global",
	request = "setFunctionBreakpoints",
	capability = "function_breakpoints",
	order = 30,
	persist = { "name", "condition", "hit_condition" },
	required = { "name" },

	validate = function(payload)
		if type(payload.name) ~= "string" or payload.name == "" then
			return false, "payload.name must be a non-empty string"
		end
		return true
	end,

	encode = function(bp)
		local p = bp.payload
		return {
			name = p.name,
			condition = util.non_empty(p.condition) and p.condition or nil,
			hitCondition = util.non_empty(p.hit_condition) and p.hit_condition or nil,
		}
	end,

	-- 不覆盖 payload.name：那是用户意图，不属于 adapter 的反馈
	decode = nil,
}
