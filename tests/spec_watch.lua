-- tests/spec_watch.lua
-- 监视表达式：core 侧的列表语义 + 按帧求值 + 会话控制意图（resume/pause/step）。

local Watch = require("dap-core.watch")
local Bus = require("dap-core.bus")
local intent = require("dap-core.intent")

local function counters(bus, event)
	local n = 0
	bus:on(event, function()
		n = n + 1
	end)
	return function()
		return n
	end
end

local function fake_session(opts)
	opts = opts or {}
	local s = {
		id = "s1",
		stopped = opts.stopped == nil and { thread_id = 1, reason = "breakpoint" } or opts.stopped,
		calls = {},
		threads_by_id = { [1] = { id = 1, name = "MainThread" } },
		extra = opts.extra or {},
	}
	function s:phase()
		return self.stopped and "stopped" or "running"
	end
	function s:stack_trace(thread_id, cb)
		self.calls[#self.calls + 1] = { kind = "stack_trace", thread_id = thread_id }
		cb(nil, { { id = 7, name = "main" } })
	end
	function s:evaluate(expression, frame_id, context, cb)
		self.calls[#self.calls + 1] =
			{ kind = "evaluate", expression = expression, frame_id = frame_id, context = context }
		if opts.fail and opts.fail[expression] then
			cb({ message = opts.fail[expression] }, nil)
		else
			local body = {
				result = opts.values and opts.values[expression] or ("<" .. expression .. ">"),
				type = "int",
			}
			for k, v in pairs(self.extra or {}) do
				body[k] = v
			end
			cb(nil, body)
		end
	end
	function s:continue(thread_id)
		self.calls[#self.calls + 1] = { kind = "continue", thread_id = thread_id }
		return true
	end
	function s:step(kind, thread_id)
		self.calls[#self.calls + 1] = { kind = "step", step = kind, thread_id = thread_id }
		return true
	end
	function s:pause(thread_id)
		self.calls[#self.calls + 1] = { kind = "pause", thread_id = thread_id }
		return true
	end
	return s
end

describe("watch 列表", function()
	it("加、去重、去空白", function()
		local bus = Bus.new()
		local w = Watch.new({ bus = bus })
		local a = assert(w:add("  x + 1  "))
		assert_eq("x + 1", a.expression)
		local again = assert(w:add("x + 1"))
		assert_eq(a.id, again.id)
		assert_eq(1, w:count())
	end)

	it("空表达式被拒", function()
		local w = Watch.new()
		local res, err = w:add("   ")
		assert_eq(nil, res)
		assert_eq("invalid_expression", err.code)
	end)

	it("上限", function()
		local w = Watch.new()
		for i = 1, Watch.MAX_WATCHES do
			assert(w:add("v" .. i))
		end
		local res, err = w:add("one-too-many")
		assert_eq(nil, res)
		assert_eq("too_many_watches", err.code)
	end)

	it("删不存在的报错；删掉会发事件", function()
		local bus = Bus.new()
		local removed = counters(bus, "watch.removed")
		local w = Watch.new({ bus = bus })
		local a = assert(w:add("x"))
		local res, err = w:remove("nope")
		assert_eq(nil, res)
		assert_eq("unknown_watch", err.code)
		assert(w:remove(a.id))
		assert_eq(1, removed())
		assert_eq(0, w:count())
	end)

	it("停用会清掉上次结果（不留过期值）", function()
		local w = Watch.new()
		local a = assert(w:add("x"))
		w:update(a.id, { result = { value = "1" } })
		assert_eq("1", w:get(a.id).result.value)
		local t = assert(w:toggle(a.id))
		assert_eq(false, t.enabled)
		assert_eq(nil, t.result)
	end)
end)

describe("watch 求值", function()
	it("停住时按第一帧求值，顺序发，context=watch", function()
		local bus = Bus.new()
		local updated = counters(bus, "watch.updated")
		local w = Watch.new({ bus = bus })
		local a = assert(w:add("x"))
		local b = assert(w:add("y"))
		local s = fake_session({ values = { x = "1", y = "2" } })
		local done
		w:refresh(s, {}, function(err, results)
			done = { err = err, results = results }
		end)
		assert_eq(nil, done.err)
		assert_eq("1", w:get(a.id).result.value)
		assert_eq("2", w:get(b.id).result.value)
		assert_eq("1", done.results[a.id].result.value)
		-- 第一次是 stack_trace（线程来自 stopped.thread_id），之后两次 evaluate
		assert_eq("stack_trace", s.calls[1].kind)
		assert_eq(1, s.calls[1].thread_id)
		assert_eq("evaluate", s.calls[2].kind)
		assert_eq(7, s.calls[2].frame_id)
		assert_eq("watch", s.calls[2].context)
		assert_eq(updated(), 2)
	end)

	it("求值结果保留 locationReference，并在 resume/reset 后随结果清掉", function()
		local w = Watch.new()
		local a = assert(w:add("x"))
		local s = fake_session({
			values = { x = "1" },
			extra = { valueLocationReference = 12, declarationLocationReference = 34 },
		})
		w:refresh(s, {}, function() end)
		local result = w:get(a.id).result
		assert_eq(12, result.value_location_reference)
		assert_eq(34, result.declaration_location_reference)
		-- 只换 locationReference 也要触发更新，避免留下过期引用
		local w2 = Watch.new()
		local a2 = assert(w2:add("x"))
		local s2 = fake_session({ values = { x = "1" }, extra = { valueLocationReference = 1 } })
		w2:refresh(s2, {}, function() end)
		s2.extra.valueLocationReference = 2
		w2:refresh(s2, {}, function() end)
		assert_eq(2, w2:get(a2.id).result.value_location_reference)
		w2:reset_results()
		assert_eq(nil, w2:get(a2.id).result)
	end)

	it("求值失败写成 error，不炸整个流程", function()
		local w = Watch.new()
		local a = assert(w:add("boom"))
		local b = assert(w:add("ok"))
		local s = fake_session({ fail = { boom = "name 'boom' is not defined" }, values = { ok = "42" } })
		w:refresh(s, {}, function() end)
		assert_eq("name 'boom' is not defined", w:get(a.id).error)
		assert_eq(nil, w:get(a.id).result)
		assert_eq("42", w:get(b.id).result.value)
	end)

	it("停用的表达式不求值", function()
		local w = Watch.new()
		local a = assert(w:add("x"))
		assert(w:add("y"))
		w:toggle(a.id)
		local s = fake_session()
		w:refresh(s, {}, function() end)
		local evaluated = 0
		for _, c in ipairs(s.calls) do
			if c.kind == "evaluate" then
				evaluated = evaluated + 1
			end
		end
		assert_eq(1, evaluated)
		assert_eq(nil, w:get(a.id).result)
	end)

	it("没有停住会话就清结果", function()
		local w = Watch.new()
		local a = assert(w:add("x"))
		w:update(a.id, { result = { value = "1" } })
		local called
		w:refresh(fake_session({ stopped = false }), {}, function(err)
			called = err
		end)
		assert_eq(nil, called)
		assert_eq(nil, w:get(a.id).result)
	end)

	it("reset 只在真有结果时发一次事件", function()
		local bus = Bus.new()
		local updates = counters(bus, "watch.updated")
		local w = Watch.new({ bus = bus })
		local a = assert(w:add("x"))
		w:reset_results()
		assert_eq(0, updates())
		w:update(a.id, { result = { value = "1" } })
		w:reset_results()
		w:reset_results()
		assert_eq(2, updates()) -- update 一次 + reset 一次
	end)
end)

describe("watch 落盘格式", function()
	it("dump 只带表达式/标签/启停，load 认字符串简写", function()
		local items = Watch.dump({
			{ id = "w1", expression = "x", label = "X", enabled = false, result = { value = "1" } },
		})
		assert_eq("x", items[1].expression)
		assert_eq(nil, items[1].result)
		local back = Watch.load({ "a", { expression = "b", enabled = false }, { nope = 1 } })
		assert_eq(2, #back)
		assert_eq(true, back[1].enabled)
		assert_eq(false, back[2].enabled)
	end)
end)

describe("会话控制意图", function()
	local function ctx_for(s)
		return { session = s, sessions = { s1 = s }, bus = Bus.new() }
	end

	it("resume 用停住的线程", function()
		local s = fake_session()
		local res = assert(intent.apply(ctx_for(s), { type = "session.resume" }))
		assert_eq(1, res.thread_id)
		assert_eq("continue", s.calls[#s.calls].kind)
	end)

	it("resume 没有线程时报 no_thread", function()
		local s = fake_session({ stopped = { reason = "pause" } })
		s.threads_by_id = {}
		local res, err = intent.apply(ctx_for(s), { type = "session.resume" })
		assert_eq(nil, res)
		assert_eq("no_thread", err.code)
	end)

	it("step 透传 kind，pause 用同一线程", function()
		local s = fake_session()
		assert(intent.apply(ctx_for(s), { type = "session.step", kind = "stepIn" }))
		assert_eq("stepIn", s.calls[#s.calls].step)
		assert(intent.apply(ctx_for(s), { type = "session.pause" }))
		assert_eq("pause", s.calls[#s.calls].kind)
	end)

	it("step 缺 kind 被拦（显式意图，不猜默认值）", function()
		local s = fake_session()
		local res, err = intent.apply(ctx_for(s), { type = "session.step" })
		assert_eq(nil, res)
		assert_eq("invalid_intent", err.code)
	end)

	it("watch 意图增删清", function()
		local s = fake_session()
		local ctx = ctx_for(s)
		ctx.watches = Watch.new({ bus = ctx.bus })
		local add = assert(intent.apply(ctx, { type = "watch.add", expression = "x" }))
		assert_eq("x", add.watch.expression)
		assert(intent.apply(ctx, { type = "watch.toggle", id = add.watch.id }))
		assert_eq(false, add.watch.enabled)
		assert(intent.apply(ctx, { type = "watch.remove", id = add.watch.id }))
		assert_eq(0, ctx.watches:count())
		assert(intent.apply(ctx, { type = "watch.clear" }))
	end)
end)

describe("dap-ext.watch_state 文件名", function()
	local ws = require("dap-ext.watch_state")
	it("不同项目根映射到不同文件且包含可读名", function()
		local a = ws.file_for("/Users/x/proj-a", "/tmp/watches")
		local b = ws.file_for("/Users/x/proj-b", "/tmp/watches")
		assert_true(a ~= b)
		assert_true(a:find("/tmp/watches/", 1, true), a)
		assert_true(a:find("Users_x_proj-a", 1, true), a)
	end)
end)
