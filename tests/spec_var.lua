-- tests/spec_var.lua
-- 变量赋值（setVariable / setExpression）与运行到光标（一次性断点）。

-- describe/it/assert 由 tests/run.lua 注入到全局

local intent = require("dap-core.intent")

local function new_bus()
	local bus = { events = {} }
	function bus:emit(ev, payload)
		table.insert(self.events, { ev = ev, payload = payload })
	end
	function bus:on()
		return function() end
	end
	function bus:find(ev)
		for _, e in ipairs(self.events) do
			if e.ev == ev then
				return e.payload
			end
		end
	end
	return bus
end

local function fake_session(opts)
	opts = opts or {}
	local s = {
		id = "s1",
		_phase = opts.phase or "stopped",
		stopped = { thread_id = 1 },
		threads_by_id = { [1] = { id = 1, name = "main" } },
		caps = {
			known = function()
				return opts.caps_known ~= false
			end,
			supports = function(_, name)
				local caps = opts.caps or { set_variable = true, set_expression = true }
				return caps[name] == true
			end,
		},
		calls = {},
	}
	function s:phase()
		return self._phase
	end
	function s:set_variable(args, cb)
		table.insert(self.calls, { "set_variable", args })
		if opts.set_variable_err then
			if cb then
				cb(opts.set_variable_err)
			end
			return nil, opts.set_variable_err
		end
		if cb then
			cb(nil, { value = args.value .. "!", type = "int" })
		end
		return { seq = 1 }
	end
	function s:set_expression(args, cb)
		table.insert(self.calls, { "set_expression", args })
		if cb then
			cb(nil, { value = args.value .. "!" })
		end
		return { seq = 1 }
	end
	function s:stack_trace(tid, cb)
		table.insert(self.calls, { "stack_trace", tid })
		cb(nil, { { id = 42, name = "main", line = 3, source = { path = "/tmp/a.py" } } })
	end
	function s:continue(tid)
		table.insert(self.calls, { "continue", tid })
		self._phase = "running"
		return { seq = 2 }
	end
	return s
end

local function fake_bps()
	local store = {
		items = {},
		_seq = 0,
	}
	function store:add(kind, payload, opts)
		self._seq = self._seq + 1
		local bp = {
			id = kind .. ":" .. self._seq,
			kind = kind,
			payload = payload,
			temporary = opts and opts.temporary,
			enabled = true,
		}
		table.insert(self.items, bp)
		return bp
	end
	function store:list(_kind, filter)
		local out = {}
		for _, bp in ipairs(self.items) do
			if not filter or filter(bp) then
				table.insert(out, bp)
			end
		end
		return out
	end
	function store:remove(id)
		for i, bp in ipairs(self.items) do
			if bp.id == id then
				table.remove(self.items, i)
				return bp
			end
		end
	end
	local sync = { flush_calls = 0 }
	function sync:flush_now(cb)
		self.flush_calls = self.flush_calls + 1
		if cb then
			cb(nil)
		end
	end
	return { store = store, sync = sync }
end

describe("variable.set", function()
	it("转发给 adapter，并在成功后发 variable.changed", function()
		local bus = new_bus()
		local s = fake_session()
		local out, err = intent.apply({ bus = bus, session = s }, {
			type = "variable.set",
			variables_reference = 7,
			name = "a",
			value = "42",
		})
		assert(err == nil, err and err.message)
		assert_eq("42", s.calls[1][2].value)
		assert_eq(7, s.calls[1][2].variables_reference)
		local ev = bus:find("variable.changed")
		assert(ev ~= nil, "必须发事件，否则 UI 只能猜")
		assert_eq("42!", ev.value, "要用 adapter 回报的值（它可能转换类型）")
		assert_eq(out.name, "a")
	end)

	it("没停住时拒绝（DAP 规定 setVariable 只在 stopped 有效）", function()
		local s = fake_session({ phase = "running" })
		local out, err = intent.apply({ bus = new_bus(), session = s }, {
			type = "variable.set",
			variables_reference = 7,
			name = "a",
			value = "1",
		})
		assert(out == nil)
		assert_eq("not_stopped", err.code)
		assert_eq(nil, s.calls[1], "不该发请求")
	end)

	it("adapter 明确不支持时直接报 unsupported", function()
		local s = fake_session({ caps = {} })
		local out, err = intent.apply({ bus = new_bus(), session = s }, {
			type = "variable.set",
			variables_reference = 7,
			name = "a",
			value = "1",
		})
		assert(out == nil)
		assert_eq("unsupported", err.code)
	end)

	it("能力未知（未 initialize 完）就不拦，交给 adapter 决定", function()
		local s = fake_session({ caps = {}, caps_known = false })
		local out, err = intent.apply({ bus = new_bus(), session = s }, {
			type = "variable.set",
			variables_reference = 7,
			name = "a",
			value = "1",
		})
		assert(err == nil, err and err.message)
		assert(out ~= nil)
	end)

	it("缺 value 字段时报 invalid_intent", function()
		local out, err = intent.apply({ bus = new_bus(), session = fake_session() }, {
			type = "variable.set",
			variables_reference = 7,
			name = "a",
		})
		assert(out == nil)
		assert_eq("invalid_intent", err.code)
	end)
end)

describe("expression.set", function()
	it("给了 frame_id 就直接发", function()
		local bus = new_bus()
		local s = fake_session()
		local out, err = intent.apply({ bus = bus, session = s }, {
			type = "expression.set",
			expression = "obj.count",
			value = "9",
			frame_id = 3,
		})
		assert(err == nil, err and err.message)
		assert_eq(3, s.calls[1][2].frame_id)
		assert_eq("9!", bus:find("variable.changed").value)
		assert_eq(3, out.frame_id)
	end)

	it("没给 frame_id 时先取栈顶帧（core 不缓存栈）", function()
		local bus = new_bus()
		local s = fake_session()
		local out = intent.apply({ bus = bus, session = s }, {
			type = "expression.set",
			expression = "obj.count",
			value = "9",
		})
		assert_eq("stack_trace", s.calls[1][1])
		assert_eq("set_expression", s.calls[2][1])
		assert_eq(42, s.calls[2][2].frame_id)
		assert_eq(true, out.pending)
		assert_eq("9!", bus:find("variable.changed").value)
	end)
end)

describe("session.run_to_cursor", function()
	it("放一次性断点 → 下发 → 继续", function()
		local bus = new_bus()
		local s = fake_session()
		local bps = fake_bps()
		local out, err = intent.apply({ bus = bus, session = s, breakpoints = bps }, {
			type = "session.run_to_cursor",
			line = 12,
			path = "/tmp/a.py",
		})
		assert(err == nil, err and err.message)
		assert_eq(1, #bps.store.items)
		assert_eq(true, bps.store.items[1].temporary, "必须标记成一次性，否则会留在列表里")
		assert_eq(12, bps.store.items[1].payload.line)
		assert_eq("/tmp/a.py", bps.store.items[1].payload.source.path)
		assert_eq(1, bps.sync.flush_calls, "先下发断点再继续")
		assert_eq("continue", s.calls[#s.calls][1])
		assert_eq(true, out.continued)
	end)

	it("没停住时不 continue（只是把断点放那儿）", function()
		local s = fake_session({ phase = "running" })
		local bps = fake_bps()
		local out, err = intent.apply({ bus = new_bus(), session = s, breakpoints = bps }, {
			type = "session.run_to_cursor",
			line = 12,
			path = "/tmp/a.py",
		})
		assert(err == nil, err and err.message)
		assert_eq(nil, out.continued)
		assert_eq(1, #bps.store.items)
	end)
end)
