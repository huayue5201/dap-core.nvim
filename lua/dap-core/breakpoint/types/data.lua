-- dap-core/breakpoint/types/data.lua
-- 数据断点：两段式。先 dataBreakpointInfo 拿 dataId，再 setDataBreakpoints。
-- 这一段流程属于调用方（UI/AI）与描述符之间的约定：
--   描述符只负责 setDataBreakpoints 的编码；dataId 的获取由 intent "breakpoint.add_data"
--   在 core 的 intent 层完成（见 intent.lua），因此描述符保持纯函数。

local util = require("dap-core.util")

return {
	name = "data",
	label = "Data Breakpoint",
	position = "named",
	scope = "global",
	request = "setDataBreakpoints",
	capability = "data_breakpoints",
	order = 40,
	persist = { "data_id", "access_type", "condition", "hit_condition" },
	required = { "data_id" },

	validate = function(payload)
		if type(payload.data_id) ~= "string" or payload.data_id == "" then
			return false, "payload.data_id is required (obtain it via dataBreakpointInfo)"
		end
		local at = payload.access_type
		if at ~= nil and at ~= "read" and at ~= "write" and at ~= "readWrite" then
			return false, "payload.access_type must be read|write|readWrite"
		end
		return true
	end,

	encode = function(bp)
		local p = bp.payload
		return {
			dataId = p.data_id,
			accessType = p.access_type,
			condition = util.non_empty(p.condition) and p.condition or nil,
			hitCondition = util.non_empty(p.hit_condition) and p.hit_condition or nil,
		}
	end,

	decode = nil,
}
