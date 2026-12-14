-- tests/spec_p1.lua
-- P1：exception 断点（组级 payload）、变量分页 / setVariable / setExpression、
-- output 分流、progress、断点落盘。

local Registry = require("dap-core.breakpoint.registry")
local Store = require("dap-core.breakpoint.store")
local Sync = require("dap-core.breakpoint.sync")
local breakpoint = require("dap-core.breakpoint")
local Caps = require("dap-core.capabilities")
local Session = require("dap-core.session")
local Bus = require("dap-core.bus")
local persist = require("dap-core.breakpoint.persist")
local json = require("dap-core.json")
local json_lite = require("tests.json_lite")

json.configure({ encode = json_lite.encode, decode = json_lite.decode })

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

local function mk_bps(caps)
	local bus = Bus.new()
	local bps = breakpoint.new({ bus = bus, env = env() })
	local session = {
		requests = {},
		caps = Caps.new(caps or {
			exceptionBreakpointFilters = { { filter = "raised", label = "Raised" } },
			supportsExceptionFilterOptions = true,
		}),
	}
	function session:is_active()
		return true
	end
	function session:accepts_breakpoints()
		return true
	end
	function session:request(command, args, cb)
		table.insert(self.requests, { command = command, args = args })
		cb(nil, { breakpoints = {} })
	end
	bps.sync:attach(session)
	return bps, session, bus
end

