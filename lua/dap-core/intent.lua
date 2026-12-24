-- dap-core/intent.lua
-- 写操作的唯一入口（P7 / 契约）。
--
-- intent 是**纯数据 + 同步**的：它只改变 core 的状态，不做网络往返。
-- 需要往返的事情（读线程、求值、取 dataId）走 core.query，异步回调。
-- 这条分界线让 AI/UI 的输入可以被完整校验、回放、单测，而不需要 mock 掉 adapter。

local Err = require("dap-core.error")
local util = require("dap-core.util")

local Caps = require("dap-core.capabilities")

local M = {}

--- intent 的静态校验：未知 type 立即失败，未知字段不做猜测
local REQUIRED = {
	["breakpoint.add"] = { "kind" },
	["breakpoint.add_at"] = { "anchor" },
	["breakpoint.toggle_at"] = { "anchor" },
	["breakpoint.remove"] = { "id" },
	["breakpoint.patch"] = { "id", "payload" },
	["breakpoint.set_enabled"] = { "id", "enabled" },
	["breakpoint.toggle"] = { "id" },
	["breakpoint.clear"] = {},
	["breakpoint.import"] = { "data" },
	["session.start"] = { "spec" },
	["session.stop"] = {},
	["session.restart"] = {},
	["session.request"] = { "command" },
	["session.launch"] = {},
	["session.focus"] = { "session_id" },
	["config.add"] = { "config" },
	["config.remove"] = { "name" },
	["config.set_input"] = { "name" },
	["config.add_input"] = { "input" },
	["config.add_compound"] = { "compound" },
	["config.schema"] = { "adapter_type" },
	["config.set_filetype"] = { "filetype" },
	["session.launch_compound"] = { "name" },
	["session.resume"] = {},
	["session.pause"] = {},
	["session.step"] = { "kind" },
	["variable.set"] = { "variables_reference", "name", "value" },
	["expression.set"] = { "expression", "value" },
	["session.run_to_cursor"] = { "line" },
	["session.goto"] = { "line" },
	["watch.add"] = { "expression" },
	["watch.remove"] = { "id" },
	["watch.toggle"] = { "id" },
	["watch.clear"] = {},
	["breakpoint.data_info"] = { "variables_reference", "name" },
}

-- 单步的种类就是 DAP 的命令名，不做别名映射（错的名字早报错比猜好）
local STEP_KINDS = {
	next = true,
	stepIn = true,
	stepOut = true,
	stepBack = true,
	reverseContinue = true,
}

local STEP_CAPABILITY = {
	stepBack = "step_back",
	reverseContinue = "step_back",
}

-- 参数契约也公开：UI/AI 的工具描述从这一份派生，不另立真相源
M.REQUIRED = REQUIRED

M.TYPES = (function()
	local out = {}
	for k in pairs(REQUIRED) do
		table.insert(out, k)
	end
	table.sort(out)
	return out
end)()

--- 把编辑器锚点解析成候选类型。返回 (首选候选, 全部候选)。
--- kind 指定时只认该类型：位置表达不了它 —— 就报错，不静默换成别的类型。
local function resolve_candidate(ctx, anchor, kind)
	local cands = ctx.breakpoints.registry:candidates(anchor, ctx.session.caps)
	if kind then
		for _, c in ipairs(cands) do
			if c.kind == kind then
				return c, cands
			end
		end
		return nil, cands
	end
	return cands[1], cands
end

local function kind_names(cands)
	local out = {}
	for _, c in ipairs(cands) do
		table.insert(out, c.kind)
	end
	return out
end

--- 多会话：intent 可以用 session_id 指定目标，缺省=活跃会话
local function pick_session(ctx, id)
	if id == nil then
		return ctx.session
	end
	local s = ctx.sessions and ctx.sessions[id]
	if not s then
		return nil,
			Err.new("unknown_session", "no session with id " .. tostring(id), {
				sessions = (function()
					local out = {}
					for sid in pairs(ctx.sessions or {}) do
						table.insert(out, sid)
					end
					return out
				end)(),
			})
	end
	return s
end

