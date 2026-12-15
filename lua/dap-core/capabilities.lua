-- dap-core/capabilities.lua
-- DAP 能力协商的唯一入口。
-- 设计要点：
--   * initialize 响应到达前，所有 supports() 都是 false（DAP 规范：缺省即不支持）；
--   * 支持别名（"function_breakpoints" → "supportsFunctionBreakpoints"），
--     让断点描述符只写短名字；
--   * `capabilities` 事件可以增量更新（规范允许），此处做浅合并。

local M = {}

local ALIAS = {
	configuration_done = "supportsConfigurationDoneRequest",
	conditional_breakpoints = "supportsConditionalBreakpoints",
	hit_conditional_breakpoints = "supportsHitConditionalBreakpoints",
	log_points = "supportsLogPoints",
	function_breakpoints = "supportsFunctionBreakpoints",
	column_breakpoints = "supportsColumnBreakpoints",
	data_breakpoints = "supportsDataBreakpoints",
	instruction_breakpoints = "supportsInstructionBreakpoints",
	breakpoint_locations = "supportsBreakpointLocationsRequest",
	exception_filters = "exceptionBreakpointFilters",
	exception_options = "supportsExceptionOptions",
	exception_filter_options = "supportsExceptionFilterOptions",
	terminate_request = "supportsTerminateRequest",
	restart_request = "supportsRestartRequest",
	set_variable = "supportsSetVariable",
	set_expression = "supportsSetExpression",
	completions = "supportsCompletionsRequest",
	goto_targets = "supportsGotoTargetsRequest",
	step_in_targets = "supportsStepInTargetsRequest",
	modules = "supportsModulesRequest",
	source_request = "supportsSourceRequest",
	source_map = "supportsSourceMap",
	disassemble = "supportsDisassembleRequest",
	read_memory = "supportsReadMemoryRequest",
	write_memory = "supportsWriteMemoryRequest",
	exception_info = "supportsExceptionInfoRequest",
	breakpoint_locations = "supportsBreakpointLocationsRequest",
	evaluate_for_hovers = "supportsEvaluateForHovers",
	stepping_granularity = "supportsSteppingGranularity",
	delayed_stack_trace_loading = "supportsDelayedStackTraceLoading",
	loaded_sources = "supportsLoadedSourcesRequest",
	suspend_debuggee = "supportsSuspendDebuggee",
	terminate_debuggee = "supportsTerminateDebuggee",
	value_formatting = "supportsValueFormattingOptions",
	step_back = "supportsStepBack",
	reverse_continue = "supportsReverseContinue",
}

M.ALIAS = ALIAS

local Caps = {}
Caps.__index = Caps

---@param raw table?  initialize 响应 body.capabilities
function M.new(raw)
	return setmetatable({ _raw = raw or {}, _known = raw ~= nil }, Caps)
end

function Caps:field(key)
	return ALIAS[key] or key
end

--- supports("function_breakpoints") 或 supports("supportsFunctionBreakpoints")
function Caps:supports(key)
	if not self._known then
		return false
	end
	return self._raw[self:field(key)] == true
end

--- 取原始值（可能是 table / 数字），用于 exceptionBreakpointFilters 等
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
