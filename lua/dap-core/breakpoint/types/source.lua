-- dap-core/breakpoint/types/source.lua
-- 源码行断点。core 自带的唯一"基础"类型：其他位置型类型都可以与它合组。
-- 注意 payload 用 snake_case（内部规范），DAP 用 camelCase，转换只在这里发生。

local util = require("dap-core.util")

return {
	name = "source",
	modifiers = {
		condition = "conditional_breakpoints",
		hit_condition = "hit_conditional_breakpoints",
		log_message = "log_points",
	},
	label = "Source Breakpoint",
	position = "source",
	scope = "buffer",
	request = "setBreakpoints",
	order = 10,
	persist = { "source", "line", "column", "condition", "hit_condition", "log_message" },
	required = { "source", "line" },

	---@param payload table
	---@return boolean, string?
	validate = function(payload)
		if type(payload.source) ~= "table" or type(payload.source.path) ~= "string" then
			return false, "payload.source.path is required"
		end
		if type(payload.line) ~= "number" or payload.line < 1 then
			return false, "payload.line must be a positive number"
		end
		if payload.column ~= nil and (type(payload.column) ~= "number" or payload.column < 1) then
			return false, "payload.column must be a positive number"
		end
		return true
	end,

	-- 光标/位置锚点 → payload。列信息由 column 类型负责，这里刻意丢弃：
	-- "在这一行下断点"默认语义就是行断点。
	from_anchor = function(a)
		if type(a) ~= "table" or type(a.path) ~= "string" or type(a.line) ~= "number" then
			return nil
		end
		return { source = { path = a.path }, line = a.line }
	end,

	matches = function(p, a)
		return type(p.source) == "table" and p.source.path == a.path and p.line == a.line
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
		if el.line then
			bp.payload.line = el.line
		end
	end,
}