---@param ctx { breakpoints:table, session:table }
---@param intent table
---@return table|nil result, table|nil err
--- 会话控制（resume/pause/step）要的线程：优先"停住的那个"。
local function control_thread(s, intent)
	if intent and intent.thread_id ~= nil then
		return intent.thread_id
	end
	if s.stopped and s.stopped.thread_id then
		return s.stopped.thread_id
	end
	if s.threads_by_id then
		for tid in pairs(s.threads_by_id) do
			return tid
		end
	end
	return nil
end

function M.apply(ctx, intent)
	if type(intent) ~= "table" or type(intent.type) ~= "string" then
		return nil, Err.new("invalid_intent", "intent.type is required")
	end
	local required = REQUIRED[intent.type]
	if not required then
		return nil, Err.new("unknown_intent", "unknown intent type: " .. intent.type, { types = M.TYPES })
	end
	for _, f in ipairs(required) do
		if intent[f] == nil then
			return nil, Err.new("invalid_intent", "missing field: " .. f, { type = intent.type })
		end
	end

	-- 只有断点类 intent 需要断点框架；配置/会话类 intent 不要求它存在。
	-- breakpoint.data_info 只是问 adapter 一句话，不碰 store。
	if intent.type:sub(1, 11) == "breakpoint." and intent.type ~= "breakpoint.data_info" then
		if type(ctx.breakpoints) ~= "table" or ctx.breakpoints.store == nil then
			return nil, Err.new("invalid_context", "breakpoint intents need ctx.breakpoints")
		end
	end
	local bps = ctx.breakpoints or {}
	local store = bps.store
	local registry = bps.registry
	local sync = bps.sync
	local session = ctx.session

	if intent.type == "breakpoint.add" then
		if not registry:get(intent.kind) then
			return nil,
				Err.new("unknown_kind", "unknown breakpoint kind: " .. tostring(intent.kind), {
					kinds = (function()
						local ks = {}
						for _, d in ipairs(registry:kinds()) do
							table.insert(ks, d.name)
						end
						return ks
					end)(),
				})
		end
		local payload = intent.payload or {}
		-- 允许扁平写法：{ type="breakpoint.add", kind="function", name="main" }
		for k, v in pairs(intent) do
			if k ~= "type" and k ~= "kind" and k ~= "payload" and k ~= "origin" and k ~= "enabled" then
				if payload[k] == nil then
					payload[k] = v
				end
			end
		end
		local bp, err = store:add(intent.kind, payload, {
			origin = intent.origin,
			enabled = intent.enabled,
		})
		if not bp then
			return nil, err
		end
		return { breakpoint = bp, duplicate = err ~= nil }
	elseif intent.type == "breakpoint.add_at" or intent.type == "breakpoint.toggle_at" then
		-- UI/AI 只说"我在哪"，payload 由描述符的 from_anchor 生成。
		-- 这条路径是断点类型可扩展性的关键：新增类型不需要改 intent。
		local cand, cands = resolve_candidate(ctx, intent.anchor, intent.kind)
		if not cand then
			return nil,
				Err.new(
					intent.kind and "kind_not_applicable" or "no_kind_for_anchor",
					intent.kind and ("kind " .. tostring(intent.kind) .. " cannot be built at this anchor")
						or "no breakpoint kind can be built at this anchor",
					{ anchor = intent.anchor, candidates = kind_names(cands) }
				)
		end

		if intent.type == "breakpoint.add_at" then
			local payload = util.merge(cand.payload, intent.payload or {})
			local bp, err = store:add(cand.kind, payload, { origin = intent.origin, enabled = intent.enabled })
			if not bp then
				return nil, err
			end
			return { breakpoint = bp, kind = cand.kind, duplicate = err ~= nil }
		end

		-- toggle：同类型同位置已存在则"启用→删除"（禁用状态优先恢复，避免和去重打架）
		local existing = store:at(intent.anchor, cand.kind)[1]
		if not existing then
			local payload = util.merge(cand.payload, intent.payload or {})
			local bp, err = store:add(cand.kind, payload, { origin = intent.origin })
			if not bp then
				return nil, err
			end
			return { breakpoint = bp, kind = cand.kind, action = "added" }
		end
		if not existing.enabled then
			local bp, err = store:set_enabled(existing.id, true)
			if not bp then
				return nil, err
			end
			return { breakpoint = bp, kind = cand.kind, action = "enabled" }
		end
		local bp, err = store:remove(existing.id)
		if not bp then
			return nil, err
		end
		return { breakpoint = bp, kind = cand.kind, action = "removed" }
	elseif intent.type == "breakpoint.remove" then
		local bp = store:remove(intent.id)
		if not bp then
			return nil, Err.new("unknown_breakpoint", "no breakpoint with id " .. tostring(intent.id))
		end
		return { breakpoint = bp }
	elseif intent.type == "breakpoint.patch" then
		local bp, err = store:patch(intent.id, intent.payload, intent.unset)
		if not bp then
			return nil, err
		end
		return { breakpoint = bp }
	elseif intent.type == "breakpoint.set_enabled" then
		local bp, err = store:set_enabled(intent.id, intent.enabled == true)
		if not bp then
			return nil, err
		end
		return { breakpoint = bp }
	elseif intent.type == "breakpoint.toggle" then
		local bp = store:get(intent.id)
		if not bp then
			return nil, Err.new("unknown_breakpoint", "no breakpoint with id " .. tostring(intent.id))
		end
		local updated, err = store:set_enabled(intent.id, not bp.enabled)
		if not updated then
			return nil, err
		end
		return { breakpoint = updated }
	elseif intent.type == "breakpoint.clear" then
		local removed = store:clear(intent.kind)
		return { removed = removed }
	elseif intent.type == "breakpoint.import" then
		local res, err = store:import(intent.data)
		if not res then
			return nil, err
		end
		sync:invalidate()
		return res
	elseif intent.type == "session.start" then
		local ok, err = session:start(intent.spec)
		if not ok then
			return nil, err
		end
		return { phase = session:phase() }
	elseif intent.type == "session.focus" then
		local target, perr = pick_session(ctx, intent.session_id)
		if not target then
			return nil, perr
		end
		ctx.session = target
		ctx.bus:emit("session.focus", { session_id = target.id })
		return { session_id = target.id, phase = target:phase() }
	elseif intent.type == "session.resume" then
		local target, perr = pick_session(ctx, intent.session_id)
		if not target then
			return nil, perr
		end
		local tid = control_thread(target, intent)
		if not tid then
			return nil, Err.new("no_thread", "session has no thread to continue", { session_id = target.id })
		end
		local ok, err = target:continue(tid)
		if ok == nil and err then
			return nil, err
		end
		return { session_id = target.id, thread_id = tid }
	elseif intent.type == "session.pause" then
		local target, perr = pick_session(ctx, intent.session_id)
		if not target then
			return nil, perr
		end
		local tid = control_thread(target, intent)
		if not tid then
			return nil, Err.new("no_thread", "session has no thread to pause", { session_id = target.id })
		end
		local ok, err = target:pause(tid)
		if ok == nil and err then
			return nil, err
		end
		return { session_id = target.id, thread_id = tid }
	elseif intent.type == "session.step" then
		local target, perr = pick_session(ctx, intent.session_id)
		if not target then
			return nil, perr
		end
		local tid = control_thread(target, intent)
		if not tid then
			return nil, Err.new("no_thread", "session has no thread to step", { session_id = target.id })
		end
		if not STEP_KINDS[intent.kind] then
			return nil,
				Err.new("invalid_kind", "unknown step kind", {
					kind = intent.kind,
					kinds = { "next", "stepIn", "stepOut", "stepBack", "reverseContinue" },
				})
		end
		local cap = STEP_CAPABILITY[intent.kind]
		if cap and target.caps and target.caps:known() and not target.caps:supports(cap) then
			return nil,
				Err.new("unsupported", "adapter does not support this step kind", {
					capability = Caps.field(cap),
					kind = intent.kind,
				})
		end
		local ok, err = target:step(intent.kind, tid, nil, { target_id = intent.target_id })
		if ok == nil and err then
			return nil, err
		end
		return { session_id = target.id, thread_id = tid, kind = intent.kind, target_id = intent.target_id }
	elseif intent.type == "breakpoint.data_info" then
		local target, perr = pick_session(ctx, intent.session_id)
		if not target then
			return nil, perr
		end
		if target.caps and target.caps:known() and not target.caps:supports("data_breakpoints") then
			return nil,
				Err.new("unsupported", "adapter does not support data breakpoints", {
					capability = Caps.field("data_breakpoints"),
				})
		end
		local done, err = false, nil
		target:data_breakpoint_info({
			variables_reference = intent.variables_reference,
			name = intent.name,
			frame_id = intent.frame_id,
		}, function(request_err, body)
			done, err = true, request_err
			if request_err then
				return
			end
			-- adapter 说 dataId 为 nil 就是这个变量做不了数据断点，不是错误
			body = body or {}
			ctx.bus:emit("breakpoint.data_info", {
				session_id = target.id,
				name = intent.name,
				data_id = body.dataId,
				description = body.description,
				access_types = body.accessTypes,
				can_persist = body.canPersist,
			})
		end)
		if err then
			return nil, err
		end
		return { requested = done, session_id = target.id, name = intent.name, pending = not done }
	elseif intent.type == "variable.set" then
		local target, perr = pick_session(ctx, intent.session_id)
		if not target then
			return nil, perr
		end
		if target:phase() ~= "stopped" then
			return nil,
				Err.new("not_stopped", "cannot set a variable unless the session is stopped", {
					session_id = target.id,
					phase = target:phase(),
				})
		end
		local caps = target.caps
		if caps and caps.known and caps:known() and not caps:supports("set_variable") then
			return nil,
				Err.new("unsupported", "adapter does not support setVariable", {
					capability = Caps.field("set_variable"),
				})
		end
		local rev, rerr = target:set_variable({
			variables_reference = intent.variables_reference,
			name = intent.name,
			value = intent.value,
		}, function(verr, body)
			if verr or not ctx.bus then
				return
			end
			-- adapter 会回新的 value/type；UI 与 watch 都靠这个事件刷新
			ctx.bus:emit("variable.changed", {
				session_id = target.id,
				variables_reference = intent.variables_reference,
				name = intent.name,
				value = body and body.value or intent.value,
				type = body and body.type,
				body = body,
			})
		end)
		if rev == nil and rerr then
			return nil, rerr
		end
		return {
			session_id = target.id,
			variables_reference = intent.variables_reference,
			name = intent.name,
			value = intent.value,
		}
	elseif intent.type == "expression.set" then
		local target, perr = pick_session(ctx, intent.session_id)
		if not target then
			return nil, perr
		end
		if target:phase() ~= "stopped" then
			return nil,
				Err.new("not_stopped", "cannot set an expression unless the session is stopped", {
					session_id = target.id,
					phase = target:phase(),
				})
		end
		local function emit(body)
			if not ctx.bus then
				return
			end
			ctx.bus:emit("variable.changed", {
				session_id = target.id,
				expression = intent.expression,
				value = body and body.value or intent.value,
				type = body and body.type,
				body = body,
			})
		end
		local frame_id = intent.frame_id
		if not frame_id then
			-- core 不缓存栈帧（那是 UI 的投影），所以没给 frame_id 就先问 adapter 要栈顶
			local tid = control_thread(target, intent)
			if not tid then
				return nil, Err.new("no_thread", "expression.set needs a frame", { session_id = target.id })
			end
			target:stack_trace(tid, function(serr, frames)
				local top = frames and frames[1]
				if serr or not top then
					if ctx.bus then
						ctx.bus:emit("session.error", { stage = "expression_set", err = serr or "no frame" })
					end
					return
				end
				target:set_expression(
					{ expression = intent.expression, value = intent.value, frame_id = top.id },
					function(verr, body)
						if not verr then
							emit(body)
						end
					end
				)
			end)
			return { session_id = target.id, expression = intent.expression, pending = true, thread_id = tid }
		end
		local rev, rerr = target:set_expression({
			expression = intent.expression,
			value = intent.value,
			frame_id = frame_id,
		}, function(verr, body)
			if not verr then
				emit(body)
			end
		end)
		if rev == nil and rerr then
			return nil, rerr
		end
		return { session_id = target.id, expression = intent.expression, frame_id = frame_id }
	elseif intent.type == "session.run_to_cursor" then
		local target, perr = pick_session(ctx, intent.session_id)
		if not target then
			return nil, perr
		end
		if not store or not sync then
			return nil, Err.new("invalid_context", "run_to_cursor needs the breakpoint framework")
		end
		local path = intent.path or intent.file
		if not path then
			path = require("dap-core.env").get().current_file()
		end
		if not path then
			return nil, Err.new("no_path", "run_to_cursor needs a file path")
		end
		if intent.line == nil then
			return nil, Err.new("invalid_intent", "missing field: line", { type = intent.type })
		end
		-- 用"一次性断点"实现：DAP 没有临时断点，但 setBreakpoints 的语义足够
		local bp, aerr = store:add("source", { source = { path = path }, line = intent.line }, { temporary = true })
		if not bp then
			return nil, aerr
		end
		local tid = control_thread(target, intent)
		local out = { breakpoint = bp, path = path, line = intent.line, thread_id = tid, flushed = false }
		-- 必须等 setBreakpoints 的响应回来再 continue：早一步发出去，
		-- adapter 还没有这个断点，程序会直接跑到结束。
		sync:flush_now(function(ferr)
			if ferr then
				out.error = ferr
				return
			end
			out.flushed = true
			if tid and target:phase() == "stopped" then
				target:continue(tid)
				out.continued = true
			end
			if ctx.bus then
				ctx.bus:emit("session.run_to_cursor", { session_id = target.id, path = path, line = intent.line })
			end
		end)
		return out
	elseif intent.type == "session.goto" then
		local target, perr = pick_session(ctx, intent.session_id)
		if not target then
			return nil, perr
		end
		if target:phase() ~= "stopped" then
			return nil, Err.new("not_stopped", "session.goto needs a stopped session", { session_id = target.id })
		end
		local tid = control_thread(target, intent)
		if not tid then
			return nil, Err.new("no_thread", "session.goto needs a thread", { session_id = target.id })
		end
		local path = intent.path or intent.file
		if not path then
			path = require("dap-core.env").get().current_file()
		end
		local line = intent.line
		if type(line) ~= "number" then
			return nil, Err.new("invalid_intent", "missing field: line", { type = intent.type })
		end
		local caps = target.caps
		if caps and caps.known and caps:known() and not caps:supports("goto_targets") then
			return nil,
				Err.new("unsupported", "adapter does not support gotoTargets", {
					capability = Caps.field("goto_targets"),
				})
		end
		-- 两步：先问 adapter 这一行能跳到哪儿（可能有多个目标，比如循环头/条件），
		-- 优先选行号相同、列最靠前的那个；再发 goto。
		local out = { path = path, line = line, thread_id = tid }
		target:goto_targets(
			{ source = path and { path = path } or nil, line = line, column = intent.column },
			function(err, body)
				if err then
					out.error = err
					if ctx.bus then
						ctx.bus:emit("session.error", { stage = "goto_targets", err = err, session_id = target.id })
					end
					return
				end
				local targets = (body and body.targets) or {}
				local pick = targets[1]
				for _, t in ipairs(targets) do
					if t.line == line then
						pick = t
						break
					end
				end
				if not pick then
					out.error =
						Err.new("no_goto_target", "adapter returned no goto target for line " .. tostring(line), {
							path = path,
							line = line,
						})
					return
				end
				out.target_id = pick.id
				target:goto_request({ thread_id = tid, target_id = pick.id }, function(gerr, gbody)
					if gerr then
						out.error = gerr
						return
					end
					out.done = true
					if ctx.bus then
						ctx.bus:emit("session.goto", {
							session_id = target.id,
							path = path,
							line = line,
							target_id = pick.id,
							body = gbody,
						})
					end
				end)
			end
		)
		return out
	elseif intent.type == "watch.add" then
		if not ctx.watches then
			return nil, Err.new("invalid_context", "watch intents need ctx.watches")
		end
		local w, werr = ctx.watches:add(intent.expression, { label = intent.label, force = intent.force })
		if not w then
			return nil, werr
		end
		-- 已经是停住状态：立刻求值，别让用户看到一行"—"等下一次断点
		local s = ctx.session
		if s and s.phase and s:phase() == "stopped" then
			ctx.watches:refresh(s, { thread_id = s.stopped and s.stopped.thread_id })
		end
		return { watch = w }
	elseif intent.type == "watch.remove" then
		if not ctx.watches then
			return nil, Err.new("invalid_context", "watch intents need ctx.watches")
		end
		local w, werr = ctx.watches:remove(intent.id)
		if not w then
			return nil, werr
		end
		return { watch = w }
	elseif intent.type == "watch.toggle" then
		if not ctx.watches then
			return nil, Err.new("invalid_context", "watch intents need ctx.watches")
		end
		local w, werr = ctx.watches:toggle(intent.id)
		if not w then
			return nil, werr
		end
		local s = ctx.session
		if w.enabled and s and s.phase and s:phase() == "stopped" then
			ctx.watches:refresh(s, { thread_id = s.stopped and s.stopped.thread_id })
		end
		return { watch = w }
	elseif intent.type == "watch.clear" then
		if not ctx.watches then
			return nil, Err.new("invalid_context", "watch intents need ctx.watches")
		end
		ctx.watches:clear()
		return { count = 0 }
	elseif intent.type == "session.stop" then
		local target, perr = pick_session(ctx, intent.session_id)
		if not target then
			return nil, perr
		end
		target:stop(intent.reason, { terminate_debuggee = intent.terminate_debuggee })
		return { session_id = target.id, phase = target:phase() }
	elseif intent.type == "session.restart" then
		local target, perr = pick_session(ctx, intent.session_id)
		if not target then
			return nil, perr
		end
		local ok, err = target:restart({ arguments = intent.arguments, mode = intent.mode })
		if not ok then
			return nil, err
		end
		return { session_id = target.id, phase = target:phase() }
	elseif intent.type == "session.launch" then
		-- 三种入口：给整张配置 / 给已注册配置的名字或下标 / 只给 adapter
		local cfg = intent.config
		if cfg == nil and intent.name ~= nil then
			cfg = ctx.configs:get(intent.name)
			if not cfg then
				return nil,
					Err.new("unknown_configuration", "no configuration named " .. tostring(intent.name), {
						name = intent.name,
						known = ctx.configs:names(),
					})
			end
		end
		if cfg == nil and intent.adapter then
			cfg = { type = intent.adapter }
		end
		if cfg == nil then
			return nil, Err.new("invalid_intent", "session.launch needs config, name or adapter")
		end
		if intent.overrides then
			cfg = ctx.configs:merge(cfg, intent.overrides)
		end
		local adapter_type = intent.adapter or cfg.type
		local config_context = ctx.config_context()
		local spec, err = ctx.adapters.resolve(adapter_type, cfg, config_context)
		if not spec then
			return nil, err
		end
		-- 多会话：活跃会话还活着就再开一个（py + go 同时调），否则复用那个空的
		local target = ctx.session
		if not target or not target.start or target:phase() ~= "detached" then
			if not ctx.new_session then
				return nil,
					Err.new("already_started", "session already started", {
						phase = target and target:phase(),
					})
			end
			target = ctx.new_session()
		end
		ctx.session = target
		target.config_name = intent.name or (type(cfg) == "table" and cfg.name) or intent.adapter
		-- 新启动前确保上一轮运行时命中状态已归零（只清该会话，避免影响并发会话）。
		if ctx.breakpoints and ctx.breakpoints.store then
			ctx.breakpoints.store:clear_last_hit(target.id)
			ctx.breakpoints.store:clear_hits(target.id)
		end
		local ok, serr = target:start(spec)
		if not ok then
			return nil, serr
		end
		-- 回填最后一次解析结果：UI/AI 需要知道"实际发了什么"（变量替换后）
		ctx.bus:emit("session.launching", {
			spec = spec,
			session_id = target.id,
			workspace_folder = type(config_context) == "table" and config_context.cwd or nil,
		})
		return { phase = target:phase(), spec = spec, session_id = target.id }
	elseif intent.type == "config.add" then
		local res, err = ctx.configs:add(intent.config)
		if not res then
			return nil, err
		end
		ctx.bus:emit("config.added", { name = res.name, type = res.type })
		return { name = res.name, type = res.type }
	elseif intent.type == "config.remove" then
		if not ctx.configs:remove(intent.name) then
			return nil,
				Err.new("unknown_configuration", "no configuration named " .. tostring(intent.name), {
					name = intent.name,
				})
		end
		ctx.bus:emit("config.removed", { name = intent.name })
		return { name = intent.name }
	elseif intent.type == "config.add_input" then
		-- input 定义（launch.json 的 inputs 条目）：只登记，不改变已有值
		local input = intent.input
		local name = type(input) == "table" and (input.id or input.name) or nil
		local def, err = ctx.configs:add_input(name, input)
		if not def then
			return nil, err
		end
		ctx.bus:emit("config.input_defined", { name = def.id })
		return { input = def }
	elseif intent.type == "config.set_filetype" then
		local ok, err = ctx.configs:set_filetype(intent.filetype, intent.name)
		if not ok then
			return nil, err
		end
		ctx.bus:emit("config.filetype", { filetype = intent.filetype, name = intent.name })
		return { filetype = intent.filetype, name = intent.name }
	elseif intent.type == "config.add_compound" then
		local compound, err = ctx.configs:add_compound(intent.compound)
		if not compound then
			return nil, err
		end
		ctx.bus:emit("config.compound_added", {
			name = compound.name,
			configurations = compound.configurations,
		})
		return { compound = compound }
	elseif intent.type == "config.schema" then
		-- 字段契约（adapter 的 configurationAttributes）作为数据暴露：
		-- AI 先问"这个 adapter 的 launch 支持哪些字段"，再自己填配置。
		local Schema = require("dap-core.schema")
		local attrs = Schema.get(intent.adapter_type, intent.request)
		if not attrs then
			return nil,
				Err.new("unknown_schema", "adapter publishes no configurationAttributes", {
					type = intent.adapter_type,
					known = Schema.registered(),
				})
		end
		return {
			adapter_type = intent.adapter_type,
			request = intent.request or "launch",
			fields = Schema.fields(attrs, intent.config),
		}
	elseif intent.type == "session.launch_compound" then
		-- compound = 同时启动若干配置（前端 + 后端那种）。逐个 launch，
		-- 失败不打断其余的：报告里带 failed，成功的那些正常跑。
		local compound
		for _, item in ipairs(ctx.configs:compound_list()) do
			if item.name == intent.name then
				compound = item
				break
			end
		end
		if not compound then
			return nil,
				Err.new("unknown_compound", "no compound named " .. tostring(intent.name), {
					name = intent.name,
					known = (function()
						local names = {}
						for _, item in ipairs(ctx.configs:compound_list()) do
							table.insert(names, item.name)
						end
						return names
					end)(),
				})
		end
		local sessions, failed = {}, {}
		for _, config_name in ipairs(compound.configurations) do
			local res, err = M.apply(ctx, { type = "session.launch", name = config_name })
			if res then
				-- 打上组标记：snapshot/UI 能把这些会话看成一个 compound
				local child = ctx.sessions and ctx.sessions[res.session_id]
				if child then
					child.compound = compound.name
				end
				table.insert(sessions, res.session_id)
			else
				table.insert(failed, { name = config_name, err = err })
			end
		end
		ctx.bus:emit("session.compound_launched", {
			name = compound.name,
			sessions = sessions,
			failed = failed,
		})
		return { compound = compound.name, sessions = sessions, failed = failed }
	elseif intent.type == "config.set_input" then
		-- ${input:name} 的答案：UI 弹完输入框、AI 问完用户，都从这里回填
		ctx.configs:set_input(intent.name, intent.value)
		ctx.bus:emit("config.input", { name = intent.name, value = intent.value })
		return { name = intent.name }
	elseif intent.type == "session.request" then
		local target, perr = pick_session(ctx, intent.session_id)
		if not target then
			return nil, perr
		end
		session = target
		-- 透传任意 DAP 请求；回调通过 bus 的 session.response 事件外发
		local seq, err = session:request(intent.command, intent.arguments or {}, function(e, body)
			session.bus:emit("session.response", {
				command = intent.command,
				err = e,
				body = body,
				correlation = intent.correlation,
			})
		end)
		if not seq then
			return nil, err
		end
		return { seq = seq }
	end

	return nil, Err.new("unknown_intent", "unhandled intent: " .. intent.type)
end

return M
