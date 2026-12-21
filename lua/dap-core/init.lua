-- dap-core/init.lua
-- 唯一公开门面。对外只暴露四件事：
--   apply(intent) / snapshot() / on(event) / register_breakpoint_kind
-- 以及一组异步 query（只读，走 adapter 往返）。
--
-- 没有任何 UI 依赖：这里不 require dap-core.ui（不存在），不调用 nvim_win_*，
-- 不打开输入框。因此可以在 headless / 测试 / 未来的 AI 宿主里直接使用。

local Bus = require("dap-core.bus")
local Err = require("dap-core.error")
local env_mod = require("dap-core.env")
local intent_mod = require("dap-core.intent")
local breakpoint_mod = require("dap-core.breakpoint")
local watch_mod = require("dap-core.watch")
local Session = require("dap-core.session")
local Config = require("dap-core.config")
local Adapters = require("dap-core.adapters")
local Caps = require("dap-core.capabilities")
local log = require("dap-core.log")

local M = {}

-- nvim-dap 风格的纯表配置入口：
--   local dap = require("dap-core")
--   dap.adapters.python = { type = "executable", command = "python3", args = { "-m", "debugpy.adapter" } }
--   dap.configurations.python = { { name = "...", type = "python", request = "launch", program = "${file}" } }
-- 直接赋值即可，不需要 register_adapter / config.add / set_filetype。
-- 这两张表同时可调用（dap.adapters() / dap.configurations()）以兼容旧 API。
M.adapters = {}
M.configurations = {}

local ctx = nil

local util = require("dap-core.util")

--- 把用户直接写进 dap.adapters / dap.configurations 的纯表同步进当前 ctx。
--- 每次 _ensure 时调用，所以用户随时改表都能生效（类似 nvim-dap 在启动时读表）。
local function sync_tables(c)
	for name, def in pairs(M.adapters) do
		if type(name) == "string" and type(def) == "table" then
			local norm = Adapters.normalize(name, def)
			if norm then
				c.adapters.register(norm)
			end
		end
	end

	local configs = c.configs
	local prev = c._table_configs or {}
	local next_names = {}
	local fts = {}

	local function add_cfg(cfg, ft)
		if type(cfg) ~= "table" then
			return nil
		end
		local item = util.copy(cfg)
		if type(item.name) ~= "string" or item.name == "" then
			item.name = (ft or "config") .. ": " .. tostring(item.type or "launch")
		end
		local res = configs:add(item)
		if res then
			next_names[res.name] = true
			return res.name
		end
		return nil
	end

	for key, value in pairs(M.configurations) do
		if type(key) == "string" then
			local list = value
			if type(list) == "table" and not util.is_array(list) and (list.name or list.type) then
				list = { list }
			end
			if type(list) == "table" and util.is_array(list) then
				local names = {}
				for _, cfg in ipairs(list) do
					local nm = add_cfg(cfg, key)
					if nm then
						table.insert(names, nm)
					end
				end
				fts[key] = names
			end
		elseif type(key) == "number" and type(value) == "table" then
			add_cfg(value, nil)
		end
	end

	-- 删掉上次由表同步进来、现在表里已经没有的配置
	for name in pairs(prev) do
		if not next_names[name] then
			configs:remove(name)
		end
	end
	-- 更新 filetype 隐式绑定（保持表里的顺序）
	local prev_fts = c._table_fts or {}
	for ft, names in pairs(fts) do
		configs:set_filetype_list(ft, names)
	end
	for ft in pairs(prev_fts) do
		if fts[ft] == nil then
			local list = configs.filetype_lists[ft]
			if list then
				local owned = true
				for _, nm in ipairs(list) do
					if not prev[nm] then
						owned = false
						break
					end
				end
				if owned then
					configs:set_filetype_list(ft, {})
				end
			end
		end
	end
	c._table_configs = next_names
	c._table_fts = fts
end

---@param opts { env:table?, caps:table?, request_timeout:integer?, log:table?, configurations:table[]?, inputs:table?, workspace_folder:string?, file:string? }
---@return table ctx
--- 改配置但不重建状态（断点、会话、监听器都留着）。
--- 与 setup 的区别：setup 是"从零开始"，reconfigure 是"换参数"。
---@param opts table 与 setup 同名参数的一个子集
function M.reconfigure(opts)
	opts = opts or {}
	if not ctx then
		return M.setup(opts)
	end
	if opts.env then
		env_mod.configure(opts.env)
	end
	if opts.log then
		log.configure(opts.log)
	end
	if opts.configurations then
		for _, c in ipairs(opts.configurations) do
			ctx.configs:add(c)
		end
	end
	if opts.inputs then
		for name, v in pairs(opts.inputs) do
			if type(v) == "table" and (v.type or v.id) then
				ctx.configs:add_input(name, v)
			else
				ctx.configs:set_input(name, v)
			end
		end
	end
	if opts.path_mappings ~= nil or opts.pathMappings ~= nil then
		ctx.path_mappings = opts.path_mappings or opts.pathMappings
		for _, s in pairs(ctx.sessions) do
			s.path_mappings = ctx.path_mappings
		end
	end
	if opts.request_timeout ~= nil then
		ctx.opts.request_timeout = opts.request_timeout
		for _, s in pairs(ctx.sessions) do
			s.request_timeout = opts.request_timeout
		end
	end
	ctx.bus:emit("core.reconfigured", { keys = opts })
	return ctx
