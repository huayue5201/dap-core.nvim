-- tests/spec_sync.lua
local Registry = require("dap-core.breakpoint.registry")
local Store = require("dap-core.breakpoint.store")
local Sync = require("dap-core.breakpoint.sync")
local types = require("dap-core.breakpoint")
local Caps = require("dap-core.capabilities")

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

local function fake_session(opts)
	opts = opts or {}
	local s = {
		requests = {},
		caps = Caps.new(opts.caps or {
			supportsFunctionBreakpoints = true,
			supportsDataBreakpoints = true,
			supportsInstructionBreakpoints = true,
			supportsColumnBreakpoints = true,
		}),
	}
	function s:is_active()
		return true
	end
	function s:request(command, args, cb)
		table.insert(self.requests, { command = command, args = args })
		if opts.fail then
			cb({ code = "request_failed", message = "adapter said no" })
			return
		end
		local n = (args and args.breakpoints and #args.breakpoints) or 0
		local list = {}
		for i = 1, n do
			list[i] = { verified = opts.verified ~= false, id = i, line = args.breakpoints[i].line }
		end
		cb(nil, { breakpoints = list })
	end
	function s:find(cmd)
		for _, r in ipairs(self.requests) do
			if r.command == cmd then
				return r
			end
		end
	end
	return s
end

local function setup(opts)
	opts = opts or {}
	local reg = types.register_defaults(Registry.new())
	local store = Store.new({ registry = reg })
	local session = fake_session(opts)
	local sync = Sync.new({
		store = store,
		registry = reg,
		session = session,
		env = env(),
	})
	return store, sync, session, reg
end

describe("sync", function()
	it("sends one request per (group, scope)", function()
		local store, sync, session = setup()
		store:add("source", { source = { path = "/tmp/a.lua" }, line = 3 })
		store:add("source", { source = { path = "/tmp/a.lua" }, line = 9 })
		store:add("source", { source = { path = "/tmp/b.lua" }, line = 1 })
		store:add("function", { name = "main" })
		sync:flush_now(function() end)

		assert_eq(3, #session.requests)
		assert_eq("setBreakpoints", session.requests[1].command)
		assert_eq(2, #session.requests[1].args.breakpoints, "a.lua has 2 breakpoints")
		assert_eq("/tmp/a.lua", session.requests[1].args.source.path)
		assert_eq("setBreakpoints", session.requests[2].command)
		assert_eq("/tmp/b.lua", session.requests[2].args.source.path)
		assert_eq("setFunctionBreakpoints", session.requests[3].command)
		assert_eq("main", session.requests[3].args.breakpoints[1].name)
	end)

	it("merges column breakpoints into the source request", function()
		local store, sync, session = setup()
		store:add("source", { source = { path = "/tmp/a.lua" }, line = 3 })
		store:add("column", { source = { path = "/tmp/a.lua" }, line = 3, column = 7 })
		sync:flush_now(function() end)
		assert_eq(1, #session.requests)
		assert_eq(2, #session.requests[1].args.breakpoints)
		assert_eq(nil, session.requests[1].args.breakpoints[1].column, "source kind sorts first")
		assert_eq(7, session.requests[1].args.breakpoints[2].column, "column kind merged in")
	end)

	it("clears adapter state when everything is removed", function()
		local store, sync, session = setup()
		local bp = store:add("source", { source = { path = "/tmp/a.lua" }, line = 3 })
		sync:flush_now(function() end)
		assert_eq(1, #session.requests)

		store:remove(bp.id)
		sync:flush_now(function() end)
		assert_eq(2, #session.requests)
		assert_eq("setBreakpoints", session.requests[2].command)
		assert_eq(0, #session.requests[2].args.breakpoints, "empty table must still be sent")
	end)

	it("marks verified / rejected from the response", function()
		local store, sync = setup()
		local a = store:add("function", { name = "f" })
		sync:flush_now(function() end)
		assert_eq("verified", store:get(a.id).status)

		local store2, sync2 = setup({ verified = false })
		local b = store2:add("function", { name = "g" })
		sync2:flush_now(function() end)
		assert_eq("rejected", store2:get(b.id).status)
	end)

	it("stores extra locations returned for a single function breakpoint", function()
		local store, sync, session = setup()
		local bp = store:add("function", { name = "foo" })
		session.request = function(self, command, args, cb)
			table.insert(self.requests, { command = command, args = args })
			cb(nil, {
				breakpoints = {
					{ verified = true, id = 7, source = { path = "/a.c" }, line = 3 },
					{ verified = true, id = 8, source = { path = "/b.c" }, line = 9 },
				},
			})
		end
		sync:flush_now(function() end)
		local got = store:get(bp.id)
		assert_eq("verified", got.status)
		assert_eq(2, #got.instances)
		assert_eq("/b.c", got.instances[2].source.path)
	end)

	it("does not store resolved instances for line breakpoints", function()
		local store, sync = setup()
		local bp = store:add("source", { source = { path = "/a.c" }, line = 3 })
		sync:flush_now(function() end)
		local got = store:get(bp.id)
		assert_eq("verified", got.status)
		assert_eq(0, #(got.instances or {}))
	end)

	it("keeps user intent on request failure", function()
		local store, sync = setup({ fail = true })
		local bp = store:add("function", { name = "f" })
		sync:flush_now(function() end)
		assert_eq("error", store:get(bp.id).status)
		assert_true(store:get(bp.id).enabled, "failure must not roll back intent")
		assert_eq("f", store:get(bp.id).payload.name)
	end)

	it("suppresses unsupported kinds", function()
		local store, sync, session = setup({ caps = { supportsFunctionBreakpoints = false } })
		local bp = store:add("function", { name = "f" })
		sync:flush_now(function() end)
		assert_eq(nil, session:find("setFunctionBreakpoints"))
		assert_eq("unsupported", store:get(bp.id).status)
	end)

	it("debounces instead of sending per mutation", function()
		local reg = types.register_defaults(Registry.new())
		local bus = require("dap-core.bus").new()
		local store = Store.new({ registry = reg, bus = bus })
		local session = fake_session()
		local pending = {}
		local sync = Sync.new({
			store = store,
			registry = reg,
			session = session,
			env = {
				set_timeout = function(fn)
					table.insert(pending, fn)
					return function() end
				end,
				notify = function() end,
			},
			debounce_ms = 10,
		})
		bus:on("breakpoint.added", function(payload)
			sync:mark_dirty(payload.kind)
		end)
		store:add("function", { name = "a" })
		store:add("function", { name = "b" })
		store:add("function", { name = "c" })
		assert_eq(0, #session.requests, "nothing sent before the timer fires")
		assert_eq(3, #pending, "each mark_dirty reschedules... (cancel is a no-op in this fake)")

		pending[#pending]()
		assert_eq(1, #session.requests, "one coalesced request")
		assert_eq(3, #session.requests[1].args.breakpoints)
	end)
end)

describe("sync modifier capabilities", function()
	it("marks breakpoints with unsupported modifiers as unsupported and skips sending", function()
		local reg = types.register_defaults(Registry.new())
		local store = Store.new({ registry = reg })
		local session = fake_session({ caps = { supportsConditionalBreakpoints = false } })
		session.id = "s"
		local sync = Sync.new({ store = store, registry = reg, env = env() })
		sync:attach(session)
		local bp = store:add("source", { source = { path = "/tmp/a.lua" }, line = 1, condition = "x > 1" })
		sync:flush_now(function() end)
		assert_eq("unsupported", bp.status)
		local msg = bp.message or (bp.sessions and bp.sessions[session.id] and bp.sessions[session.id].message) or ""
		assert_true(tostring(msg):find("supportsConditionalBreakpoints", 1, true) ~= nil, msg)
		local sent = false
		for _, r in ipairs(session.requests) do
			if
				r.command == "setBreakpoints"
				and r.arguments
				and r.arguments.breakpoints
				and #r.arguments.breakpoints > 0
			then
				sent = true
			end
		end
		assert_false(sent, "unsupported modifier breakpoint must not be sent")
	end)

	it("gates column breakpoints on supportsColumnBreakpoints", function()
		local reg = types.register_defaults(Registry.new())
		local store = Store.new({ registry = reg })
		local session = fake_session({ caps = { supportsColumnBreakpoints = false } })
		session.id = "s"
		local sync = Sync.new({ store = store, registry = reg, env = env() })
		sync:attach(session)
		local bp = store:add("column", { source = { path = "/tmp/a.lua" }, line = 1, column = 3 })
		sync:flush_now(function() end)
		assert_eq("unsupported", bp.status)
	end)
end)
