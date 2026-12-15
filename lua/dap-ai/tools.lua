-- dap-ai/tools.lua
-- 把 core 的意图集合投影成"工具描述"，给模型/外部 agent 看。
--
-- 关键点：工具列表不是手写的第二个真相源，它**必须**与 intent.TYPES 一致。
-- 这里只补人类可读的描述和参数类型；漏掉一个意图会有测试失败（spec_ai_tools）。

local M = {}

--- 意图 → { desc, params = { [name] = { type, desc, required? } }, example }
local META = {
	["breakpoint.add_at"] = {
		desc = "Create a breakpoint at an editor anchor. anchor is {path, line}, optionally column/name/address/data_id; if kind is omitted the default kind for that location is used.",
		params = {
			anchor = { type = "table", desc = "Anchor: {path, line} or {path, line, column} or {filter=...}" },
			kind = { type = "string", desc = "Breakpoint kind, see core.breakpoint_kinds" },
			payload = { type = "table", desc = "Extra payload (condition/hit_condition/log_message/expression)" },
		},
		example = {
			type = "breakpoint.add_at",
			anchor = { path = "t.py", line = 12 },
			payload = { condition = "i % 3 == 0" },
		},
	},
	["breakpoint.toggle_at"] = {
		desc = "Add at anchor if absent, enable if present, delete if enabled. This is what a UI click does.",
		params = {
			anchor = { type = "table", desc = "Same as breakpoint.add_at" },
			kind = { type = "string", desc = "Breakpoint kind" },
			payload = { type = "table", desc = "Payload to attach when creating" },
		},
	},
	["breakpoint.add"] = {
		desc = "Create a breakpoint directly from kind + payload (bypassing anchors; for non-line kinds such as function/data/instruction).",
		params = {
			kind = { type = "string", desc = "Breakpoint kind" },
			payload = { type = "table", desc = "Payload for that kind" },
		},
	},
	["breakpoint.patch"] = {
		desc = "Patch a breakpoint payload (condition/hit_condition/logpoint). Put removed fields in unset; empty strings do not delete them.",
		params = {
			id = { type = "string", desc = "Breakpoint id" },
			payload = { type = "table", desc = "Fields to merge" },
			unset = { type = "table", desc = "List of field names to remove" },
		},
	},
	["breakpoint.remove"] = {
		desc = "Delete a breakpoint.",
		params = { id = { type = "string", desc = "Breakpoint id" } },
	},
	["breakpoint.set_enabled"] = {
		desc = "Enable/disable a breakpoint (disabling only affects sending; conditions are kept).",
		params = {
			id = { type = "string", desc = "Breakpoint id" },
			enabled = { type = "boolean", desc = "true to enable" },
		},
	},
	["breakpoint.toggle"] = {
		desc = "Toggle enabled/disabled by id.",
		params = { id = { type = "string", desc = "Breakpoint id" } },
	},
	["breakpoint.clear"] = { desc = "Clear all breakpoints." },
	["breakpoint.import"] = {
		desc = "Import breakpoints in bulk (data like [{kind=..., payload=...}]).",
		params = { data = { type = "table", desc = "Array of breakpoints" } },
	},
	["session.start"] = {
		desc = "Start an adapter with a full spec: {type, request, command, args, cwd, env, initialize}.",
		params = { spec = { type = "table", desc = "Launch spec" } },
	},
	["session.launch"] = {
		desc = "Launch debugging: config may be a configuration name/index or a full configuration table (launch in one step without config.add). A full table is validated against the adapter schema; missing fields return invalid_config (query config_schema first).",
		params = {
			config = {
				type = "string|table",
				desc = "Configuration name, or a full configuration {name, type, request, ...adapter fields}",
			},
			overrides = { type = "table", desc = "Override fields" },
		},
		example = {
			type = "session.launch",
			config = { name = "one-off", type = "debugpy", request = "launch", program = "tests/t.py" },
		},
	},
	["session.stop"] = {
		desc = 'Stop debugging; with reason = "terminate" try to terminate the debuggee, default disconnect.',
		params = { reason = { type = "string", desc = "terminate|disconnect|detach" } },
	},
	["session.restart"] = {
		desc = "Restart the current session (full restart by default; breakpoints are re-sent automatically).",
		params = {
			mode = { type = "string", desc = "full (default) | request" },
			args = { type = "table", desc = "Restart options" },
		},
	},
	["session.resume"] = {
		desc = "Continue execution (continue). Uses the currently stopped thread if omitted.",
		params = {
			session_id = { type = "string", desc = "Session id (defaults to the active session)" },
			thread_id = { type = "integer", desc = "Thread id" },
		},
	},
	["session.pause"] = {
		desc = "Pause a running session (pause).",
		params = {
			session_id = { type = "string", desc = "Session id" },
			thread_id = { type = "integer", desc = "Thread id" },
		},
	},
	["session.step"] = {
		desc = 'Step; kind = "next" | "stepIn" | "stepOut" | "stepBack" | "reverseContinue" (the last two require adapter support).',
		params = {
			kind = { type = "string", desc = "next|stepIn|stepOut|stepBack|reverseContinue" },
			session_id = { type = "string", desc = "Session id" },
			thread_id = { type = "integer", desc = "Thread id" },
		},
	},
	["variable.set"] = {
		desc = "Assign a value to a variable in a stopped session (requires setVariable). variables_reference comes from scopes/variables results.",
		params = { variables_reference = "integer", name = "string", value = "string" },
	},
	["expression.set"] = {
		desc = "Assign a value via expression (requires setExpression); useful for properties or setters. Uses the top frame if frame_id is omitted.",
		params = { expression = "string", value = "string", frame_id = "integer?" },
	},
	["session.run_to_cursor"] = {
		desc = "Run to a line: set a temporary breakpoint and continue; it is removed automatically when hit.",
		params = { line = "integer", path = "string?" },
	},
	["session.goto"] = {
		desc = "Move the execution pointer to a line (gotoTargets + goto, requires adapter support) without changing the call stack.",
		params = { line = "integer", path = "string?", column = "integer?", thread_id = "integer?" },
	},
	["watch.add"] = {
		desc = "Add a watch expression; evaluated in the current frame on every stop (deduplicated).",
		params = {
			expression = { type = "string", desc = "e.g. retries, len(items)" },
			label = { type = "string", desc = "Display label (optional)" },
		},
	},
	["watch.remove"] = {
		desc = "Remove a watch expression.",
		params = { id = { type = "string", desc = "watch id" } },
	},
	["watch.toggle"] = {
		desc = "Enable/disable a watch expression (disabling clears its last result).",
		params = { id = { type = "string", desc = "watch id" } },
	},
	["breakpoint.data_info"] = {
		desc = "Ask the adapter whether a variable can be a data breakpoint (returns dataId for a kind=data breakpoint).",
		params = {
			variables_reference = { type = "integer", desc = "variablesReference of the containing scope" },
			name = { type = "string", desc = "Variable name (supports sub-paths like a.b)" },
			frame_id = { type = "integer", desc = "Frame id, optional" },
		},
	},
	["watch.clear"] = {
		desc = "Clear all watch expressions.",
		params = {},
	},
	["session.request"] = {
		desc = "Send an arbitrary DAP request (escape hatch). Responses and errors go through cb/events; never throws.",
		params = {
			command = { type = "string", desc = "DAP command" },
			args = { type = "table", desc = "DAP arguments" },
		},
	},
	["session.focus"] = {
		desc = "Switch the active session (UI/queries default to it when multiple sessions exist).",
		params = { session_id = { type = "string", desc = "Session id" } },
	},
	["config.add"] = {
		desc = "Register a launch configuration (with variable substitution).",
		params = { config = { type = "table", desc = "Configuration table with at least name/type/request" } },
	},
	["config.remove"] = {
		desc = "Remove a configuration.",
		params = { name = { type = "string", desc = "Configuration name" } },
	},
	["config.add_input"] = {
		desc = 'Register a ${input:ID} definition (launch.json inputs entry), e.g. {id="x", type="promptString", default="a"}.',
		params = {
			input = { type = "table", desc = "Input definition with at least id" },
		},
	},
	["config.set_filetype"] = {
		desc = "Bind a filetype to a configuration (name omitted unbinds).",
		params = {
			filetype = { type = "string", desc = "Vim filetype, e.g. python/go/javascript" },
			name = { type = "string", desc = "Configuration name" },
		},
	},
	["config.schema"] = {
		desc = "Query an adapter's configuration field schema (from configurationAttributes): returns fields[{key,kind,required,default,enum}]. Query before passing config to session.launch.",
		params = {
			adapter_type = { type = "string", desc = "Adapter name (debugpy/delve/…)" },
			request = { type = "string", desc = "launch (default) or attach" },
		},
		example = { type = "config.schema", adapter_type = "debugpy" },
	},
	["config.add_compound"] = {
		desc = 'Register a compound (launch multiple configurations together): {name="both", configurations={"Frontend","Backend"}, stop_all=false}.',
		params = { compound = { type = "table", desc = "Compound definition" } },
	},
	["session.launch_compound"] = {
		desc = "Launch a compound by name: launches each member; returns {sessions=[id...], failed=[{name,err}]}.",
		params = { name = { type = "string", desc = "Compound name" } },
	},
	["config.set_input"] = {
		desc = "Set the value of ${input:NAME}.",
		params = { name = { type = "string", desc = "Input name" }, value = { desc = "Value" } },
	},
}