end

--- 立即终止所有登记中的会话（强制关闭 adapter 进程组），不做 DAP 往返。
--- 主要给 VimLeavePre 和插件重建使用；普通停止请用 M.stop / apply({type="session.stop"})。
---@param reason string?
function M.shutdown(reason)
	if not ctx then
		return
	end
	local list = {}
	for _, s in pairs(ctx.sessions or {}) do
		list[#list + 1] = s
	end
	if ctx.session and not ctx.session._closed then
		list[#list + 1] = ctx.session
	end
	local seen = {}
	for _, s in ipairs(list) do
		if not seen[s] and not s._closed then
			seen[s] = true
			pcall(function()
				s:abort(reason or "shutdown")
			end)
		end
	end
end

--- 安装 VimLeavePre 兜底：退出 nvim 时强制回收仍在运行的 adapter 进程组。
local function install_exit_cleanup()
	if not (vim and vim.api and vim.api.nvim_create_autocmd and vim.api.nvim_create_augroup) then
		return
	end
	local ok, group = pcall(vim.api.nvim_create_augroup, "dap-core-cleanup", { clear = true })
	if not ok then
		return
	end
	pcall(vim.api.nvim_create_autocmd, "VimLeavePre", {
		group = group,
		callback = function()
			M.shutdown("vim_exit")
		end,
	})
end

function M.setup(opts)
	opts = opts or {}
	-- 声明式入口：setup({ adapters = {...}, configurations = { ft = {...} } })
	-- 与直接写 dap.adapters / dap.configurations 等价。
	if type(opts.adapters) == "table" then
		for k, v in pairs(opts.adapters) do
			M.adapters[k] = v
		end
	end
	if type(opts.configurations) == "table" and not util.is_array(opts.configurations) then
		for k, v in pairs(opts.configurations) do
			M.configurations[k] = v
		end
	end
	-- 重建 store 之前先摘掉旧的断点持久化监听（不保存：旧 store 可能已被替换，保存会把磁盘文件写空）。
	if ctx ~= nil then
		-- 旧 ctx 里的活动会话/adapters 也必须收尾，否则重复 setup 会漏掉孤儿进程。
		for _, s in pairs(ctx.sessions or {}) do
			if s and not s._closed then
				pcall(function()
					s:abort("core_setup")
				end)
			end
		end
		local ok_bs, bs = pcall(require, "dap-ext.breakpoint_state")
		if ok_bs and type(bs.detach) == "function" then
			bs.detach()
		end
		local ok_ws, ws = pcall(require, "dap-ext.watch_state")
		if ok_ws and type(ws.detach) == "function" then
			ws.detach()
		end
	end
	env_mod.configure(opts.env)
	if opts.log ~= nil then
		log.configure(opts.log)
	else
		local saved = log.load_persisted()
		if saved then
			log.configure(saved)
		else
			log.configure(nil)
		end
	end
	local bus = Bus.new()
	local configs = Config.store({ configurations = opts.configurations, inputs = opts.inputs })
	local bps = breakpoint_mod.new({ bus = bus, env = env_mod.get() })
	local sessions = {}

	--- 新建一个会话并接入（launch 时按需调用；第一个在 setup 时建好）
	local function new_session()
		local s = Session.new({
			bus = bus,
			env = env_mod.get(),
			caps = opts.caps,
			request_timeout = opts.request_timeout,
		})
		-- 全局默认路径映射（远端 → 本地）；launch 配置里的 pathMappings 会覆盖它
		s.path_mappings = opts.path_mappings or opts.pathMappings
		sessions[s.id] = s
		bps.sync:attach(s)
		-- 配置阶段：断点必须先于 configurationDone 完成同步（P4 的时序边界）。
		-- 每个会话都要挂：第二个会话同样要在自己的 configurationDone 之前拿到断点。
		s:on_configure(function(done)
			bps.sync:flush_now(done)
		end, 10)

		-- startDebugging（js-debug / dlv 的子进程调试）：adapter 反向请求带一份配置，
		-- 客户端负责把它变成"另一个会话"。core 已有会话工厂，所以这里只是接线。
		s:on_request(function(req, respond)
			if req.command ~= "startDebugging" then
				return nil
			end
			local cfg = req.arguments and req.arguments.configuration
			if type(cfg) ~= "table" or type(cfg.type) ~= "string" then
				return nil
			end
			local function process()
				local spec, err = Adapters.resolve(cfg.type, cfg, ctx.config_context())
				if not spec then
					bus:emit("session.error", { stage = "start_debugging", err = err })
					respond(false)
					return
				end
				-- 一个 adapter 进程托管多个 DAP 会话时（js-debug 的 startDebugging），
				-- 子会话要连回父会话的同一个 TCP server，而不是再起一个新进程。
				if
					spec.type == s.adapter.type
					and s.transport
					and s.transport.port
					and spec.transport.kind == "spawn_tcp"
				then
					spec.transport = { kind = "tcp", host = "127.0.0.1", port = s.transport.port }
				end
				local child = new_session()
				child.parent_id = s.id
				local ok, serr = child:start(spec)
				if not ok then
					bus:emit("session.error", { stage = "start_debugging", err = serr })
					respond(false)
					return
				end
				bus:emit("session.child_started", { session_id = child.id, parent_id = s.id })
				respond(true, {})
			end
			-- 这个回调在 socket 的 fast event context 里：读配置变量（getcwd 等）必须回到主循环
			if _G.vim and vim.schedule then
				vim.schedule(process)
			else
				process()
			end
			return true
		end)
		-- 会话结束：从登记表与 sync 的投递列表里摘掉，活跃会话退到还活着的那个
		bus:on("session.closed", function(p)
			-- reason == "restart" 只是同一会话换了个 adapter 进程，登记与投递都保留
			if p and p.session_id == s.id and p.reason ~= "restart" then
				sessions[s.id] = nil
				bps.sync:detach(s)
				if ctx.session == s and ctx.session:phase() == "detached" then
					local switched = false
					for _, other in pairs(sessions) do
						if other:phase() ~= "detached" then
							ctx.session = other
							switched = true
							break
						end
					end
					-- 没有别的会话可接：换一个干净的。否则 ctx.session 会指着这个已经
					-- 从 sessions 里摘掉的旧对象，snapshot 读到的 phase 全是陈旧的，
					-- 下次 launch 复用它会绕过 sessions 登记（断点同步也收不到）。
					if not switched then
						ctx.session = new_session()
					end
				end
			end
		end)
		return s
	end

	local session = new_session()

	ctx = {
		bus = bus,
		breakpoints = bps,
		session = session,
		sessions = sessions,
		new_session = new_session,
		configs = configs,
		watches = watch_mod.new({ bus = bus }),
		adapters = Adapters,
		opts = opts,
	}

	install_exit_cleanup()

	-- 变量替换上下文是懒求值的：${file} 跟着当前 buffer 走，不能缓存。
	ctx.config_context = function()
		local env = env_mod.get()
		local ws = opts.workspace_folder
		if ws == nil and env.cwd then
			ws = env.cwd()
		end
		local file = opts.file
		if file == nil and env.current_file then
			file = env.current_file()
		end
		return { workspace_folder = ws, file = file, inputs = configs.inputs }
	end

	-- adapter 的断点反馈写回唯一真值（UI 只读 snapshot，不自己维护 verified）。
	-- 注意：breakpoint.updated 不是意图变化，sync 的 dirty 订阅已排除它。
	bus:on("session.breakpoint", function(p)
		bps.store:reconcile(p.breakpoint, { reason = p.reason, session_id = p.session_id })
	end)

	-- 断点变更 → 标脏。只订阅"意图变化"事件，不订阅 breakpoint.status，
	-- 否则 sync 写回状态会形成回环。
	for _, ev in ipairs({
		"breakpoint.added",
		"breakpoint.updated",
		"breakpoint.removed",
		"breakpoint.cleared",
	}) do
		bus:on(ev, function(payload)
			if payload and payload.kind then
				bps.sync:mark_dirty(payload.kind)
			else
				bps.sync:invalidate()
			end
		end)
	end

	-- 停止即求值 watch（core 持有列表，UI/AI 只读）；离开 stopped 就清结果，
	-- 因为"上次停住时的值"在继续运行后已经不代表任何东西。
	bus:on("session.stopped", function(p)
		local w = ctx.watches
		local target = sessions[p.session_id] or session
		if w and w:count() > 0 then
			env_mod.get().schedule(function()
				if target and target:phase() == "stopped" then
					w:refresh(target, { thread_id = p.thread_id })
				end
			end)
		end
	end)
	for _, ev in ipairs({
		"session.continued",
		"session.exited",
		"session.terminated",
		"session.closed",
		"session.stopping",
	}) do
		bus:on(ev, function()
			ctx.watches:reset_results()
		end)
	end

	-- 命中次数：stopped 事件里的 hitBreakpointIds 记回 store（UI 断点行显示 ×N）。
	-- 随后取栈顶帧补上命中位置（函数断点等没有源码位置的断点，UI 用 last hit 显示）。
	bus:on("session.stopped", function(p)
		local bps = ctx.breakpoints
		if bps and type(p.hit_breakpoint_ids) == "table" and #p.hit_breakpoint_ids > 0 then
			local hits = bps.store:hit(p.hit_breakpoint_ids, { session_id = p.session_id })
			local target = sessions[p.session_id] or session
			if #hits > 0 and target and p.thread_id then
				target:stack_trace(p.thread_id, function(err, frames)
					if err or type(frames) ~= "table" then
						return
					end
					local top = frames[1]
					if not top then
						return
					end
					env_mod.get().schedule(function()
						bps.store:set_hit_location(p.session_id, {
							source = top.source,
							line = top.line,
							name = top.name,
						})
					end)
				end)
			end
		end
	end)
	for _, ev in ipairs({
		"session.continued",
		"session.exited",
		"session.terminated",
		"session.closed",
		"session.stopping",
	}) do
		bus:on(ev, function(p)
			if ctx.breakpoints and ctx.breakpoints.store then
				ctx.breakpoints.store:clear_last_hit(p and p.session_id)
			end
		end)
	end
	-- 命中次数是会话内统计：同一会话 continue/step 保留，停止/结束/关闭即清。
	-- session.stopping 让"点停止"立刻归零，不用等 adapter 回复或 2 秒兜底。
	for _, ev in ipairs({ "session.exited", "session.terminated", "session.closed", "session.stopping" }) do
		bus:on(ev, function(p)
			if ctx.breakpoints and ctx.breakpoints.store then
				ctx.breakpoints.store:clear_hits(p and p.session_id)
			end
		end)
	end

	-- 一次性断点（运行到光标）：DAP 没有临时断点，所以命中/任意停住后由 core 回收，
	-- 否则用户会在列表里看到一个自己没设过的断点，而且下次运行还会停。
	local function clear_temporary_breakpoints(flush)
		local bps = ctx.breakpoints
		if not bps then
			return
		end
		local temps = bps.store:list(nil, function(bp)
			return bp.temporary
		end)
		if #temps == 0 then
			return
		end
		for _, bp in ipairs(temps) do
			bps.store:remove(bp.id)
		end
		if flush then
			bps.sync:flush_now()
		end
	end
	bus:on("session.stopped", function()
		clear_temporary_breakpoints(true)
	end)
	-- 没停住就结束（程序跑完了/被终止）：一次性断点同样要回收，否则它会留到下一次会话
	for _, ev in ipairs({ "session.terminated", "session.exited", "session.closed", "session.stopping" }) do
		bus:on(ev, function()
			clear_temporary_breakpoints(false)
		end)
	end

	-- 变量改了：监视表达式里可能引用了它，重新求值一次
	bus:on("variable.changed", function(p)
		local target = sessions[p.session_id] or session
		local w = ctx.watches
		if not (w and w:count() > 0 and target and target:phase() == "stopped") then
			return
		end
		env_mod.get().schedule(function()
			if target:phase() == "stopped" then
				w:refresh(target, { thread_id = target.stopped and target.stopped.thread_id })
			end
		end)
	end)

	if opts.breakpoint_file then
		local cancel
		local function save()
			if cancel then
				cancel()
				cancel = nil
			end
			cancel = env_mod.get().set_timeout(function()
				cancel = nil
				bps.persist.write(opts.breakpoint_file, bps.store, bps.registry)
			end, 300)
		end
		for _, ev in ipairs({
			"breakpoint.added",
			"breakpoint.removed",
			"breakpoint.cleared",
			"breakpoint.patched",
			"breakpoint.updated",
		}) do
			bus:on(ev, save)
		end
		local count = bps.persist.read(opts.breakpoint_file, bps.store, bps.registry)
		if count > 0 then
			log.write("info", "restored %d breakpoint(s) from %s", count, opts.breakpoint_file)
		end
	end

	-- 按项目持久化断点是插件的基础功能：默认开启，用户无需额外 setup。
	-- 关闭方式：core.setup({ breakpoint_state = false }) 或 let g:dap_core_no_persist = 1。
	local can_persist = vim
		and vim.fn
		and vim.fn.getcwd
		and vim.fn.stdpath
		and vim.api
		and vim.api.nvim_create_autocmd
		and vim.schedule
	local persist_off = vim and vim.g and vim.g.dap_core_no_persist == 1
	if opts.breakpoint_state ~= false and not persist_off and can_persist then
		local ok_bs, bs = pcall(require, "dap-ext.breakpoint_state")
		if ok_bs and type(bs.setup) == "function" then
			local bs_opts = type(opts.breakpoint_state) == "table" and opts.breakpoint_state or {}
			bs.setup(bs_opts)
		end
	end

	-- watch 默认也按项目持久化；显式 watch_file 则走单文件自动读写。
	-- 关闭方式：core.setup({ watch_state = false }) 或 let g:dap_core_no_persist = 1。
	if can_persist then
		local ok_ws, ws = pcall(require, "dap-ext.watch_state")
		if ok_ws and type(ws.setup) == "function" then
			local ws_opts = type(opts.watch_state) == "table" and opts.watch_state or {}
			if opts.watch_file then
				ws.setup({ file = opts.watch_file, notify = ws_opts.notify })
			elseif opts.watch_state ~= false and not persist_off then
				ws.setup(ws_opts)
			end
		end
	end

	return ctx
end

function M._ensure()
	if not ctx then
		M.setup()
	end
	sync_tables(ctx)
	return ctx
end

--- 写操作唯一入口。返回 result 或 nil + 结构化错误。
--- 契约：**永不抛异常**。任何内部错误都被规约成 table，便于脚本/AI 直接判断。
function M.apply(intent)
	local c = M._ensure()
	local ok, res, err = pcall(intent_mod.apply, c, intent)
	if not ok then
		return nil, Err.new("internal_error", tostring(res), { intent = intent })
	end
	return res, err
end

--- 编辑器锚点 → 断点候选 + 已存在的断点。UI 的"这行能不能下断点/现在有什么"就靠它。
--- 纯同步、只读、无副作用，可被抓帧测试。
function M.resolve(anchor)
	local c = M._ensure()
	if type(anchor) ~= "table" then
		return nil, Err.new("invalid_anchor", "anchor must be a table", { got = type(anchor) })
	end
	return {
		anchor = anchor,
		existing = c.breakpoints.store:at(anchor),
		candidates = (function()
			local out = {}
			for _, cand in ipairs(c.breakpoints.registry:candidates(anchor, c.session.caps)) do
				table.insert(out, { kind = cand.kind, label = cand.label, payload = cand.payload })
			end
			return out
		end)(),
	}
end

---@return table view
local function session_view(s)
	return {
		id = s.id,
		name = s.config_name,
		parent_id = s.parent_id,
		compound = s.compound,
		adapter = s.adapter and {
			type = s.adapter.type,
			name = s.adapter.name,
			request = s.adapter.request,
		} or nil,
		phase = s:phase(),
		exited = s.exited,
		exit_code = s.exit_code,
		capabilities = s.caps:raw(),
		capabilities_known = s.caps:known(),
		threads = s.threads_by_id,
		stopped = s.stopped,
	}
end

--- 读操作唯一入口。返回纯数据（可 JSON 序列化，可直接喂给 AI）。
--- 结构约定（UI 必须按这个读）：
---   sessions       活跃会话列表（当前 0 或 1 个）
---   active_session 活跃会话 id
---   phase/adapter/capabilities/threads  活跃会话的便捷别名（旧字段，等价于 sessions[1] 的同名字段）
function M.snapshot()
	local c = M._ensure()
	local view = session_view(c.session)
	local sessions = {}
	for _, s in pairs(c.sessions or {}) do
		local v = session_view(s)
		if v.phase ~= "detached" then
			table.insert(sessions, v)
		end
	end
	table.sort(sessions, function(a, b)
		return a.id < b.id
	end)
	-- 活跃会话排在第一个：UI 读 sessions[1] 就是"当前这个"
	for i, v in ipairs(sessions) do
		if v.id == view.id then
			table.remove(sessions, i)
			table.insert(sessions, 1, v)
			break
		end
	end
	return {
		sessions = sessions,
		active_session = view.phase ~= "detached" and view.id or nil,
		-- 兼容别名：单会话时代的历史字段，UI 请改用 sessions
		phase = view.phase,
		adapter = view.adapter,
		capabilities = view.capabilities,
		capabilities_known = view.capabilities_known,
		threads = view.threads,
		stopped = view.stopped,
		breakpoints = c.breakpoints.store:snapshot(),
		-- adapter 声明的异常过滤条件（UI 用来建 exception 断点：anchor = { filter = "raised" }）
		exception_filters = (function()
			local raw = c.session.caps:get("exception_filters")
			if type(raw) ~= "table" then
				return {}
			end
			local out = {}
			for _, f in ipairs(raw) do
				if type(f) == "table" and f.filter then
					table.insert(out, {
						filter = f.filter,
						label = f.label or f.filter,
						default = f.default == true,
						supports_condition = f.supportsCondition == true,
					})
				end
			end
			return out
		end)(),
		-- 进度（supportsProgressReporting）：UI 直接渲染，AI 可以用来判断"还在干活"
		progress = (function()
			local out = {}
			for _, id in ipairs(require("dap-core.util").keys(c.session.progress or {})) do
				table.insert(out, c.session.progress[id])
			end
			return out
		end)(),
		-- 配置与 adapter 也是"可被 UI/AI 读的状态"，不是 core 的内部细节
		configurations = c.configs:list(),
		inputs = c.configs:input_list(),
		watches = { list = c.watches:list(), count = c.watches:count() },
		compounds = c.configs:compound_list(),
		filetypes = c.configs.filetypes,
		adapters = c.adapters.list(),
		kinds = (function()
			local out = {}
			for _, d in ipairs(c.breakpoints.registry:kinds()) do
				table.insert(out, {
					name = d.name,
					label = d.label,
					position = d.position,
					scope = d.scope,
					request = d.request,
					capability = d.capability,
					capability_raw = d.capability and Caps.field(d.capability) or nil,
					modifiers = d.modifiers,
					modifiers_raw = d.modifiers and (function()
						local out = {}
						for field, cap in pairs(d.modifiers) do
							out[field] = Caps.field(cap)
						end
						return out
					end)() or nil,
					available = c.breakpoints.registry:enabled_for(d.name, c.session.caps),
					-- 能否从编辑器锚点直接建立（决定 UI 是否在有光标时提供该类型）
					anchorable = d.from_anchor ~= nil,
				})
			end
			return out
		end)(),
	}
end

--- 订阅。事件名见 DESIGN.md 第 4 节；返回可 off 的句柄。
function M.on(event, fn, opts)
	return M._ensure().bus:on(event, fn, opts)
end

function M.off(handle)
	if handle and handle.off then
		handle.off()
	end
end

function M.intents()
	return intent_mod.TYPES
end

--- 扩展点：注册一种新的断点类型（不改 core 任何文件）
function M.register_breakpoint_kind(name, descriptor)
	local c = M._ensure()
	return c.breakpoints.registry:register(name, descriptor)
end

--- 异步只读查询。core 只做协议层封装，不做语义（不回跳转、不弹窗）。
--- 查询名与 DAP 请求的对应关系在 dap_spec.lua；这里只放参数适配。
local function pick_session(c, args)
	if type(args) == "table" and args.session_id then
		local s = c.sessions[args.session_id]
		if not s then
			return nil,
				Err.new("unknown_session", "no session with id " .. tostring(args.session_id), {
					sessions = (function()
						local out = {}
						for id in pairs(c.sessions) do
							table.insert(out, id)
						end
						return out
					end)(),
				})
		end
		return s
	end
	return c.session
end

local QUERY = {
	configurations = function(c, _, _, cb)
		local out = c.configs:list()
		if cb then
			cb(nil, out)
		end
		return out
	end,
	threads = function(_, s, _, cb)
		return s:threads(cb)
	end,
	stack_trace = function(_, s, args, cb)
		return s:stack_trace(args.thread_id, cb)
	end,
	scopes = function(_, s, args, cb)
		return s:scopes(args.frame_id, cb)
	end,
	variables = function(_, s, args, cb)
		-- 两种写法都收：UI 习惯 reference，DAP 原文是 variablesReference
		local reference = args.reference or args.variablesReference
		local opts
		if args.start or args.count or args.filter then
			opts = { start = args.start, count = args.count, filter = args.filter }
		end
		return s:variables(reference, opts, cb)
	end,
	set_variable = function(_, s, args, cb)
		return s:set_variable(args, cb)
	end,
	set_expression = function(_, s, args, cb)
		return s:set_expression(args, cb)
	end,
	source = function(_, s, args, cb)
		return s:source(args, cb)
	end,
	modules = function(_, s, args, cb)
		return s:modules({ start = args.start, count = args.count }, cb)
	end,
	loaded_sources = function(_, s, _, cb)
		return s:loaded_sources(cb)
	end,
	goto_targets = function(_, s, args, cb)
		return s:goto_targets(args, cb)
	end,
	completions = function(_, s, args, cb)
		return s:completions(args, cb)
	end,
	step_in_targets = function(_, s, args, cb)
		return s:step_in_targets(args.frame_id, cb)
	end,
	exception_info = function(_, s, args, cb)
		return s:exception_info(args.thread_id, cb)
	end,
	disassemble = function(_, s, args, cb)
		return s:disassemble(args, cb)
	end,
	read_memory = function(_, s, args, cb)
		return s:read_memory(args, cb)
	end,
	write_memory = function(_, s, args, cb)
		return s:write_memory(args, cb)
	end,
	["goto"] = function(_, s, args, cb)
		return s:goto_request(args, cb)
	end,
	data_breakpoint_info = function(_, s, args, cb)
		return s:data_breakpoint_info({
			variables_reference = args.variables_reference or args.variablesReference,
			name = args.name,
			frame_id = args.frame_id or args.frameId,
		}, cb)
	end,
	breakpoint_locations = function(_, s, args, cb)
		return s:breakpoint_locations(args, cb)
	end,
	locations = function(_, s, args, cb)
		return s:locations(args, cb)
	end,
	evaluate = function(_, s, args, cb)
		return s:evaluate(args.expression, args.frame_id, args.context, cb)
	end,
	request = function(_, s, args, cb)
		return s:request(args.command, args.arguments, cb)
	end,
}

local QUERY_NAMES = (function()
	local out = {}
	for name in pairs(QUERY) do
		table.insert(out, name)
	end
	table.sort(out)
	return out
end)()

function M.queries()
	return QUERY_NAMES
end

function M.query(name, args, cb)
	local c = M._ensure()
	local handler = QUERY[name]
	if not handler then
		return nil, Err.new("unknown_query", "unknown query: " .. tostring(name))
	end
	if name == "configurations" then
		return handler(c, nil, {}, cb)
	end
	local s, perr = pick_session(c, args)
	if not s then
		if cb then
			cb(perr)
		end
		return nil, perr
	end
	local a = args
	if type(a) == "number" and name == "variables" then
		a = { reference = a }
	elseif type(a) ~= "table" then
		a = {}
	end
	return handler(c, s, a, cb)
end

-- ── 便捷访问（只读；写操作一律走 apply）────────────────────────────────────

--- 活跃会话（或指定 id 的会话）
function M.session(id)
	local c = M._ensure()
	if id then
		return c.sessions[id]
	end
	return c.session
end

--- 所有登记过的会话 id（含已 detached 的，UI 可以据此展示"上次会话"）
function M.sessions()
	local c = M._ensure()
	local out = {}
	for id, s in pairs(c.sessions) do
		table.insert(out, {
			id = id,
			phase = s:phase(),
			name = s.adapter and s.adapter.name,
			compound = s.compound,
		})
	end
	table.sort(out, function(a, b)
		return a.id < b.id
	end)
	return out
end

function M.breakpoints()
	return M._ensure().breakpoints
end

--- 直接启动会话（等价于 apply({type="session.start", spec=...})）
function M.start(spec)
	return M.apply({ type = "session.start", spec = spec })
end

function M.stop(reason)
	return M.apply({ type = "session.stop", reason = reason })
end

--- 重启（等价于 apply({type="session.restart", ...})）
function M.restart(opts)
	opts = opts or {}
	return M.apply({ type = "session.restart", arguments = opts.arguments, mode = opts.mode })
end

--- 变量替换上下文：${workspaceFolder} / ${file} / ${input:...}
--- 显式传入优先，其次问 env（纯 Lua 宿主没有这两个概念时就报 unresolved_variable）。
function M._config_context()
	return M._ensure().config_context()
end

--- 启动一个 configuration。target 可以是名字、下标、或直接给一张表。
---@param target string|integer|table
---@param overrides table? 覆盖字段（等价于 nvim-dap picker 里改参数）
function M.launch(target, overrides)
	if type(target) == "table" then
		return M.apply({ type = "session.launch", config = target, overrides = overrides })
	end
	return M.apply({ type = "session.launch", name = target, overrides = overrides })
end

--- 断点落盘：只存用户意图（描述符 persist 白名单），不存 adapter 反馈。
--- watch 列表（表达式 + 最近一次求值结果）；UI/AI 共用这一份。
function M.watches()
	return M._ensure().watches:list()
end

function M.add_watch(expression, opts)
	return M._ensure().watches:add(expression, opts)
end

function M.remove_watch(id)
	return M._ensure().watches:remove(id)
end

--- 运行到光标：在 line 上放一个一次性断点（path 默认当前文件），下发后继续。
---@param line integer
---@param opts { path:string?, session_id:string?, thread_id:string? }?
function M.run_to_cursor(line, opts)
	opts = opts or {}
	local intent = { type = "session.run_to_cursor", line = line }
	for k, v in pairs(opts) do
		intent[k] = v
	end
	return M.apply(intent)
end

--- 改变量的值（需要 supportsSetVariable）。成功后发 `variable.changed`。
function M.set_variable(args, cb)
	local c = M._ensure()
	local s = c.session
	if not s then
		return nil, Err.new("no_session", "no active session")
	end
	local kw = { session_id = s.id }
	return c:apply({
		type = "variable.set",
		variables_reference = args.variables_reference or args.variablesReference,
		name = args.name,
		value = args.value,
		session_id = args.session_id or kw.session_id,
	}),
		cb
end

--- 给表达式赋值（需要 supportsSetExpression）。省略 frame_id 时用栈顶帧。
function M.set_expression(args, cb)
	return M.apply({
		type = "expression.set",
		expression = args.expression,
		value = args.value,
		frame_id = args.frame_id or args.frameId,
		session_id = args.session_id,
	}),
		cb
end

--- 手动重新求值（面板里的 `r`）。需要会话停住才有意义。
function M.refresh_watches(opts, cb)
	local c = M._ensure()
	local s = c.session
	if not s or s:phase() ~= "stopped" then
		c.watches:reset_results()
		if cb then
			cb(nil, {})
		end
		return
	end
	c.watches:refresh(s, opts, cb)
end

--- 落盘（只存表达式，不存结果）。
function M.save_watches(path)
	local c = M._ensure()
	path = path or c.opts.watch_file
	if not path then
		return nil, Err.new("no_path", "no watch_file configured")
	end
	local Json = require("dap-core.json")
	local encoded, eerr = Json.encode({ version = 1, watches = watch_mod.dump(c.watches:list()) })
	if not encoded then
		return nil, eerr
	end
	local f, oerr = io.open(path, "w")
	if not f then
		return nil, Err.new("persist_failed", "cannot write " .. tostring(path), { error = oerr })
	end
	f:write(encoded)
	f:close()
	return true
end

function M.load_watches(path)
	local c = M._ensure()
	path = path or c.opts.watch_file
	if not path then
		return 0, Err.new("no_path", "no watch_file configured")
	end
	local f = io.open(path, "r")
	if not f then
		return 0, Err.new("persist_failed", "cannot read " .. tostring(path))
	end
	local text = f:read("*a")
	f:close()
	local Json = require("dap-core.json")
	local decoded, derr = Json.decode(text)
	if not decoded then
		return 0, derr
	end
	local count = 0
	for _, item in ipairs(watch_mod.load(decoded and decoded.watches)) do
		-- 同表达式合并到已有项（避免重复 load 产生重复行）。
		local w = c.watches:find(item.expression) or c.watches:add(item.expression, { label = item.label })
		if w then
			w.label = item.label
			w.enabled = item.enabled
			if not w.enabled then
				w.result, w.error = nil, nil
			end
			count = count + 1
		end
	end
	return count
end

--- setup{ breakpoint_file = path } 会在启动时自动读取、变更时自动写回。
function M.save_breakpoints(path)
	local c = M._ensure()
	path = path or c.opts.breakpoint_file
	if not path then
		return nil, Err.new("no_path", "no breakpoint_file configured")
	end
	return c.breakpoints.persist.write(path, c.breakpoints.store, c.breakpoints.registry)
end

---@return integer count, table? err
function M.load_breakpoints(path)
	local c = M._ensure()
	path = path or c.opts.breakpoint_file
	if not path then
		return 0, Err.new("no_path", "no breakpoint_file configured")
	end
	return c.breakpoints.persist.read(path, c.breakpoints.store, c.breakpoints.registry)
end

--- 兼容旧 API：core.configurations() 返回扁平配置列表；
--- 也可以直接用 core.configurations[filetype] = { ... } 的纯表写法。
setmetatable(M.configurations, {
	__call = function(_, filetype)
		local c = M._ensure()
		if filetype ~= nil then
			return c.configs:configurations_for(filetype)
		end
		return c.configs:list()
	end,
})

--- 兼容旧 API：core.adapters() 返回 adapter type 名列表；
--- 也可以直接用 core.adapters.<name> = { ... } 的纯表写法。
setmetatable(M.adapters, {
	__call = function()
		return M._ensure().adapters.list()
	end,
})

--- 注册 adapter（机制层；普通用户直接写 core.adapters.<name> = {...} 即可）
function M.register_adapter(def)
	return M._ensure().adapters.register(def)
end

--- 某个 filetype 下的配置列表（纯配置表）；省略 filetype 时取当前 buffer。
function M.configurations_for(filetype)
	local c = M._ensure()
	local ft = filetype
	if ft == nil then
		local env = env_mod.get()
		ft = env and env.filetype and env.filetype()
	end
	if not ft then
		return {}
	end
	return c.configs:configurations_for(ft)
end

--- 注册一种传输方式（stdio / tcp / spawn_tcp 是内建的）。
--- 这是 core 唯一暴露的"传输扩展点"：websocket、named pipe 之类从这里进来。
---@param name string
---@param open fun(spec:table, handlers:table): table?, table?
function M.register_transport(name, open)
	return require("dap-core.transport").register_kind(name, open)
end

--- 已注册的传输方式名字（排好序）。
function M.transports()
	return require("dap-core.transport").kind_names()
end

--- 文件类型 → 配置名的映射。
function M.filetypes()
	return M._ensure().configs.filetypes
end

--- "当前文件类型默认用哪条配置"；给 UI 的 launch 无参入口用。
---@param filetype string? 省略则取当前 buffer 的 filetype
---@return table|nil configuration
function M.default_configuration(filetype)
	local c = M._ensure()
	local ft = filetype
	if ft == nil then
		local env = require("dap-core.env").get()
		ft = env and env.filetype and env.filetype()
	end
	if not ft then
		return nil
	end
	return c.configs:configuration_for(ft)
end

--- 所有 compound（"同时启动多个配置"）。没有就返回空表。
function M.compounds()
	return M._ensure().configs:compound_list()
end

--- 所有 ${input:...} 定义（带当前值与 missing 标记）。
function M.inputs()
	local c = M._ensure()
	return c.configs:input_list()
end

function M.schema_for(type_name, request)
	return require("dap-core.schema").get(type_name, request)
end

--- 配置表单字段：adapter 有 configurationAttributes 就用它（UI/AI 唯一的字段来源），
--- 没有就返回 nil（调用方自己决定怎么退化）。
function M.config_fields(type_name, request, config)
	local attrs = require("dap-core.schema").get(type_name, request)
	if not attrs then
		return nil
	end
	return require("dap-core.schema").fields(attrs, config)
end

--- 线日志：配置 + 读取（UI 可以用它渲染 :DapShowLog）
--- 内部状态（:checkhealth / 测试用，不要依赖其形状）。
function M._ctx()
	return ctx
end

function M.log(opts)
	if opts then
		log.configure(opts)
	end
	return {
		tail = log.tail,
		clear = log.clear,
		enabled = log.enabled,
		level = log.level,
	}
end

return M
