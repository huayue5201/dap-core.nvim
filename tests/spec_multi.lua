-- tests/spec_multi.lua
-- 多会话：断点按会话投递、状态按会话记录、聚合规则。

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
			return function() end
		end,
		now = function()
			return 0
		end,
		log = function() end,
	}
end

local function fake_session(id, opts)
	opts = opts or {}
	local s = {
		id = id,
		requests = {},
		caps = Caps.new(opts.caps or {
			supportsFunctionBreakpoints = true,
			supportsDataBreakpoints = true,
			supportsInstructionBreakpoints = true,
		}),
	}
	function s:is_active()
		return true
	end
	function s:accepts_breakpoints()
		return true
	end
	function s:request(command, args, cb)
		table.insert(self.requests, { command = command, args = args })
		local n = (args and args.breakpoints and #args.breakpoints) or 0
		local list = {}
		for i = 1, n do
			list[i] = { verified = opts.verified ~= false, id = i }
		end
		cb(nil, { breakpoints = list })
	end
	return s
end

describe("multi-session sync", function()
	it("sends each group to every attached session", function()
		local reg = types.register_defaults(Registry.new())
		local store = Store.new({ registry = reg })
		local a = fake_session("a")
		local b = fake_session("b")
		local sync = Sync.new({ store = store, registry = reg, env = env() })
		sync:attach(a)
		sync:attach(b)

		store:add("source", { source = { path = "/tmp/a.lua" }, line = 1 })
		store:add("function", { name = "main" })
		sync:flush_now(function() end)

		assert_eq(2, #a.requests)
		assert_eq(2, #b.requests)
		assert_eq("setBreakpoints", a.requests[1].command)
		assert_eq("setBreakpoints", b.requests[1].command)
	end)

	it("records per-session status and aggregates the best one", function()
		local reg = types.register_defaults(Registry.new())
		local store = Store.new({ registry = reg })
		local a = fake_session("a")
		local b = fake_session("b", { verified = false })
		local sync = Sync.new({ store = store, registry = reg, env = env() })
		sync:attach(a)
		sync:attach(b)

		local bp = store:add("source", { source = { path = "/tmp/a.lua" }, line = 1 })
		sync:flush_now(function() end)

		assert_eq("verified", bp.sessions.a.status)
		assert_eq("rejected", bp.sessions.b.status)
		assert_eq("verified", bp.status, "aggregate prefers verified")
		assert_true(bp.verified)
	end)

	it("keeps intents alive when one session rejects", function()
		local reg = types.register_defaults(Registry.new())
		local store = Store.new({ registry = reg })
		local a = fake_session("a", { verified = false })
		local b = fake_session("b", { verified = false })
		local sync = Sync.new({ store = store, registry = reg, env = env() })
		sync:attach(a)
		sync:attach(b)
		local bp = store:add("source", { source = { path = "/tmp/a.lua" }, line = 1 })
		sync:flush_now(function() end)
		assert_eq("rejected", bp.status)
		assert_eq(1, #store:list("source"), "breakpoint is still there")
	end)

	it("detach stops delivery to the dead session", function()
		local reg = types.register_defaults(Registry.new())
		local store = Store.new({ registry = reg })
		local a = fake_session("a")
		local b = fake_session("b")
		local sync = Sync.new({ store = store, registry = reg, env = env() })
		sync:attach(a)
		sync:attach(b)
		sync:detach(b)
		store:add("source", { source = { path = "/tmp/a.lua" }, line = 1 })
		sync:flush_now(function() end)
		assert_eq(1, #a.requests)
		assert_eq(0, #b.requests)
	end)

	it("gates capabilities per session", function()
		local reg = types.register_defaults(Registry.new())
		local store = Store.new({ registry = reg })
		local full = fake_session("full")
		local bare = fake_session("bare", { caps = {} })
		local sync = Sync.new({ store = store, registry = reg, env = env() })
		sync:attach(full)
		sync:attach(bare)

		local bp = store:add("function", { name = "main" })
		sync:flush_now(function() end)

		assert_eq(1, #full.requests)
		assert_eq(0, #bare.requests, "bare session gets no function request")
		assert_eq("unsupported", bp.sessions.bare.status)
		assert_eq("verified", bp.sessions.full.status)
		assert_eq("verified", bp.status)
	end)
end)
