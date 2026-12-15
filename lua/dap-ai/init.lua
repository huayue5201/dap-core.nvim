-- dap-ai/init.lua
-- 阶段三入口：把 core 投影成"模型能读的上下文"和"模型能调的工具"。
--
-- 它自己**不接任何模型、不发网络请求**。这一层只做三件事：
--   1. 读：snapshot + 按需 query → 一段紧凑文本（Context）
--   2. 写：intent 列表 → 工具描述（Tools），执行还是走 core.apply
--   3. 订：把事件转成文本行（可选的 watch），不持有状态
--
-- 所以"AI 能改什么"在代码里是可枚举的：正是 apply() 接受的意图集合。

local Context = require("dap-ai.context")
local Tools = require("dap-ai.tools")
local function schedule(fn)
	if vim and vim.in_fast_event and vim.in_fast_event() then
		vim.schedule(fn)
	else
		fn()
	end
end

local M = {}

M.context_mod = Context
M.tools_mod = Tools

local cfg = {
	frames = 3, -- 给模型看几帧
	vars = 10, -- 每个作用域给几个变量
	breakpoints = 10,
	max_lines = 200,
	scope = nil, -- nil = 名字里含 "loc" 的那个，找不到取第一个
}

---@param opts table? { frames, vars, breakpoints, max_lines, scope }
function M.setup(opts)
	cfg = vim.tbl_deep_extend("force", cfg, opts or {})
	M.commands()
	return M
end

local function core()
	return require("dap-core")
end

function M.tools()
	return Tools.list()
end

--- 只读同步上下文：不发任何请求，适合"没停住"的时候（跑着/没会话）。
function M.sync_context(opts)
	opts = opts or {}
	local snap = core().snapshot()
	return Context.join({
		Context.session_text(snap),
		Context.breakpoints_text(
			snap.breakpoints and snap.breakpoints.list,
			{ max = opts.breakpoints or cfg.breakpoints }
		),
		Context.watches_text(snap.watches and snap.watches.list),
	})
end

local function pick_thread(snap, session_id)
	local s
	for _, cand in ipairs(snap.sessions or {}) do
		if not session_id or cand.id == session_id then
			s = cand
			break
		end
	end
	if not s then
		return nil
	end
	if s.stopped and s.stopped.thread_id then
		return s.stopped.thread_id, s
	end
	local ids = {}
	for id in pairs(s.threads or {}) do
		table.insert(ids, id)
	end
	table.sort(ids)
	return ids[1], s
end

local function pick_scope(scopes, wanted)
	if not scopes or #scopes == 0 then
		return nil
	end
	if wanted then
		for _, s in ipairs(scopes) do
			if s.name == wanted then
				return s
			end
		end
		return nil
	end
	for _, s in ipairs(scopes) do
		if type(s.name) == "string" and s.name:lower():find("loc") then
			return s
		end
	end
	return scopes[1]
end

--- 异步上下文：停住时补上栈 + 一层变量（各自有上限），其余一律不查。
---@param opts table? 同 setup，外加 { output = string?, session_id = string? }
---@param cb fun(text:string)
function M.context(opts, cb)
	opts = opts or {}
	local o = vim.tbl_deep_extend("force", cfg, opts)
	local snap = core().snapshot()
	local parts = { Context.session_text(snap) }

	local function finish()
		table.insert(
			parts,
			Context.breakpoints_text(snap.breakpoints and snap.breakpoints.list, { max = o.breakpoints })
		)
		table.insert(parts, Context.watches_text(snap.watches and snap.watches.list) or "")
		if o.output and o.output ~= "" then
			table.insert(parts, "Output (tail):\n" .. o.output)
		end
		table.insert(parts, Context.hint())
		cb(Context.join(parts, { max_lines = o.max_lines }))
	end

	local thread_id, session = pick_thread(snap, o.session_id)
	if not thread_id or not session or session.phase ~= "stopped" then
		return finish()
	end

	local sid = session.id
	-- core.query 的回调签名一贯是 (err, result)
	core().query("stack_trace", { thread_id = thread_id, levels = o.frames, session_id = sid }, function(err, frames)
		if err or type(frames) ~= "table" or #frames == 0 then
			return finish()
		end
		local text = Context.frames_text(frames, { max = o.frames, offset = o.frame_offset })
		if text then
			table.insert(parts, text)
		end
		core().query("scopes", { frame_id = frames[1].id, session_id = sid }, function(err2, scopes)
			if err2 or type(scopes) ~= "table" then
				return finish()
			end
			-- adapter 回来的 scope 是原始 DAP 结构（camelCase），别假设下划线
			local scope = pick_scope(scopes, o.scope)
			local ref = scope and (scope.variables_reference or scope.variablesReference) or 0
			if not scope or ref <= 0 then
				return finish()
			end
			core().query("variables", {
				reference = ref,
				start = o.var_offset or 0,
				count = o.vars,
				session_id = sid,
			}, function(err3, vars)
				if not err3 and type(vars) == "table" then
					local vt = Context.vars_text(scope.name, vars, { max = o.vars, offset = o.var_offset })
					if vt then
						table.insert(parts, vt)
					end
				end
				finish()
			end)
		end)
	end)
