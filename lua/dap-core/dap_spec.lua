-- dap-core/dap_spec.lua
-- DAP 协议元数据的唯一来源：capabilities 字段、请求、事件。
-- 新增协议特性时只改这里的表；capabilities.lua、session.lua 与测试都从同一份数据派生。

local M = {}

-- { field, alias, type }
local CAPABILITIES = {
	{ "supportsConfigurationDoneRequest", "configuration_done", "boolean" },
	{ "supportsFunctionBreakpoints", "function_breakpoints", "boolean" },
	{ "supportsConditionalBreakpoints", "conditional_breakpoints", "boolean" },
	{ "supportsHitConditionalBreakpoints", "hit_conditional_breakpoints", "boolean" },
	{ "supportsEvaluateForHovers", "evaluate_for_hovers", "boolean" },
	{ "supportsStepBack", "step_back", "boolean" },
	{ "supportsSetVariable", "set_variable", "boolean" },
	{ "supportsSetExpression", "set_expression", "boolean" },
	{ "supportsRestartRequest", "restart_request", "boolean" },
	{ "supportsExceptionInfoRequest", "exception_info", "boolean" },
	{ "supportTerminateDebuggee", "terminate_debuggee", "boolean" },
	{ "supportSuspendDebuggee", "suspend_debuggee", "boolean" },
	{ "supportsDelayedStackTraceLoading", "delayed_stack_trace_loading", "boolean" },
	{ "supportsLoadedSourcesRequest", "loaded_sources", "boolean" },
	{ "supportsLogPoints", "log_points", "boolean" },
	{ "supportsTerminateThreadsRequest", "terminate_threads", "boolean" },
	{ "supportsTerminateRequest", "terminate_request", "boolean" },
	{ "supportsDataBreakpoints", "data_breakpoints", "boolean" },
	{ "supportsReadMemoryRequest", "read_memory", "boolean" },
	{ "supportsWriteMemoryRequest", "write_memory", "boolean" },
	{ "supportsDisassembleRequest", "disassemble", "boolean" },
	{ "supportsCancelRequest", "cancel", "boolean" },
	{ "supportsBreakpointLocationsRequest", "breakpoint_locations", "boolean" },
	{ "supportsClipboardContext", "clipboard_context", "boolean" },
	{ "supportsSteppingGranularity", "stepping_granularity", "boolean" },
	{ "supportsInstructionBreakpoints", "instruction_breakpoints", "boolean" },
	{ "supportsExceptionFilterOptions", "exception_filter_options", "boolean" },
	{ "supportsExceptionOptions", "exception_options", "boolean" },
	{ "supportsSingleThreadExecutionRequests", "single_thread_execution", "boolean" },
	{ "supportsCompletionsRequest", "completions", "boolean" },
	{ "supportsModulesRequest", "modules", "boolean" },
	{ "supportsStepInTargetsRequest", "step_in_targets", "boolean" },
	{ "supportsGotoTargetsRequest", "goto_targets", "boolean" },
	{ "supportsSourceRequest", "source_request", "boolean" },
	{ "supportsSourceMap", "source_map", "boolean" },
	{ "supportsLocationsRequest", "locations", "boolean" },
	{ "supportsValueFormattingOptions", "value_formatting", "boolean" },
	{ "supportsMemoryReferences", "memory_references", "boolean" },
	{ "supportsProgressReporting", "progress_reporting", "boolean" },
	{ "supportsInvalidatedEvent", "invalidated_event", "boolean" },
	{ "supportsMemoryEvent", "memory_event", "boolean" },
	{ "supportsANSIStyling", "ansi_styling", "boolean" },
	{ "supportsColumnBreakpoints", "column_breakpoints", "boolean" },
	{ "exceptionBreakpointFilters", "exception_filters", "ExceptionBreakpointsFilter[]" },
	{ "completionTriggerCharacters", "completion_trigger_characters", "string[]" },
	{ "additionalModuleColumns", "additional_module_columns", "ColumnDescriptor[]" },
	{ "supportedChecksumAlgorithms", "supported_checksum_algorithms", "ChecksumAlgorithm[]" },
}

M.CAPABILITIES = {}
M.CAPABILITY_BY_FIELD = {}
M.CAPABILITY_ALIAS = {}

for _, row in ipairs(CAPABILITIES) do
	local capability = { field = row[1], alias = row[2], type = row[3] }
	table.insert(M.CAPABILITIES, capability)
	M.CAPABILITY_BY_FIELD[capability.field] = capability
	M.CAPABILITY_ALIAS[capability.alias] = capability.field
end

