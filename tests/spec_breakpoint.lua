-- tests/spec_breakpoint.lua
local Registry = require("dap-core.breakpoint.registry")
local Store = require("dap-core.breakpoint.store")
local types = require("dap-core.breakpoint")
local Caps = require("dap-core.capabilities")

local function registry()
	return types.register_defaults(Registry.new())
end

local function store(reg)
	return Store.new({ registry = reg })
end

describe("breakpoint registry", function()
	it("registers the built-in kinds", function()
		local reg = registry()
		for _, name in ipairs({ "source", "column", "function", "data", "instruction" }) do
			assert_true(reg:get(name) ~= nil, "missing kind " .. name)
		end
	end)

	it("groups kinds that share request+scope", function()
		local reg = registry()
		assert_eq(reg:get("source").group_key, reg:get("column").group_key)
		assert_eq("setBreakpoints::buffer", reg:get("source").group_key)
		assert_eq("setFunctionBreakpoints::global", reg:get("function").group_key)
	end)

	it("rejects duplicate and malformed descriptors", function()
		local reg = registry()
		local ok, err = pcall(function()
			reg:register("source", types.types.source)
		end)
		assert_false(ok)
		assert_true(tostring(err):find("duplicate_kind") ~= nil, tostring(err))

		ok, err = pcall(function()
			reg:register("broken", { position = "nope" })
		end)
		assert_false(ok)
		assert_true(tostring(err):find("invalid_descriptor") ~= nil, tostring(err))
	end)

	it("gates kinds on capabilities", function()
		local reg = registry()
		local caps = Caps.new({ supportsFunctionBreakpoints = true })
		assert_true(reg:enabled_for("function", caps))
		assert_false(reg:enabled_for("data", caps))
		assert_true(reg:enabled_for("source", caps), "source needs no capability")
		-- 未协商时不当"不支持"处理：本地意图先记下来，sync 阶段再跳过不支持的组
		assert_true(reg:enabled_for("function", Caps.new(nil)), "unknown capabilities = provisional")
	end)
end)