end

--- 提示模板（见 dap-ai.context.PROMPTS）。context_text 省略时自动取当前现场。
---@param name string explain_stop | summarize | propose_breakpoints | fix_hint
function M.prompt(name, context_text, cb)
	if context_text == nil and type(cb) == "function" then
		cb, context_text = context_text, nil
	end
	if context_text ~= nil then
		return Context.render_prompt(name, context_text)
	end
	if type(cb) == "function" then
		return M.context({}, function(text)
			cb(Context.render_prompt(name, text))
		end)
	end
	return M.context({}, function(text)
		vim.notify(Context.render_prompt(name, text) or "Unknown template: " .. tostring(name))
	end)
end

--- 执行一个工具调用：名字必须在 tools() 里，参数原样交给 core.apply。
--- 返回 (result, err)；未知工具是错误，不是"猜一个最像的"。
function M.call(name, args)
	local tool = Tools.find(name)
	if not tool then
		return nil, { code = "unknown_tool", message = "unknown tool: " .. tostring(name) }
	end
	if args == nil or (vim and args == vim.NIL) then
		args = {}
	end
	if type(args) ~= "table" then
		return nil, { code = "invalid_args", message = "args must be a table" }
	end
	local intent = { type = tool.name }
	for k, v in pairs(args) do
		if k ~= "type" then
			intent[k] = v
		end
	end
	local result, err = core().apply(intent)
	return result, err
end

--- 给模型的一段"能力说明"（工具名 + 一句话 + 必填参数）。
function M.describe()
	local lines = { "Available tools (write-only; request context first for reads):" }
	for _, tool in ipairs(Tools.list()) do
		local req = {}
		for key, spec in pairs(tool.params) do
			if spec.required then
				table.insert(req, key)
			end
		end
		table.sort(req)
		table.insert(lines, "- " .. tool.name .. "(" .. table.concat(req, ", ") .. "): " .. tool.description)
	end
	return table.concat(lines, "\n")
end

--- `:DapAsk` —— 不接模型时的自检入口：看一眼模型会看到什么。
function M.commands()
	vim.api.nvim_create_user_command("DapAsk", function(cmd)
		local sub, rest = cmd.args:match("^(%S*)%s*(.*)$")
		if sub == "" or sub == "context" then
			M.context({ output = nil }, function(text)
				schedule(function()
					print(text)
				end)
			end)
		elseif sub == "sync" then
			print(M.sync_context())
		elseif sub == "tools" then
			print(M.describe())
		elseif sub == "json" then
			local schemas = {}
			for _, tool in ipairs(Tools.list()) do
				table.insert(schemas, Tools.schema(tool))
			end
			print(vim.json.encode(schemas))
		elseif sub == "call" then
			local name, payload = rest:match("^(%S+)%s*(.*)$")
			local ok, args = pcall(vim.json.decode, payload ~= "" and payload or "{}")
			if not ok then
				vim.notify("dap-ai: arguments are not valid JSON", vim.log.levels.ERROR)
				return
			end
			local res, err = M.call(name, args)
			if err then
				vim.notify(
					"dap-ai: " .. tostring(err.code or "error") .. " " .. tostring(err.message or ""),
					vim.log.levels.WARN
				)
			else
				print(vim.inspect(res))
			end
		else
			vim.notify("dap-ai: DapAsk context|sync|tools|json|call", vim.log.levels.INFO)
		end
	end, { nargs = "*", desc = "dap-ai: show what context / tool list the model receives", force = true })
end

return M