describe("exception breakpoint kind", function()
	it("encodes a filter and is registered as a first-class kind", function()
		local bps = mk_bps()
		local d = bps.registry:get("exception")
		assert_true(d ~= nil)
		assert_eq("none", d.position)
		assert_eq("global", d.scope)
		assert_eq("setExceptionBreakpoints", d.request)
		local bp, err = bps.store:add("exception", { filter = "raised" })
		assert_eq(nil, err)
		assert_eq("raised", d.encode(bp).filter)
	end)

	it("sends filters (not breakpoint elements) and treats success as verified", function()
		local bps, session = mk_bps()
		bps.store:add("exception", { filter = "raised" })
		bps.store:add("exception", { filter = "uncaught", condition = "e.code == 1" })
		bps.sync:invalidate()
		bps.sync:flush()
		local req = session.requests[1]
		assert_eq("setExceptionBreakpoints", req.command)
		assert_eq(2, #req.args.filters)
		assert_eq("raised", req.args.filters[1])
		assert_eq("uncaught", req.args.filters[2])
		assert_eq(nil, req.args.breakpoints, "no per-breakpoint elements")
		assert_eq("uncaught", req.args.filterOptions[1].filterId)
		assert_eq("e.code == 1", req.args.filterOptions[1].condition)
		for _, bp in ipairs(bps.store:list("exception")) do
			assert_eq("verified", bp.status)
			assert_true(bp.verified)
		end
	end)

	it("omits filterOptions when the adapter cannot take conditions", function()
		local bps, session = mk_bps({ exceptionBreakpointFilters = { { filter = "raised" } } })
		bps.store:add("exception", { filter = "raised", condition = "x > 1" })
		bps.sync:invalidate()
		bps.sync:flush()
		assert_eq(nil, session.requests[1].args.filterOptions)
	end)

	it("clears adapter-side filters when all exception breakpoints are removed", function()
		local bps, session = mk_bps()
		local bp = bps.store:add("exception", { filter = "raised" })
		bps.sync:invalidate()
		bps.sync:flush()
		bps.store:remove(bp.id)
		bps.sync:invalidate()
		bps.sync:flush()
		local last = session.requests[#session.requests]
		assert_eq("setExceptionBreakpoints", last.command)
		assert_eq(0, #last.args.filters)
	end)

	it("validates the filter field", function()
		local bps = mk_bps()
		local bp, err = bps.store:add("exception", {})
		assert_eq(nil, bp)
		assert_eq("invalid_payload", err.code)
	end)
end)

describe("variables / setVariable / setExpression", function()
	local function mk_session(opts)
		opts = opts or {}
		local bus = Bus.new()
		local s = Session.new({ bus = bus, env = env() })
		s.protocol = {} -- 只测请求参数形状
		s.state:to("stopped")
		s.requests = {}
		function s:request(command, args, cb)
			table.insert(self.requests, { command = command, args = args })
			if opts.respond then
				cb(nil, opts.respond(command, args))
			end
		end
		return s, bus
	end

	it("passes paging arguments for variables", function()
		local s = mk_session()
		s:variables(7, { start = 10, count = 5, filter = "abc" }, function() end)
		local r = s.requests[1]
		assert_eq("variables", r.command)
		assert_eq(7, r.args.variablesReference)
		assert_eq(10, r.args.start)
		assert_eq(5, r.args.count)
		assert_eq("abc", r.args.filter)
	end)

	it("keeps the old variables(ref, cb) signature working", function()
		local s = mk_session()
		local got
		s:variables(3, function(_, vars)
			got = vars
		end)
		assert_eq("variables", s.requests[1].command)
		assert_eq(nil, s.requests[1].args.start)
		local _ = got
	end)

	it("shapes setVariable", function()
		local s = mk_session()
		s:set_variable({ variables_reference = 4, name = "x", value = "42" }, function() end)
		local r = s.requests[1]
		assert_eq("setVariable", r.command)
		assert_eq(4, r.args.variablesReference)
		assert_eq("x", r.args.name)
		assert_eq("42", r.args.value)
	end)

	it("shapes setExpression", function()
		local s = mk_session()
		s:set_expression({ expression = "x + 1", value = "0", frame_id = 9 }, function() end)
		local r = s.requests[1]
		assert_eq("setExpression", r.command)
		assert_eq("x + 1", r.args.expression)
		assert_eq(9, r.args.frameId)
	end)
end)

describe("output categorization and progress", function()
	it("tags output with a category and default console", function()
		local bus = Bus.new()
		local s = Session.new({ bus = bus, env = env() })
		local seen = {}
		bus:on("session.output", function(e)
			table.insert(seen, e)
		end)
		s:_on_event("output", { output = "hi\n" })
		s:_on_event("output", { category = "stderr", output = "boom\n" })
		assert_eq("console", seen[1].category)
		assert_eq("stderr", seen[2].category)
	end)

	it("tracks progress start/update/end and clears on end", function()
		local bus = Bus.new()
		local s = Session.new({ bus = bus, env = env() })
		s:_on_event("progress", {
			progress = { progressId = "p1", kind = "start", title = "Indexing" },
		})
		s:_on_event("progress", {
			progress = { progressId = "p1", kind = "report", message = "half", percentage = 50 },
		})
		assert_eq("Indexing", s.progress.p1.title)
		assert_eq(50, s.progress.p1.percentage)
		s:_on_event("progress", { progress = { progressId = "p1", kind = "end" } })
		assert_eq(nil, s.progress.p1)
	end)
end)

describe("breakpoint persistence", function()
	it("round-trips user intent only (no adapter feedback)", function()
		local src = breakpoint.new()
		local bp = src.store:add("source", { source = { path = "/a.py" }, line = 12, condition = "x > 1" })
		src.store:set_status(bp.id, "verified")
		bp.adapter_id = "99"
		src.store:add("exception", { filter = "raised" })
		src.store:add("function", { name = "main" })

		local data = persist.dump(src.store, src.registry)
		assert_eq(3, #data.breakpoints)

		local text, err = json.encode(data)
		assert_eq(nil, err)
		local back, derr = json.decode(text)
		assert_eq(nil, derr)

		local dst = breakpoint.new()
		local count, errors = persist.load(dst.store, dst.registry, back)
		assert_eq(3, count)
		assert_eq(0, #errors)
		local list = dst.store:list()
		local found
		for _, b in ipairs(list) do
			if b.kind == "source" then
				found = b
			end
		end
		assert_eq(12, found.payload.line)
		assert_eq("x > 1", found.payload.condition)
		assert_eq(nil, found.adapter_id, "adapter feedback is not persisted")
		assert_eq("pending", found.status)
	end)

	it("skips unknown kinds instead of failing the whole load", function()
		local dst = breakpoint.new()
		local count, errors = persist.load(dst.store, dst.registry, {
			version = 1,
			breakpoints = {
				{ kind = "source", payload = { source = { path = "/a" }, line = 1 } },
				{ kind = "nope", payload = {} },
			},
		})
		assert_eq(1, count)
		assert_eq("unknown_kind", errors[1].code)
	end)

	it("writes and reads a file", function()
		local path = os.tmpname()
		local src = breakpoint.new()
		src.store:add("source", { source = { path = "/a.lua" }, line = 3 })
		assert_true(persist.write(path, src.store, src.registry))
		local dst = breakpoint.new()
		local count = persist.read(path, dst.store, dst.registry)
		assert_eq(1, count)
		assert_eq(3, dst.store:list()[1].payload.line)
		os.remove(path)
	end)

	it("treats a missing file as zero breakpoints", function()
		local dst = breakpoint.new()
		assert_eq(0, persist.read("/nonexistent/dap-core-bp.json", dst.store, dst.registry))
	end)
end)
