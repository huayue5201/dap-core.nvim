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
	self.scopes = nil
	self:load_scopes(frame)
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

function Model:ensure_vars(ref, opts)
	local gen = self._gen
	self.loading[ref] = true
	-- 注意 core.query 的入参名是 reference（不是 DAP 的 variablesReference）
	local args = { reference = ref }
	for k, v in pairs(opts or {}) do
		args[k] = v
	end
	self.core.query("variables", args, function(err, vars)
		if gen ~= self._gen then
			return
		end
		self.loading[ref] = nil
		if err then
			self.vars[ref] = { error = tostring(err.message or err) }
		else
			self.vars[ref] = vars or {}
		end
		self:_changed()
	end)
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
	self.section = name
	self:_changed()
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
		section = self.section,
		phase = session and session.phase,
	}
end

--- 行（含 row 元数据，view 用来做光标映射）。
function Model:rows(snap)
	return Tree.rows(self:view_state(snap))
end

M.Tree = Tree

return M
