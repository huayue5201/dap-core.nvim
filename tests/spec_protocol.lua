-- tests/spec_protocol.lua
local Protocol = require("dap-core.protocol")

local function harness(decoder)
	local written = {}
	local events = {}
	local proto = Protocol.new({
		write = function(bytes)
			table.insert(written, bytes)
			return true
		end,
		on_event = function(name, body)
			table.insert(events, { name = name, body = body })
		end,
		decoder = decoder,
		encoder = {
			encode = function(msg)
				return string.format("M%d", msg.seq or 0)
			end,
		},
	})
	return proto, written, events
end

local function frame(body)
	return string.format("Content-Length: %d\r\n\r\n%s", #body, body)
end

describe("protocol framing", function()
	it("writes a Content-Length header", function()
		local proto, written = harness(function()
			return {}
		end)
		proto:send({ seq = 1, type = "request", command = "threads" })
		assert_eq(1, #written)
		local header, body = written[1]:match("^(Content%-Length: %d+\r\n\r\n)(.*)$")
		assert_true(header ~= nil, "header missing: " .. written[1])
		assert_eq("M1", body)
		assert_eq(#body, tonumber(header:match("%d+")))
	end)

	it("delivers a whole frame", function()
		local proto, _, events = harness(function(body)
			return { type = "event", event = body, body = { ok = true } }
		end)
		proto:receive(frame("initialized"))
		assert_eq(1, #events)
		assert_eq("initialized", events[1].name)
		assert_eq(true, events[1].body.ok)
	end)

	it("survives byte-by-byte fragmentation", function()
		local proto, _, events = harness(function(body)
			return { type = "event", event = body }
		end)
		local bytes = frame("stopped")
		for i = 1, #bytes do
			proto:receive(bytes:sub(i, i))
		end
		assert_eq(1, #events)
		assert_eq("stopped", events[1].name)
	end)

	it("handles two frames in one chunk", function()
		local proto, _, events = harness(function(body)
			return { type = "event", event = body }
		end)
		proto:receive(frame("a") .. frame("b"))
		assert_eq(2, #events)
		assert_eq("a", events[1].name)
		assert_eq("b", events[2].name)
	end)

	it("multiplexes responses by request_seq", function()
		local replies = {
			{ type = "response", request_seq = 1, success = true, body = { one = true } },
			{ type = "response", request_seq = 2, success = false, message = "nope" },
		}
		local proto = Protocol.new({
			write = function()
				return true
			end,
			decoder = function()
				return table.remove(replies, 1)
			end,
			encoder = {
				encode = function()
					return "x"
				end,
			},
		})
		local got = {}
		proto:request("threads", {}, function(err, body)
			got[1] = { err = err, body = body }
		end)
		proto:request("evaluate", {}, function(err, body)
			got[2] = { err = err, body = body }
		end)
		proto:receive(frame("r1") .. frame("r2"))
		assert_eq(nil, got[1].err)
		assert_eq(true, got[1].body.one)
		assert_eq("request_failed", got[2].err.code)
		assert_eq("nope", got[2].err.message)
	end)

	it("fails pending requests on close", function()
		local proto = harness(function()
			return {}
		end)
		local captured
		proto:request("threads", {}, function(err)
			captured = err
		end)
		proto:close("adapter gone")
		assert_eq("protocol_closed", captured.code)
	end)
end)
