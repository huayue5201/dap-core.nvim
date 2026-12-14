-- dap-core/breakpoint/types/column.lua
-- 列断点：与 source 共用 setBreakpoints + buffer scope，因此自动进入同一个 group，
-- 由 sync 合并成一次请求（P2 的合组规则，不需要任何特殊分支）。

local util = require("dap-core.util")

return {
	name = "column",
	label = "Column Breakpoint",
	position = "source",
	scope = "buffer",
	request = "setBreakpoints",
	order = 20,
	persist = { "source", "line", "column", "condition", "hit_condition", "log_message" },
	required = { "source", "line", "column" },

	validate = function(payload)
		if type(payload.source) ~= "table" or type(payload.source.path) ~= "string" then
			return false, "payload.source.path is required"
		end
		if type(payload.line) ~= "number" or payload.line < 1 then
			return false, "payload.line must be a positive number"
		end
		if type(payload.column) ~= "number" or payload.column < 1 then
			return false, "column breakpoint requires payload.column >= 1"
		end
		return true
	end,

	encode = function(bp)
		local p = bp.payload
		return {
			line = p.line,
			column = p.column,
			condition = util.non_empty(p.condition) and p.condition or nil,
			hitCondition = util.non_empty(p.hit_condition) and p.hit_condition or nil,
			logMessage = util.non_empty(p.log_message) and p.log_message or nil,
		}
	end,

	decode = function(el, bp)
		if el.column then
			bp.payload.column = el.column
		end
	end,
}
