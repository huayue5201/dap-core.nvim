-- dap-core/breakpoint/types/function.lua
-- 函数断点：setFunctionBreakpoints，请求元素与源码位置无关。

local util = require("dap-core.util")

return {
	name = "function",
	modifiers = {
		condition = "conditional_breakpoints",
		hit_condition = "hit_conditional_breakpoints",
		log_message = "log_points",
	},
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

	-- 函数断点无法从源码行推导（要符号解析），只有锚点自带名字时才成立。
	from_anchor = function(a)
		if type(a) ~= "table" or type(a.name) ~= "string" or a.name == "" then
			return nil
		end
		return { name = a.name }
	end,

	matches = function(p, a)
		return type(a) == "table" and p.name ~= nil and p.name == a.name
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
