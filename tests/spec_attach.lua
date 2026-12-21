-- tests/spec_attach.lua
-- Interactive attach configuration helpers: defaults, validation, messages.

local Attach = require("dap-core.attach")

local function with_input(value, fn)
	local old_vim = rawget(_G, "vim")
	local prompts = {}
	_G.vim = {
		fn = {
			input = function(label, default)
				table.insert(prompts, { label = label, default = default })
				return value
			end,
		},
		trim = function(s)
			return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
		end,
	}
	local ok, res = pcall(fn)
	_G.vim = old_vim
	if not ok then
		error(res, 0)
	end
	return res, prompts
end

local function expect_error(fn, pattern)
	local ok, err = pcall(fn)
	assert_false(ok, "expected error")
	assert_true(tostring(err):find(pattern, 1, true) ~= nil, "error message: " .. tostring(err))
end

describe("attach input helpers", function()
	it("prompts for a PID and returns an integer", function()
		local pid, prompts = with_input("4321", function()
			return Attach.pid("Rust process PID: ")
		end)
		assert_eq(4321, pid)
		assert_eq("Rust process PID: ", prompts[1].label)
		assert_eq("", prompts[1].default)
	end)

	it("uses default labels and rejects empty or non-positive PIDs", function()
		local pid, prompts = with_input("77", function()
			return Attach.pid()
		end)
		assert_eq(77, pid)
		assert_eq("PID to attach: ", prompts[1].label)

		expect_error(function()
			with_input("", function()
				return Attach.pid()
			end)
		end, "Attach cancelled or invalid input")
		expect_error(function()
			with_input("0", function()
				return Attach.pid()
			end)
		end, "Attach cancelled or invalid input")
		expect_error(function()
			with_input("12.5", function()
				return Attach.pid()
			end)
		end, "Attach cancelled or invalid input")
	end)

	it("prompts for a port with default and checks range", function()
		local port, prompts = with_input("9230", function()
			return Attach.port("Node --inspect port: ", "9229")
		end)
		assert_eq(9230, port)
		assert_eq("9229", prompts[1].default)

		expect_error(function()
			with_input("70000", function()
				return Attach.port("Port: ", "9229")
			end)
		end, "Invalid attach port")
		expect_error(function()
			with_input("abc", function()
				return Attach.port()
			end)
		end, "Attach cancelled or invalid input")
	end)

	it("trims host input and rejects an empty host", function()
		local host, prompts = with_input("  localhost  ", function()
			return Attach.host("debugpy host: ", "127.0.0.1")
		end)
		assert_eq("localhost", host)
		assert_eq("127.0.0.1", prompts[1].default)

		expect_error(function()
			with_input("   ", function()
				return Attach.host("debugpy host: ", "127.0.0.1")
			end)
		end, "Attach cancelled: host is empty")
	end)
end)
