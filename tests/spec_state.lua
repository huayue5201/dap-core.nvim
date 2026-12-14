-- tests/spec_state.lua
local State = require("dap-core.state")

describe("state machine", function()
	it("starts detached", function()
		assert_eq("detached", State.new():get())
	end)

	it("rejects illegal transition with structured error", function()
		local m = State.new()
		local ok, err = m:to("running")
		assert_false(ok, "detached → running must fail")
		assert_eq("illegal_transition", err.code)
		assert_eq("detached", m:get(), "state must not change on failure")
	end)

	it("walks the happy path", function()
		local seen = {}
		local m = State.new({
			on_transition = function(from, to)
				table.insert(seen, from .. ">" .. to)
			end,
		})
		for _, s in ipairs({ "starting", "initializing", "configuring", "running", "stopped", "running" }) do
			local ok, err = m:to(s)
			assert_true(ok, "failed to go to " .. s .. ": " .. tostring(err))
		end
		assert_eq("running", m:get())
		assert_eq(6, #seen)
	end)

	it("is idempotent for same-state transitions", function()
		local m = State.new()
		m:to("starting")
		local ok = m:to("starting")
		assert_true(ok)
		assert_eq("starting", m:get())
	end)

	it("rejects unknown target states", function()
		local ok, err = State.new():to("exploded")
		assert_false(ok)
		assert_eq("unknown_state", err.code)
	end)

	it("supports is() with a list", function()
		local m = State.new()
		assert_true(m:is({ "detached", "running" }))
		assert_false(m:is({ "running", "stopped" }))
	end)
end)