describe("breakpoint store", function()
	it("validates payloads via the descriptor", function()
		local s = store(registry())
		local bp, err = s:add("source", { line = 3 })
		assert_eq(nil, bp)
		assert_eq("invalid_payload", err.code)

		bp, err = s:add("source", { source = { path = "/tmp/a.lua" }, line = 0 })
		assert_eq(nil, bp)
		assert_eq("payload.line must be a positive number", err.message)

		bp, err = s:add("source", { source = { path = "/tmp/a.lua" } })
		assert_eq(nil, bp)
		assert_eq("missing required field: line", err.message)
	end)

	it("dedupes equivalent breakpoints", function()
		local s = store(registry())
		local payload = { source = { path = "/tmp/a.lua" }, line = 7 }
		local first = s:add("source", payload)
		local second, err = s:add("source", payload)
		assert_eq(first.id, second.id)
		assert_eq("duplicate", err.code)
		assert_eq(1, #s:list("source"))
	end)

	it("keeps enabled and status orthogonal", function()
		local s = store(registry())
		local bp = s:add("function", { name = "main" })
		assert_true(bp.enabled)
		assert_eq("pending", bp.status)
		s:set_status(bp.id, "verified")
		s:set_enabled(bp.id, false)
		assert_eq("verified", s:get(bp.id).status)
		assert_false(s:get(bp.id).enabled)
		local ok, err = s:set_status(bp.id, "bogus")
		assert_eq(nil, ok)
		assert_eq("invalid_status", err.code)
	end)

	it("only projects enabled breakpoints into groups", function()
		local reg = registry()
		local s = store(reg)
		local a = s:add("source", { source = { path = "/tmp/a.lua" }, line = 1 })
		s:add("source", { source = { path = "/tmp/a.lua" }, line = 2 })
		s:set_enabled(a.id, false)
		local groups = s:by_group(reg)
		assert_eq(1, #groups["setBreakpoints::buffer"])
		assert_eq(0, #groups["setFunctionBreakpoints::global"])
	end)

	it("removes without touching other kinds", function()
		local s = store(registry())
		local a = s:add("source", { source = { path = "/tmp/a.lua" }, line = 1 })
		s:add("function", { name = "f" })
		assert_true(s:remove(a.id) ~= nil)
		assert_eq(0, #s:list("source"))
		assert_eq(1, #s:list("function"))
		assert_eq(nil, s:remove(a.id))
	end)

	it("exports only persisted fields and imports them back", function()
		local reg = registry()
		local s = store(reg)
		s:add("source", {
			source = { path = "/tmp/a.lua", name = "a.lua" },
			line = 5,
			column = 2,
			condition = "x > 1",
			noise = "should not persist",
		})
		local data = s:export()
		assert_eq(nil, data.source[1].payload.noise)
		assert_eq("x > 1", data.source[1].payload.condition)

		local s2 = store(reg)
		local res = s2:import(data)
		assert_eq(1, #res.added)
		assert_eq(5, res.added[1].payload.line)
	end)

	it("snapshot is plain data", function()
		local s = store(registry())
		s:add("instruction", { instruction_reference = "0x10", offset = 4 })
		local snap = s:snapshot()
		assert_true(snap.version > 0)
		assert_eq(1, #snap.kinds.instruction)
		assert_eq("0x10", snap.kinds.instruction[1].payload.instruction_reference)
	end)
end)

describe("adapter feedback (store.reconcile)", function()
	local function mk()
		return require("dap-core.breakpoint").new()
	end

	it("marks a breakpoint verified by adapter id", function()
		local bps = mk()
		local bp = bps.store:add("source", { source = { path = "/a.py" }, line = 3 })
		bp.adapter_id = "7"
		local updated = bps.store:reconcile({ id = "7", verified = true, line = 3 })
		assert_eq(bp.id, updated.id)
		assert_true(bp.verified)
		assert_eq("verified", bp.status)
	end)

	it("falls back to path+line when the id is not known yet", function()
		local bps = mk()
		local bp = bps.store:add("source", { source = { path = "/a.py" }, line = 3 })
		bps.store:reconcile({ id = "9", verified = false, line = 3, message = "no code", source = { path = "/a.py" } })
		assert_eq("9", bp.adapter_id)
		assert_false(bp.verified)
		assert_eq("rejected", bp.status)
		assert_eq("no code", bp.message)
	end)

	it("adopts the adapter's corrected line", function()
		local bps = mk()
		local bp = bps.store:add("source", { source = { path = "/a.py" }, line = 3 })
		bp.adapter_id = "1"
		bps.store:reconcile({ id = "1", verified = true, line = 5, source = { path = "/a.py" } })
		assert_eq(5, bp.payload.line)
	end)

	it("keeps user intent on 'removed' but drops verified", function()
		local bps = mk()
		local bp = bps.store:add("source", { source = { path = "/a.py" }, line = 3 })
		bp.adapter_id = "1"
		bp.status = "verified"
		bps.store:reconcile({ id = "1", verified = false }, { reason = "removed" })
		assert_eq("pending", bp.status)
		assert_false(bp.verified)
		assert_true(bp.enabled)
	end)

	it("ignores feedback it cannot attribute", function()
		local bps = mk()
		bps.store:add("source", { source = { path = "/a.py" }, line = 3 })
		assert_eq(nil, bps.store:reconcile({ id = "42", verified = true }, { reason = "new" }))
	end)
end)

describe("Store:patch", function()
	local function mk()
		return require("dap-core.breakpoint").new()
	end

	it("merges payload fields", function()
		local bps = mk()
		local bp = bps.store:add("source", { source = { path = "/a.py" }, line = 3, condition = "x" })
		bps.store:patch(bp.id, { hit_condition = "2" })
		assert_eq("x", bp.payload.condition)
		assert_eq("2", bp.payload.hit_condition)
	end)

	it("unset 移除字段（清空条件不能靠 nil 假值表达）", function()
		local bps = mk()
		local bp =
			bps.store:add("source", { source = { path = "/a.py" }, line = 3, condition = "x", hit_condition = "2" })
		bps.store:patch(bp.id, {}, { "condition" })
		assert_eq(nil, bp.payload.condition)
		assert_eq("2", bp.payload.hit_condition)
	end)

	it("清空后仍要通过描述符校验", function()
		local bps = mk()
		local bp = bps.store:add("source", { source = { path = "/a.py" }, line = 3 })
		local got, err = bps.store:patch(bp.id, {}, { "line", "source" })
		assert_eq(nil, got)
		assert_true(err ~= nil)
	end)
end)

describe("breakpoint instances (multi-location / function)", function()
	local function store_with_bus()
		local bus = {
			events = {},
			emit = function(self, ev, payload)
				table.insert(self.events, { ev = ev, payload = payload })
			end,
		}
		local reg = registry()
		local s = Store.new({ registry = reg, bus = bus })
		return s, bus
	end

	it("add_instance dedupes by adapter_id and updates location", function()
		local s = store_with_bus()
		local bp = s:add("function", { name = "foo" })
		s:add_instance(
			bp.id,
			{ session_id = "s1", adapter_id = 11, source = { path = "/a.c" }, line = 3, verified = true }
		)
		s:add_instance(
			bp.id,
			{ session_id = "s1", adapter_id = 12, source = { path = "/b.c" }, line = 8, verified = true }
		)
		s:add_instance(
			bp.id,
			{ session_id = "s1", adapter_id = 11, source = { path = "/a.c" }, line = 4, verified = true }
		)
		local got = s:get(bp.id)
		assert_eq(2, #got.instances)
		assert_eq(4, got.instances[1].line)
		assert_eq("/b.c", got.instances[2].source.path)
	end)

	it("hit matches instance adapter ids and records last_hit location", function()
		local s = store_with_bus()
		local bp = s:add("function", { name = "foo" })
		s:add_instance(
			bp.id,
			{ session_id = "s1", adapter_id = 22, source = { path = "/a.c" }, line = 5, verified = true }
		)
		local hits = s:hit({ 22 }, { session_id = "s1" })
		assert_eq(1, #hits)
		assert_eq(1, s:get(bp.id).hit_count)
		assert_eq("s1", s:get(bp.id).last_hit.session_id)
		assert_eq(22, s:get(bp.id).last_hit.adapter_id)
		local n = s:set_hit_location("s1", { source = { path = "/a.c" }, line = 5, name = "foo" })
		assert_eq(1, n)
		local lh = s:get(bp.id).last_hit
		assert_eq("/a.c", lh.path)
		assert_eq(5, lh.line)
		assert_true(s:get(bp.id).instances[1].last_hit)
		s:clear_last_hit("s1")
		assert_eq(nil, s:get(bp.id).last_hit)
		assert_eq(nil, s:get(bp.id).instances[1].last_hit)
	end)

	it("reconcile finds breakpoint by instance adapter id", function()
		local s = store_with_bus()
		local bp = s:add("function", { name = "foo" })
		s:add_instance(
			bp.id,
			{ session_id = "s1", adapter_id = 33, source = { path = "/a.c" }, line = 1, verified = true }
		)
		local found = s:reconcile(
			{ id = 33, verified = true, source = { path = "/a.c" }, line = 7 },
			{ session_id = "s1" }
		)
		assert_eq(bp.id, found.id)
		assert_eq(7, s:get(bp.id).instances[1].line)
	end)
end)
