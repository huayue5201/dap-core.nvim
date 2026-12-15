-- dap-ui/panel/model.lua
-- 面板的 view-model：栈帧、作用域、变量树的展开状态。
--
-- 这是允许存在的"UI 真值"：它们都是 core 数据的投影 + 用户展开意图，
-- 随时可以整体丢弃重建（stopped/resumed 就丢）。凡是 adapter 会变的东西
-- （断点 status、sessions、threads）一律不在这里存。
--
-- 所有请求走 core.query（异步、只读），没有一条走 session:request。

local Tree = require("dap-ui.panel.tree")

local M = {}

local Model = {}
Model.__index = Model

function M.new(core)
	return setmetatable({
		core = core,
		threads = {},
		frames = nil, -- { {frame}, errors = {...} }
		scopes = nil,
		vars = {}, -- ref -> { variable, ... } | { error = "..." }
		expanded = {}, -- node_id -> true
		selected_thread = nil,
		selected_frame = nil,
		loading = {},
		console = {},
		-- 变量分页：ref -> { has_more, size }
		pages = {},
		-- 模块 section：adapter 给的扁平列表，切 section 时才问
		modules = nil,
		modules_mode = "modules",
		version = 0,
		_gen = 0,
		_listeners = {},
	}, Model)
end

function Model:on_change(fn)
	table.insert(self._listeners, fn)
	return function()
		for i, f in ipairs(self._listeners) do
			if f == fn then
				table.remove(self._listeners, i)
				return
			end
		end
	end
end

function Model:_changed()
	self.version = self.version + 1
	for _, fn in ipairs(self._listeners) do
		pcall(fn, self)
	end
end

local CONSOLE_MAX = 500

--- 往 console section 追加一段（多行会拆成多行；超过上限丢最老的）。
function Model:console_append(text, kind)
	for _, row in ipairs(Tree.console_rows(text, kind)) do
		table.insert(self.console, row)
	end
	local extra = #self.console - CONSOLE_MAX
	for _ = 1, extra do
		table.remove(self.console, 1)
	end
	self:_changed()
end

--- 一次追加多条（RTT/日志批量）：只触发一次重绘，避免每条 output 都全量重排。
---@param items { {text:string, kind:string?} }[]
function Model:console_append_batch(items)
	if type(items) ~= "table" or #items == 0 then
		return
	end
	for _, it in ipairs(items) do
		for _, row in ipairs(Tree.console_rows(it.text, it.kind)) do
			table.insert(self.console, row)
		end
	end
	local extra = #self.console - CONSOLE_MAX
	for _ = 1, extra do
		table.remove(self.console, 1)
	end
	self:_changed()
end

function Model:console_clear()
	self.console = {}
	self:_changed()
end

--- 会话推进/重置：所有 adapter 派生数据作废。
function Model:reset(opts)
	opts = opts or {}
	self._gen = self._gen + 1
	self.frames, self.scopes = nil, nil
	self.vars = {}
	self.pages = {}
	self.expanded = {}
	self.loading = {}
	if not opts.keep_thread then
		self.selected_thread = nil
	end
	self.selected_frame = nil
	self:_changed()
end

--- 从 snapshot 同步线程列表（线程是 core 维护的，这里只做投影）。
function Model:sync_threads(snap)
	local session = snap and snap.sessions and snap.sessions[1]
	local list = {}
	local src = (session and session.threads) or {}
	for _, t in pairs(src) do
		table.insert(list, t)
	end
	table.sort(list, function(a, b)
		return (a.id or 0) < (b.id or 0)
	end)
	self.threads = list
	if self.selected_thread == nil and #list == 1 then
		self.selected_thread = list[1].id
	end
end

function Model:on_stopped(payload)
	self._gen = self._gen + 1
	self.frames, self.scopes = nil, nil
	self.vars = {}
	self.pages = {}
	self.expanded = {}
	self.selected_frame = nil
	self.selected_thread = payload and payload.thread_id or self.selected_thread
	self:load_threads()
	self:load_frames()
end