local intent_mod = require("dap-core.intent")

--- 参数必填：以 intent 的 REQUIRED 为准（唯一真相源在 core 侧）
local function required_of(name)
	local req = intent_mod.REQUIRED and intent_mod.REQUIRED[name]
	local out = {}
	for _, k in ipairs(req or {}) do
		out[k] = true
	end
	return out
end

--- 工具列表。
---@return { name:string, description:string, params:table, example:table? }[]
function M.list()
	local out = {}
	for _, name in ipairs(intent_mod.TYPES) do
		local meta = META[name] or {}
		local req = required_of(name)
		local params = {}
		for key, spec in pairs(meta.params or {}) do
			params[key] = {
				type = spec.type or "any",
				description = spec.desc or "",
				required = req[key] == true,
			}
		end
		-- 意图有必填参数但这里没描述：说明 META 漏了，补一个占位而不是静默丢掉
		for key in pairs(req) do
			if not params[key] then
				params[key] = { type = "any", description = "", required = true }
			end
		end
		table.insert(out, {
			name = name,
			description = meta.desc or ("intent: " .. name),
			params = params,
			example = meta.example,
		})
	end
	return out
end

--- OpenAI-style function schema（需要的话自己喂给 provider）。
function M.schema(tool)
	local props, required = {}, {}
	for key, spec in pairs(tool.params or {}) do
		props[key] = { type = spec.type == "any" and nil or spec.type, description = spec.description }
		if spec.required then
			table.insert(required, key)
		end
	end
	return {
		name = (tool.name:gsub("%.", "_")),
		description = tool.description,
		parameters = { type = "object", properties = props, required = required },
	}
end

--- 找工具（名字或下划线形式都认）。
function M.find(name)
	if type(name) ~= "string" then
		return nil
	end
	for _, tool in ipairs(M.list()) do
		if tool.name == name or (tool.name:gsub("%.", "_")) == name then
			return tool
		end
	end
	return nil
end

return M
