-- tests/spec_anchor.lua
-- 锚点解析：UI/AI 只说"我在哪"，由描述符把它翻译成 payload。
-- 这是"UI 不认识断点类型"的前提，所以单独一个 spec。

local Registry = require("dap-core.breakpoint.registry")
local Store = require("dap-core.breakpoint.store")
local types = require("dap-core.breakpoint")
local core = require("dap-core")

local all_caps = {
	supports = function()
		return true
	end,
}

local function registry()
	return types.register_defaults(Registry.new())
end

local function kind_names(cands)
	local out = {}
	for _, c in ipairs(cands) do
		table.insert(out, c.kind)
	end
	return out
end

local function list_join(list)
	return table.concat(list, ",")
end

describe("anchor → candidates", function()
	it("a buffer position yields the line breakpoint by default", function()
		local cands = registry():candidates({ path = "/tmp/a.py", line = 7 }, all_caps)
		assert_eq("source", cands[1].kind)
		assert_eq("/tmp/a.py", cands[1].payload.source.path)
		assert_eq(7, cands[1].payload.line)
		assert_eq(nil, cands[1].payload.column, "source 不吞列信息")
	end)

	it("column info makes the column kind available, still defaulting to source", function()
		local cands = registry():candidates({ path = "/tmp/a.py", line = 7, column = 3 }, all_caps)
		assert_eq("source,column", list_join(kind_names(cands)))
	end)

	it("a name anchor only fits function breakpoints", function()
		local cands = registry():candidates({ name = "mymodule.run" }, all_caps)
		assert_eq("function", list_join(kind_names(cands)))
		assert_eq("mymodule.run", cands[1].payload.name)
	end)

	it("an address anchor only fits instruction breakpoints", function()
		local cands = registry():candidates({ address = "0x401000" }, all_caps)
		assert_eq("instruction", list_join(kind_names(cands)))
		assert_eq("0x401000", cands[1].payload.instruction_reference)
	end)

	it("data_id anchor yields a data breakpoint with access type", function()
		local cands = registry():candidates({ data_id = "watch:1", access_type = "write" }, all_caps)
		assert_eq("data", list_join(kind_names(cands)))
		assert_eq("write", cands[1].payload.access_type)
	end)

	it("capabilities gate the candidates", function()
		local no_caps = {
			supports = function()
				return false
			end,
		}
		assert_eq(0, #registry():candidates({ name = "f" }, no_caps))
		assert_eq(1, #registry():candidates({ path = "/tmp/a.py", line = 1 }, no_caps))
	end)

	it("an anchor nothing fits produces no candidates", function()
		assert_eq(0, #registry():candidates({}, all_caps))
	end)
end)

describe("payload → anchor (matches)", function()
	local reg = registry()
	local source = reg:get("source")
	local column = reg:get("column")
	local fn = reg:get("function")

	it("source matches by path and line only", function()
		local p = { source = { path = "/tmp/a.py" }, line = 7 }
		assert_true(source.matches(p, { path = "/tmp/a.py", line = 7, column = 3 }))
		assert_false(source.matches(p, { path = "/tmp/a.py", line = 8 }))
		assert_false(source.matches(p, { path = "/tmp/b.py", line = 7 }))
	end)

	it("column requires the exact column", function()
		local p = { source = { path = "/tmp/a.py" }, line = 7, column = 3 }
		assert_true(column.matches(p, { path = "/tmp/a.py", line = 7, column = 3 }))
		assert_false(column.matches(p, { path = "/tmp/a.py", line = 7, column = 4 }))
	end)

	it("function matches by name", function()
		assert_true(fn.matches({ name = "run" }, { name = "run" }))
		assert_false(fn.matches({ name = "run" }, { path = "/tmp/a.py", line = 1 }))
	end)
end)

describe("store:at", function()
	it("lists every kind living on the same anchor", function()
		local reg = registry()
		local s = Store.new({ registry = reg })
		s:add("source", { source = { path = "/tmp/a.py" }, line = 5 })
		s:add("column", { source = { path = "/tmp/a.py" }, line = 5, column = 2 })
		local anchor = { path = "/tmp/a.py", line = 5, column = 2 }
		assert_eq(2, #s:at(anchor))
		assert_eq(1, #s:at(anchor, "source"))
		assert_eq(1, #s:at(anchor, "column"))
		assert_eq(0, #s:at({ path = "/tmp/a.py", line = 6 }))
	end)
end)

-- ── 门面层：add_at / toggle_at / resolve ──────────────────────────────────

local function env()
	return {
		notify = function() end,
		schedule = function(f)
			f()
		end,
		set_timeout = function(f)
			f()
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

local ANCHOR = { path = "/tmp/a.py", line = 5 }

describe("breakpoint.add_at", function()
	it("builds the payload from the anchor without knowing the kind", function()
		local c = fresh()
		local res = assert(c.apply({ type = "breakpoint.add_at", anchor = ANCHOR }))
		assert_eq("source", res.kind)
		assert_eq(5, res.breakpoint.payload.line)
		assert_eq("/tmp/a.py", res.breakpoint.payload.source.path)
	end)

	it("lets the caller override fields (condition etc.)", function()
		local c = fresh()
		local res = assert(c.apply({
			type = "breakpoint.add_at",
			anchor = ANCHOR,
			payload = { condition = "x > 1" },
		}))
		assert_eq("x > 1", res.breakpoint.payload.condition)
		assert_eq(5, res.breakpoint.payload.line)
	end)

	it("honours an explicit kind", function()
		local c = fresh()
		local res = assert(c.apply({
			type = "breakpoint.add_at",
			anchor = { path = "/tmp/a.py", line = 5, column = 3 },
			kind = "column",
		}))
		assert_eq("column", res.kind)
		assert_eq(3, res.breakpoint.payload.column)
	end)

	it("rejects a kind the anchor cannot express, and says what would work", function()
		local c = fresh()
		local res, err = c.apply({
			type = "breakpoint.add_at",
			anchor = { path = "/tmp/a.py", line = 5 },
			kind = "column",
		})
		assert_eq(nil, res)
		assert_eq("kind_not_applicable", err.code)
		assert_eq("source", list_join(err.detail.candidates))
	end)

	it("rejects an anchor nothing fits", function()
		local c = fresh()
		local res, err = c.apply({ type = "breakpoint.add_at", anchor = {} })
		assert_eq(nil, res)
		assert_eq("no_kind_for_anchor", err.code)
	end)
end)

describe("breakpoint.toggle_at", function()
	it("adds, then removes on the second press", function()
		local c = fresh()
		local r1 = assert(c.apply({ type = "breakpoint.toggle_at", anchor = ANCHOR }))
		assert_eq("added", r1.action)
		local r2 = assert(c.apply({ type = "breakpoint.toggle_at", anchor = ANCHOR }))
		assert_eq("removed", r2.action)
		assert_eq(0, #c.snapshot().breakpoints.kinds.source)
	end)

	it("re-enables a disabled breakpoint instead of stacking a duplicate", function()
		local c = fresh()
		local r1 = assert(c.apply({ type = "breakpoint.toggle_at", anchor = ANCHOR }))
		c.apply({ type = "breakpoint.set_enabled", id = r1.breakpoint.id, enabled = false })
		local r2 = assert(c.apply({ type = "breakpoint.toggle_at", anchor = ANCHOR }))
		assert_eq("enabled", r2.action)
		assert_true(r2.breakpoint.enabled)
		assert_eq(1, #c.snapshot().breakpoints.kinds.source)
	end)

	it("does not confuse a line breakpoint with a column breakpoint", function()
		local c = fresh()
		local anchor = { path = "/tmp/a.py", line = 5, column = 3 }
		c.apply({ type = "breakpoint.add_at", anchor = anchor })  -- source
		local r = assert(c.apply({ type = "breakpoint.toggle_at", anchor = anchor, kind = "column" }))
		assert_eq("added", r.action)
		local snap = c.snapshot().breakpoints
		assert_eq(1, #snap.kinds.source)
		assert_eq(1, #snap.kinds.column)
	end)

	it("toggles per buffer independently", function()
		local c = fresh()
		c.apply({ type = "breakpoint.toggle_at", anchor = { path = "/tmp/a.py", line = 1 } })
		c.apply({ type = "breakpoint.toggle_at", anchor = { path = "/tmp/b.py", line = 1 } })
		assert_eq(2, #c.snapshot().breakpoints.list)
	end)
end)

describe("core.resolve", function()
	it("returns both existing breakpoints and what could be created", function()
		local c = fresh()
		c.apply({ type = "breakpoint.add_at", anchor = { path = "/tmp/a.py", line = 5, column = 3 } })
		local res = assert(c.resolve({ path = "/tmp/a.py", line = 5, column = 3 }))
		assert_eq(1, #res.existing)
		assert_eq("source", res.existing[1].kind)
		assert_eq("source", res.candidates[1].kind)
		assert_eq(2, #res.candidates)
	end)

	it("rejects a non-table anchor", function()
		local c = fresh()
		local res, err = c.resolve("nope")
		assert_eq(nil, res)
		assert_eq("invalid_anchor", err.code)
	end)
end)

describe("snapshot shape (sessions)", function()
	it("exposes an empty session list while detached", function()
		local c = fresh()
		local snap = c.snapshot()
		assert_table(snap.sessions)
		assert_eq(0, #snap.sessions)
		assert_eq(nil, snap.active_session)
		assert_eq("detached", snap.phase)
	end)

	it("marks kinds that can be built from an anchor", function()
		local c = fresh()
		local by_name = {}
		for _, k in ipairs(c.snapshot().kinds) do
			by_name[k.name] = k
		end
		assert_true(by_name.source.anchorable)
		assert_true(by_name.column.anchorable)
		assert_true(by_name["function"].anchorable)
		assert_true(by_name.data.anchorable)
		assert_true(by_name.instruction.anchorable)
	end)

	it("a session keeps a stable id once started", function()
		local c = fresh()
		local s = c.session()
		assert_true(type(s.id) == "string" and s.id ~= "")
	end)
end)