--- 线程名要问 adapter（thread 事件只给 id，名字是 "Unknown"）。
function Model:load_threads()
	local gen = self._gen
	self.core.query("threads", {}, function()
		if gen ~= self._gen then
			return
		end
		pcall(function()
			self:sync_threads(self.core.snapshot())
		end)
		self:_changed()
	end)
end

function Model:load_frames()
	local tid = self.selected_thread
	if not tid then
		return
	end
	local gen = self._gen
	self.core.query("stack_trace", { thread_id = tid }, function(err, frames)
		if gen ~= self._gen then
			return
		end
		if err then
			self.frames = { error = tostring(err.message or err) }
		else
			self.frames = frames or {}
		end
		-- 默认选中第一帧并展开它的作用域：打断点九成是想看当前位置
		if not self.selected_frame and self.frames[1] then
			self:select_frame(self.frames[1])
			return
		end
		self:_changed()
	end)
end

function Model:select_thread(id)
	if self.selected_thread == id then
		return
	end
	self.selected_thread = id
	self.frames, self.scopes = nil, nil
	self.selected_frame = nil
	self.expanded = {}
	self:_changed()
	self:load_frames()
end

function Model:select_frame(frame)
	if not frame then
		return
	end
	self.selected_frame = frame.id
	pcall(require("dap-ui.frame").set, frame.id)
	self.scopes = nil
	self:load_scopes(frame)
	-- 监视表达式要在"当前选中的帧"里求值（否则外层帧的局部变量会报 undeclared）
	if self.core.refresh_watches then
		pcall(self.core.refresh_watches, { frame_id = frame.id })
	end
end

function Model:load_scopes(frame)
	local gen = self._gen
	self.core.query("scopes", { frame_id = frame.id }, function(err, scopes)
		if gen ~= self._gen then
			return
		end
		if err then
			self.scopes = {}
		else
			self.scopes = scopes or {}
		end
		self:_changed()
	end)
end

--- 展开某个作用域/变量：第一次展开时才去问 adapter（惰性）。
function Model:toggle(node_id, ref)
	if not ref or ref <= 0 then
		return
	end
	if self.expanded[node_id] then
		self.expanded[node_id] = nil
		self:_changed()
		return
	end
	self.expanded[node_id] = true
	if not self.vars[ref] then
		self:ensure_vars(ref)
	else
		self:_changed()
	end
end

--- 一次拉多少。adapter 不支持分页时会忽略 start/count 直接全给，结果一样。
local PAGE_SIZE = 100

