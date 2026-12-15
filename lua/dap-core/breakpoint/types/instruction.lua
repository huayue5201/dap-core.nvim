-- dap-core/breakpoint/types/instruction.lua
-- 硬件/指令断点：setInstructionBreakpoints。
-- 位置语义是 address（instructionReference + offset），与源码无关，
-- 因此 scope = global：整表替换语义天然正确。

local util = require("dap-core.util")

return {
	name = "instruction",
	modifiers = {
		condition = "conditional_breakpoints",
		hit_condition = "hit_conditional_breakpoints",
	},
	label = "Instruction Breakpoint",
	position = "address",
	scope = "global",
	request = "setInstructionBreakpoints",
	capability = "instruction_breakpoints",
	order = 50,
	persist = { "instruction_reference", "offset", "condition", "hit_condition" },
	required = { "instruction_reference" },

	validate = function(payload)
		if type(payload.instruction_reference) ~= "string" or payload.instruction_reference == "" then
			return false, "payload.instruction_reference is required"
		end
		if payload.offset ~= nil and type(payload.offset) ~= "number" then
			return false, "payload.offset must be a number"
		end
		return true
	end,

	-- 地址来自反汇编视图；anchor.address 是简写
	from_anchor = function(a)
		if type(a) ~= "table" then
			return nil
		end
		local ref = a.instruction_reference or a.address
		if type(ref) ~= "string" or ref == "" then
			return nil
		end
		return { instruction_reference = ref }
	end,

	matches = function(p, a)
		if type(a) ~= "table" then
			return false
		end
		local ref = a.instruction_reference or a.address
		return p.instruction_reference ~= nil and p.instruction_reference == ref
	end,

	encode = function(bp)
		local p = bp.payload
		return {
			instructionReference = p.instruction_reference,
			offset = p.offset,
			condition = util.non_empty(p.condition) and p.condition or nil,
			hitCondition = util.non_empty(p.hit_condition) and p.hit_condition or nil,
		}
	end,

	decode = nil,
}
