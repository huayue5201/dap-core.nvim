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
				local caps = opts.caps
					or { set_variable = true, set_expression = true, step_back = true, reverse_continue = true }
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

describe("step kind 白名单与倒退", function()
	local function session(opts)
		local s = fake_session(opts)
		s.calls = {}
		function s:step(kind, tid)
			table.insert(self.calls, { "step", kind, tid })
			self._phase = "running"
			return { seq = 1 }
		end
		return s
	end

	it("未知 kind 直接报错，不发给 adapter", function()
		local s = session()
		local _, err = intent.apply({ session = s }, { type = "session.step", kind = "stepOver" })
		assert(err ~= nil, "stepOver 不是 DAP 命令名")
		assert_eq("invalid_kind", err.code)
		assert_eq(0, #s.calls)
	end)

	it("stepBack / reverseContinue 走同一条命令通道", function()
		local s = session()
		assert(intent.apply({ session = s }, { type = "session.step", kind = "stepBack" }) ~= nil)
		assert_eq("stepBack", s.calls[1][2])
		s._phase = "stopped"
		assert(intent.apply({ session = s }, { type = "session.step", kind = "reverseContinue" }) ~= nil)
		assert_eq("reverseContinue", s.calls[2][2])
	end)

	it("能力明确不支持时拦住，且带 capability 字段", function()
		local s = session({ caps = { step_back = false, reverse_continue = false } })
		local _, err = intent.apply({ session = s }, { type = "session.step", kind = "stepBack" })
		assert(err ~= nil)
		assert_eq("unsupported", err.code)
		assert_eq("supportsStepBack", err.detail.capability)
		assert_eq(0, #s.calls)
	end)

	it("能力未知时不拦（本地意图优先）", function()
		local s = session({ caps_known = false, caps = {} })
		local out = intent.apply({ session = s }, { type = "session.step", kind = "stepBack" })
		assert(out ~= nil)
		assert_eq(1, #s.calls)
	end)
end)

describe("breakpoint.data_info", function()
	it("把 variablesReference 转成 adapter 的写法并发事件", function()
		local bus = new_bus()
		local s = fake_session()
		local got
		s.caps.supports = function(_, name)
			return name == "data_breakpoints"
		end
		function s:data_breakpoint_info(args, cb)
			got = args
			cb(nil, { dataId = "var1", description = "a 的值", accessTypes = { "write" }, canPersist = true })
		end
		function bus.emit(_, ev, payload)
			table.insert(bus.events, { ev = ev, payload = payload })
		end
		local out, err = intent.apply({ bus = bus, session = s }, {
			type = "breakpoint.data_info",
			variables_reference = 9,
			name = "a",
		})
		assert(err == nil, err and err.message)
		assert_eq(9, got.variables_reference)
		assert_eq("a", got.name)
		assert(out.pending == false)
		local ev = bus:find("breakpoint.data_info")
		assert(ev ~= nil)
		assert_eq("var1", ev.data_id)
	end)

	it("能力不支持时报 unsupported", function()
		local s = fake_session({ caps = { data_breakpoints = false } })
		local _, err = intent.apply({ session = s }, {
			type = "breakpoint.data_info",
			variables_reference = 1,
			name = "a",
		})
		assert(err ~= nil)
		assert_eq("unsupported", err.code)
	end)
end)

describe("core.reconfigure", function()
	it("不重建状态：断点与监听器都还在", function()
		local core = require("dap-core")
		core.setup({ env = {
			get = function()
				return {}
			end,
			schedule = function(fn)
				fn()
			end,
		} })
		local bp = core.apply({
			type = "breakpoint.add",
			kind = "source",
			payload = { source = { path = "/tmp/a.py" }, line = 1 },
		}).breakpoint
		assert(bp ~= nil)
		local seen = 0
		core.on("breakpoint.added", function()
			seen = seen + 1
		end)
		core.reconfigure({ path_mappings = { { remote = "/app", ["local"] = "/proj" } } })
		assert_eq(1, #core.snapshot().breakpoints.list, "断点不能被 reconfigure 清掉")
		core.apply({ type = "breakpoint.add", kind = "source", payload = { source = { path = "/tmp/b.py" }, line = 2 } })
		assert_eq(1, seen, "监听器要保留")
		local pm = core.session().path_mappings
		assert(pm ~= nil, "reconfigure 要把新映射推给已有会话")
		assert_eq("/app", pm[1].remote)
		assert_eq("/proj", pm[1]["local"])
	end)
end)

describe("variables 参数写法", function()
	it("reference 与 variablesReference 等价", function()
		local core = require("dap-core")
		core.setup({ env = {
			get = function()
				return {}
			end,
			schedule = function(fn)
				fn()
			end,
		} })
		local s = core.session()
		local got
		s.request = function(_, command, args)
			got = { command = command, args = args }
			return {}
		end
		-- Session:variables 是走 request 的，这里只验证 query 把参数翻译对了
		core.query("variables", { variablesReference = 5 }, function() end)
		assert(got ~= nil, "必须真的发出 variables 请求")
		assert_eq("variables", got.command)
		assert_eq(5, got.args.variablesReference)
	end)
end)