function Model:ensure_vars(ref, opts)
	opts = opts or {}
	local gen = self._gen
	local append = opts.append == true
	local start = 0
	if append then
		start = #(self.vars[ref] or {})
	end
	self.loading[ref] = true
	-- 注意 core.query 的入参名是 reference（不是 DAP 的 variablesReference）
	local args = { reference = ref, start = start, count = PAGE_SIZE }
	for k, v in pairs(opts) do
		if k ~= "append" then
			args[k] = v
		end
	end
	self.core.query("variables", args, function(err, vars)
		if gen ~= self._gen then
			return
		end
		self.loading[ref] = nil
		if err then
			if append then
				-- 追加失败不要毁掉已经拿到的那些
				self.pages[ref] = { has_more = false, size = start, error = tostring(err.message or err) }
			else
				self.vars[ref] = { error = tostring(err.message or err) }
			end
		else
			vars = vars or {}
			if append then
				local cur = self.vars[ref] or {}
				for _, v in ipairs(vars) do
					cur[#cur + 1] = v
				end
				self.vars[ref] = cur
			else
				self.vars[ref] = vars
			end
			local size = start + #vars
			-- 只有"正好拉满一页"才认为后面还有；少一个就是到底了
			self.pages[ref] = { has_more = #vars >= PAGE_SIZE, size = size }
		end
		self:_changed()
	end)
end

--- 拉下一页（面板里的"加载更多"行走这里）。
function Model:load_more(ref)
	if self.loading[ref] then
		return
	end
	if not (self.pages[ref] and self.pages[ref].has_more) then
		return
	end
	self:ensure_vars(ref, { append = true })
end

--- 当前选中的帧对象（执行入口需要 instructionPointer 之类的字段，光有 id 不够）。
function Model:selected_frame_node()
	for _, f in ipairs(self.frames or {}) do
		if f.id == self.selected_frame then
			return f
		end
	end
	return nil
end

--- 折叠所有变量（保留线程/帧选择）。
function Model:collapse_all()
	self.expanded = {}
	self:_changed()
end

--- 重新读当前作用域/变量的值（刷新按钮用）。
function Model:refresh_values()
	self.vars = {}
	self.scopes = nil
	if self.selected_frame then
		for _, f in ipairs(self.frames or {}) do
			if f.id == self.selected_frame then
				self:load_scopes(f)
				break
			end
		end
	end
end

--- 当前面板要画的状态（交给 tree.lua）。
function Model:set_section(name)
	local changed = self.section ~= name
	self.section = name
	if name == "modules" and (changed or self.modules == nil) then
		self:_changed()
		return self:load_modules()
	end
	self:_changed()
end

--- 模块 / 已加载源码。adapter 变了（重启、换会话）就作废重取。
function Model:reset_modules()
	self._modules_gen = (self._modules_gen or 0) + 1
	self.modules = nil
	if self.section == "modules" then
		self:load_modules()
	end
end

--- adapter 能力位。返回 nil = 还不知道（还没收到 initialize 响应），
--- true/false = 明确支持/不支持。capabilities 非空但缺这个字段，按"不支持"处理：
--- DAP 里 false 和"没写"是一个意思，而缺失时发请求可能永远等不到响应。
local function caps_flag(snap, flag)
	local caps = snap and snap.capabilities
	if type(caps) ~= "table" or next(caps) == nil then
		return nil
	end
	local v = caps[flag]
	return v == true
end

function Model:load_modules()
	local mode = self.modules_mode or "modules"
	-- 模块列表和"停在哪一帧"无关，所以不用 _gen（stopped 会一直 bump 它），
	-- 只用一个自己的令牌：重复请求/切模式时旧的响应作废。
	self._modules_gen = (self._modules_gen or 0) + 1
	local gen = self._modules_gen
	self.modules = { mode = mode, loading = true }
	self:_changed()
	local snap = self.core.snapshot()
	local flag = mode == "sources" and "supportsLoadedSourcesRequest" or "supportsModulesRequest"
	if caps_flag(snap, flag) == false then
		self.modules = {
			mode = mode,
			error = "adapter does not support" .. (mode == "sources" and " loadedSources" or " modules"),
		}
		self:_changed()
		return
	end
	local function done(err, list)
		if gen ~= self._modules_gen then
			return
		end
		if err then
			self.modules = { mode = mode, error = tostring(err.message or err) }
		else
			self.modules = { mode = mode, list = list or {} }
		end
		self:_changed()
	end
	if mode == "sources" then
		self.core.query("loaded_sources", {}, function(err, sources)
			done(err, sources)
		end)
	else
		self.core.query("modules", {}, function(err, body)
			if err then
				return done(err)
			end
			done(nil, type(body) == "table" and body.modules or nil)
		end)
	end
end

--- 在"Modules"和"已加载源码"之间切。
function Model:toggle_modules_mode()
	self.modules_mode = (self.modules_mode == "modules") and "sources" or "modules"
	self:load_modules()
end

function Model:view_state(snap)
	local session = snap and snap.sessions and snap.sessions[1]
	return {
		threads = self.threads,
		frames = self.frames,
		scopes = self.scopes,
		vars = self.vars,
		expanded = self.expanded,
		selected_thread = self.selected_thread,
		selected_frame = self.selected_frame,
		breakpoints = snap and snap.breakpoints and snap.breakpoints.list or {},
		watches = snap and snap.watches and snap.watches.list or {},
		console = self.console,
		modules = self.modules,
		pages = self.pages,
		sessions = snap and snap.sessions or {},
		section = self.section,
		phase = session and session.phase,
		snap = snap,
	}
end

--- 行（含 row 元数据，view 用来做光标映射）。
function Model:rows(snap)
	return Tree.rows(self:view_state(snap))
end

M.Tree = Tree

return M