-- 请求：command 是 DAP 协议名；wrapper 是 Session 便捷方法，query 是公开查询名。
-- 没有 wrapper/query 的请求仍可通过 Session:request 或 dap.query("request", ...) 发送。
M.REQUESTS = {
	{ command = "initialize" },
	{ command = "launch" },
	{ command = "attach" },
	{ command = "restart", wrapper = "restart", capability = "restart_request" },
	{ command = "disconnect" },
	{ command = "terminate" },
	{
		command = "breakpointLocations",
		wrapper = "breakpoint_locations",
		query = "breakpoint_locations",
		capability = "breakpoint_locations",
	},
	{ command = "setBreakpoints" },
	{ command = "setFunctionBreakpoints", capability = "function_breakpoints" },
	{ command = "setExceptionBreakpoints" },
	{ command = "setDataBreakpoints", capability = "data_breakpoints" },
	{ command = "setInstructionBreakpoints", capability = "instruction_breakpoints" },
	{
		command = "dataBreakpointInfo",
		wrapper = "data_breakpoint_info",
		query = "data_breakpoint_info",
		capability = "data_breakpoints",
	},
	{ command = "configurationDone", capability = "configuration_done" },
	{ command = "threads", wrapper = "threads", query = "threads" },
	{ command = "stackTrace", wrapper = "stack_trace", query = "stack_trace" },
	{ command = "scopes", wrapper = "scopes", query = "scopes" },
	{ command = "variables", wrapper = "variables", query = "variables" },
	{ command = "setVariable", wrapper = "set_variable", query = "set_variable", capability = "set_variable" },
	{ command = "setExpression", wrapper = "set_expression", query = "set_expression", capability = "set_expression" },
	{ command = "source", wrapper = "source", query = "source", capability = "source_request" },
	{ command = "loadedSources", wrapper = "loaded_sources", query = "loaded_sources", capability = "loaded_sources" },
	{ command = "modules", wrapper = "modules", query = "modules", capability = "modules" },
	{ command = "evaluate", wrapper = "evaluate", query = "evaluate" },
	{ command = "next", wrapper = "step" },
	{ command = "stepIn", wrapper = "step" },
	{ command = "stepOut", wrapper = "step" },
	{ command = "stepBack", wrapper = "step", capability = "step_back" },
	{ command = "reverseContinue", wrapper = "step", capability = "step_back" },
	{
		command = "stepInTargets",
		wrapper = "step_in_targets",
		query = "step_in_targets",
		capability = "step_in_targets",
	},
	{ command = "goto", wrapper = "goto_request", query = "goto" },
	{ command = "gotoTargets", wrapper = "goto_targets", query = "goto_targets", capability = "goto_targets" },
	{ command = "continue", wrapper = "continue" },
	{ command = "pause", wrapper = "pause" },
	{ command = "completions", wrapper = "completions", query = "completions", capability = "completions" },
	{ command = "exceptionInfo", wrapper = "exception_info", query = "exception_info", capability = "exception_info" },
	{ command = "readMemory", wrapper = "read_memory", query = "read_memory", capability = "read_memory" },
	{ command = "writeMemory", wrapper = "write_memory", query = "write_memory", capability = "write_memory" },
	{ command = "disassemble", wrapper = "disassemble", query = "disassemble", capability = "disassemble" },
	{ command = "cancel", capability = "cancel" },
	{ command = "locations", wrapper = "locations", query = "locations", capability = "locations" },
	{ command = "terminateThreads", capability = "terminate_threads" },
	{ command = "runInTerminal", direction = "reverse" },
	{ command = "startDebugging", direction = "reverse" },
}

M.REQUESTS_BY_COMMAND = {}
for _, request in ipairs(M.REQUESTS) do
	request.direction = request.direction or "client"
	M.REQUESTS_BY_COMMAND[request.command] = request
end

-- 事件：handled = true 表示 session.lua 有专门的状态维护/载荷归一化；
-- 其余标准事件仍通过 session.event 与 session.event.<name> 泛化透传。
M.EVENTS = {
	{ event = "initialized", handled = true },
	{ event = "stopped", handled = true },
	{ event = "continued", handled = true },
	{ event = "exited", handled = true },
	{ event = "terminated", handled = true },
	{ event = "thread", handled = true },
	{ event = "output", handled = true },
	{ event = "breakpoint", handled = true },
	{ event = "capabilities", handled = true },
	{ event = "progressStart", handled = true },
	{ event = "progressUpdate", handled = true },
	{ event = "progressEnd", handled = true },
	{ event = "module", handled = false },
	{ event = "loadedSource", handled = false },
	{ event = "process", handled = false },
	{ event = "invalidated", handled = false },
	{ event = "memory", handled = false },
}

M.EVENTS_BY_NAME = {}
for _, event in ipairs(M.EVENTS) do
	M.EVENTS_BY_NAME[event.event] = event
end

--- 把短名或标准字段都归一化成 DAP 标准字段名。
function M.capability_field(key)
	return M.CAPABILITY_ALIAS[key] or key
end

--- capabilities 字段的元数据（未知字段返回 nil）。
function M.capability(key)
	return M.CAPABILITY_BY_FIELD[M.capability_field(key)]
end

function M.request(command)
	return M.REQUESTS_BY_COMMAND[command]
end

function M.event(name)
	return M.EVENTS_BY_NAME[name]
end

return M
