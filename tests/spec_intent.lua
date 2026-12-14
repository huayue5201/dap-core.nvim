-- tests/spec_intent.lua
-- 走公开门面：core.setup / core.apply / core.snapshot。
-- 这里不启动任何进程：intent 是纯状态变更，这一事实本身就是设计目标。

local core = require("dap-core")

local function env()
	return {
		notify = function() end,
		schedule = function(fn)
			fn()
		end,
		set_timeout = function(fn)
			fn()
			return function() end
		end,
		now = function()
			return 0
		end,
		log = function() end,
	}
end

local function fresh()
	core.setup({ env = env() })
	return core
end

describe("intent api", function()
	it("adds a breakpoint through the facade", function()
		local c = fresh()
		local res, err = c.apply({
			type = "breakpoint.add",
			kind = "source",
			payload = { source = { path = "/tmp/a.lua" }, line = 4 },
		})
		assert_eq(nil, err)
		assert_true(res.breakpoint.id ~= nil)
		local snap = c.snapshot()
		assert_eq(1, #snap.breakpoints.kinds.source)
		assert_eq(4, snap.breakpoints.kinds.source[1].payload.line)
	end)

	it("accepts flat intent fields", function()
		local c = fresh()
		local res = c.apply({ type = "breakpoint.add", kind = "function", name = "main" })
		assert_eq("main", res.breakpoint.payload.name)
	end)

	it("rejects unknown kinds and unknown intents", function()
		local c = fresh()
		local _, err = c.apply({ type = "breakpoint.add", kind = "nope", line = 1 })
		assert_eq("unknown_kind", err.code)

		_, err = c.apply({ type = "breakpoint.teleport" })
		assert_eq("unknown_intent", err.code)

		_, err = c.apply({ type = "breakpoint.remove" })
		assert_eq("invalid_intent", err.code)
	end)

	it("patches, toggles and removes", function()
		local c = fresh()
		local bp = c.apply({ type = "breakpoint.add", kind = "function", name = "f" }).breakpoint

		local res, err = c.apply({
			type = "breakpoint.patch",
			id = bp.id,
			payload = { condition = "x > 0" },
		})
		assert_eq(nil, err)
		assert_eq("x > 0", res.breakpoint.payload.condition)

		c.apply({ type = "breakpoint.toggle", id = bp.id })
		assert_false(c.snapshot().breakpoints.kinds["function"][1].enabled)

		c.apply({ type = "breakpoint.remove", id = bp.id })
		-- 空类型现在是空表（UI 无需判断类型是否存在）
		assert_eq(0, #c.snapshot().breakpoints.kinds["function"])
	end)

	it("patches that break the descriptor contract are refused", function()
		local c = fresh()
		local bp = c.apply({ type = "breakpoint.add", kind = "function", name = "f" }).breakpoint
		local _, err = c.apply({ type = "breakpoint.patch", id = bp.id, payload = { name = "" } })
		assert_eq("invalid_payload", err.code)
		assert_eq("f", c.snapshot().breakpoints.kinds["function"][1].payload.name)
	end)

	it("session.start without an active session is rejected cleanly", function()
		local c = fresh()
		local _, err =
			c.apply({ type = "session.start", spec = { type = "x", transport = { kind = "tcp", port = 1 } } })
		-- 没有 libuv 的测试宿主里，transport 会返回 not_active/spawn 失败，但不能抛异常
		assert_true(err == nil or type(err) == "table")
	end)

	it("snapshot exposes kinds with availability", function()
		local c = fresh()
		local snap = c.snapshot()
		assert_eq("detached", snap.phase)
		local by_name = {}
		for _, k in ipairs(snap.kinds) do
			by_name[k.name] = k
		end
		assert_true(by_name.source ~= nil)
		assert_true(by_name["function"].available, "kind offered provisionally before capabilities are known")
	end)

	it("register_breakpoint_kind extends without touching core", function()
		local c = fresh()
		c.register_breakpoint_kind("watch", {
			position = "named",
			scope = "global",
			request = "setDataBreakpoints",
			capability = "data_breakpoints",
			required = { "data_id" },
			validate = function(p)
				return type(p.data_id) == "string", "data_id required"
			end,
			encode = function(bp)
				return { dataId = bp.payload.data_id, accessType = "write" }
			end,
			persist = { "data_id" },
		})
		local bp = c.apply({ type = "breakpoint.add", kind = "watch", data_id = "a.b" }).breakpoint
		assert_eq("a.b", bp.payload.data_id)
	end)
end)
