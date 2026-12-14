-- dap-ai/tools.lua
-- 把 core 的意图集合投影成"工具描述"，给模型/外部 agent 看。
--
-- 关键点：工具列表不是手写的第二个真相源，它**必须**与 intent.TYPES 一致。
-- 这里只补人类可读的描述和参数类型；漏掉一个意图会有测试失败（spec_ai_tools）。

local M = {}

--- 意图 → { desc, params = { [name] = { type, desc, required? } }, example }
local META = {
	["breakpoint.add_at"] = {
		desc = "在编辑器锚点处新建断点。anchor 是 {path, line}，可选 column/name/address/data_id；kind 不给则用该位置的默认类型。",
		params = {
			anchor = { type = "table", desc = "锚点：{path, line} 或 {path, line, column} 或 {filter=...}" },
			kind = { type = "string", desc = "断点类型，见 core.breakpoint_kinds" },
			payload = { type = "table", desc = "额外 payload（condition/hit_condition/log_message/expression）" },
		},
		example = {
			type = "breakpoint.add_at",
			anchor = { path = "t.py", line = 12 },
			payload = { condition = "i % 3 == 0" },
		},
	},
	["breakpoint.toggle_at"] = {
		desc = "锚点处没有就新建、有就启用、已启用则删除。UI 的“按一下”就是它。",
		params = {
			anchor = { type = "table", desc = "同 breakpoint.add_at" },
			kind = { type = "string", desc = "断点类型" },
			payload = { type = "table", desc = "新建时附带的 payload" },
		},
	},
	["breakpoint.add"] = {
		desc = "直接给 kind + payload 建断点（不经过锚点，用于 function/data/instruction 等非行断点）。",
		params = {
			kind = { type = "string", desc = "断点类型" },
			payload = { type = "table", desc = "该类型的 payload" },
		},
	},
	["breakpoint.patch"] = {
		desc = "修改断点 payload（条件/命中次数/日志点）。清空某字段要放进 unset，不能靠空字符串。",
		params = {
			id = { type = "string", desc = "断点 id" },
			payload = { type = "table", desc = "要合并的字段" },
			unset = { type = "table", desc = "要删除的字段名列表" },
		},
	},
	["breakpoint.remove"] = {
		desc = "删除一个断点。",
		params = { id = { type = "string", desc = "断点 id" } },
	},
	["breakpoint.set_enabled"] = {
		desc = "启用/禁用一个断点（禁用只影响下发，不丢条件）。",
		params = { id = { type = "string", desc = "断点 id" }, enabled = { type = "boolean", desc = "true 启用" } },
	},
	["breakpoint.toggle"] = {
		desc = "按 id 切换启用/禁用。",
		params = { id = { type = "string", desc = "断点 id" } },
	},
	["breakpoint.clear"] = { desc = "清空所有断点。" },
	["breakpoint.import"] = {
		desc = "批量导入断点（data 形如 [{kind=..., payload=...}]）。",
		params = { data = { type = "table", desc = "断点数组" } },
	},
	["session.start"] = {
		desc = "用完整 spec 启动 adapter：{type, request, command, args, cwd, env, initialize}。",
		params = { spec = { type = "table", desc = "启动描述" } },
	},
	["session.launch"] = {
		desc = "启动调试：config 可以是配置名/下标，也可以直接给整张配置表（这样不用先 config.add，一步启动）。整张表会按 adapter 的字段契约校验，字段不全报 invalid_config（先调 config_schema 查字段）。",
		params = {
			config = {
				type = "string|table",
				desc = "配置名，或整张配置 {name, type, request, ...adapter 字段}",
			},
			overrides = { type = "table", desc = "覆盖字段" },
		},
		example = {
			type = "session.launch",
			config = { name = "one-off", type = "debugpy", request = "launch", program = "tests/t.py" },
		},
	},
	["session.stop"] = {
		desc = '停止调试；reason = "terminate" 时尽量 terminate 目标进程，默认 disconnect。',
		params = { reason = { type = "string", desc = "terminate|disconnect|detach" } },
	},
	["session.restart"] = {
		desc = "重启当前会话（默认整轮重启，断点自动重新下发）。",
		params = {
			mode = { type = "string", desc = "full（默认）| request" },
			args = { type = "table", desc = "重启参数" },
		},
	},
	["session.resume"] = {
		desc = "继续运行（continue）。线程省略时用当前停住的那个。",
		params = {
			session_id = { type = "string", desc = "会话 id（默认活跃会话）" },
			thread_id = { type = "integer", desc = "线程 id" },
		},
	},
	["session.pause"] = {
		desc = "暂停正在运行的会话（pause）。",
		params = {
			session_id = { type = "string", desc = "会话 id" },
			thread_id = { type = "integer", desc = "线程 id" },
		},
	},
	["session.step"] = {
		desc = '单步；kind = "next" | "stepIn" | "stepOut" | "stepBack" | "reverseContinue"（后两个需要 adapter 支持）。',
		params = {
			kind = { type = "string", desc = "next|stepIn|stepOut|stepBack|reverseContinue" },
			session_id = { type = "string", desc = "会话 id" },
			thread_id = { type = "integer", desc = "线程 id" },
		},
	},
	["variable.set"] = {
		desc = "给已停住会话里的某个变量赋值（需 adapter 支持 setVariable）。variables_reference 取自 scopes/variables 结果。",
		params = { variables_reference = "integer", name = "string", value = "string" },
	},
	["expression.set"] = {
		desc = "给表达式赋值（需 adapter 支持 setExpression），适合改属性或调用 setter。省略 frame_id 用栈顶帧。",
		params = { expression = "string", value = "string", frame_id = "integer?" },
	},
	["session.run_to_cursor"] = {
		desc = "运行到指定行：放一个一次性断点再继续，命中后该断点自动消失。",
		params = { line = "integer", path = "string?" },
	},
	["session.goto"] = {
		desc = "让执行指针跳到指定行（gotoTargets + goto，需 adapter 支持），不改变调用栈，只移动当前帧的执行位置。",
		params = { line = "integer", path = "string?", column = "integer?", thread_id = "integer?" },
	},
	["watch.add"] = {
		desc = "加一个监视表达式；每次停住按当前帧求值（同表达式自动去重）。",
		params = {
			expression = { type = "string", desc = "如 retries、len(items)" },
			label = { type = "string", desc = "显示名（可选）" },
		},
	},
	["watch.remove"] = {
		desc = "删掉一个监视表达式。",
		params = { id = { type = "string", desc = "watch id" } },
	},
	["watch.toggle"] = {
		desc = "启用/停用监视表达式（停用会清掉上次结果）。",
		params = { id = { type = "string", desc = "watch id" } },
	},
	["breakpoint.data_info"] = {
		desc = "问 adapter 某个变量能否作为数据断点目标（返回 dataId，配合 kind=data 的断点使用）。",
		params = {
			variables_reference = { type = "integer", desc = "变量所在容器的 variablesReference" },
			name = { type = "string", desc = "变量名（支持 a.b 这类子路径）" },
			frame_id = { type = "integer", desc = "栈帧 id，可选" },
		},
	},
	["watch.clear"] = {
		desc = "清空所有监视表达式。",
		params = {},
	},
	["session.request"] = {
		desc = "发任意 DAP 请求（逃生口）。回包与错误同样走 cb/事件，不会抛异常。",
		params = {
			command = { type = "string", desc = "DAP command" },
			args = { type = "table", desc = "DAP arguments" },
		},
	},
	["session.focus"] = {
		desc = "切换“活跃会话”（多会话时 UI/查询默认作用在它上面）。",
		params = { session_id = { type = "string", desc = "会话 id" } },
	},
	["config.add"] = {
		desc = "注册一条 launch configuration（含变量替换）。",
		params = { config = { type = "table", desc = "配置表，至少含 name/type/request" } },
	},
	["config.remove"] = {
		desc = "删除一条 configuration。",
		params = { name = { type = "string", desc = "配置名" } },
	},
	["config.add_input"] = {
		desc = '登记一个 ${input:ID} 定义（launch.json 的 inputs 条目），例如 {id="x", type="promptString", default="a"}。',
		params = {
			input = { type = "table", desc = "input 定义，至少含 id" },
		},
	},
	["config.set_filetype"] = {
		desc = '把文件类型绑定到一条配置（"开 .py 文件时默认启动哪条"），name 省略即解绑。',
		params = {
			filetype = { type = "string", desc = "vim filetype，如 python/go/javascript" },
			name = { type = "string", desc = "配置名" },
		},
	},
	["config.schema"] = {
		desc = "查某个 adapter 的配置字段契约（来自它的 configurationAttributes）：返回 fields[{key,kind,required,default,enum}]。先查再填 session.launch 的 config。",
		params = {
			adapter_type = { type = "string", desc = "adapter 名（debugpy/delve/…）" },
			request = { type = "string", desc = "launch（默认）或 attach" },
		},
		example = { type = "config.schema", adapter_type = "debugpy" },
	},
	["config.add_compound"] = {
		desc = '登记一个 compound（同时启动多条配置）：{name="both", configurations={"前端","后端"}, stop_all=false}。',
		params = { compound = { type = "table", desc = "compound 定义" } },
	},
	["session.launch_compound"] = {
		desc = "按名字启动 compound：逐条 launch，返回 {sessions=[id...], failed=[{name,err}]}。",
		params = { name = { type = "string", desc = "compound 名" } },
	},
	["config.set_input"] = {
		desc = "给 ${input:NAME} 赋值。",
		params = { name = { type = "string", desc = "input 名" }, value = { desc = "值" } },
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
