-- tests/spec_p2.lua
-- P2 查询面：source / modules / loadedSources / gotoTargets / completions /
-- exceptionInfo / disassemble / readMemory / breakpointLocations 的请求形状。

local Session = require("dap-core.session")
local Bus = require("dap-core.bus")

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

local function mk(respond)
	local s = Session.new({ bus = Bus.new(), env = env() })
	s.state:to("stopped")
	s.requests = {}
	function s:request(command, args, cb)
		table.insert(self.requests, { command = command, args = args })
		if respond then
			cb(nil, respond(command, args))
		end
	end
	return s
end

describe("P2 queries", function()
	it("source accepts both reference shapes", function()
		local s = mk()
		s:source({ source = { path = "/a.py" }, source_reference = 42 }, function() end)
		assert_eq("source", s.requests[1].command)
		assert_eq(42, s.requests[1].args.sourceReference)
		assert_eq("/a.py", s.requests[1].args.source.path)
	end)

	it("modules passes paging", function()
		local s = mk()
		s:modules({ start = 5, count = 10 }, function() end)
		assert_eq("modules", s.requests[1].command)
		assert_eq(5, s.requests[1].args.start)
		assert_eq(10, s.requests[1].args.count)
	end)

	it("loaded_sources unwraps sources", function()
		local got
		local s = mk(function()
			return { sources = { { path = "/x" } } }
		end)
		s:loaded_sources(function(_, sources)
			got = sources
		end)
		assert_eq("loadedSources", s.requests[1].command)
		assert_eq("/x", got[1].path)
	end)

	it("goto_targets keeps source/line/column", function()
		local s = mk()
		s:goto_targets({ source = { path = "/a" }, line = 3 }, function() end)
		assert_eq("gotoTargets", s.requests[1].command)
		assert_eq(3, s.requests[1].args.line)
	end)

	it("completions maps frame_id", function()
		local s = mk()
		s:completions({ text = "pri", column = 3, line = 1, frame_id = 7 }, function() end)
		assert_eq("completions", s.requests[1].command)
		assert_eq(7, s.requests[1].args.frameId)
		assert_eq("pri", s.requests[1].args.text)
	end)

	it("exception_info sends threadId", function()
		local s = mk()
		s:exception_info(9, function() end)
		assert_eq("exceptionInfo", s.requests[1].command)
		assert_eq(9, s.requests[1].args.threadId)
	end)

	it("disassemble maps snake_case args", function()
		local s = mk()
		s:disassemble({
			memory_reference = "0x1000",
			instruction_offset = -4,
			instruction_count = 8,
			resolve_symbols = true,
		}, function() end)
		local a = s.requests[1].args
		assert_eq("disassemble", s.requests[1].command)
		assert_eq("0x1000", a.memoryReference)
		assert_eq(-4, a.instructionOffset)
		assert_eq(8, a.instructionCount)
		assert_eq(true, a.resolveSymbols)

		-- 视图层用 offset/count 命名，也要映射成 DAP 要求的 instructionOffset/instructionCount
		local s2 = mk()
		s2:disassemble({ memory_reference = "0x2000", offset = 4, count = 16 }, function() end)
		local b = s2.requests[1].args
		assert_eq(4, b.instructionOffset)
		assert_eq(16, b.instructionCount)
	end)

	it("read_memory returns decoded detail", function()
		local detail
		local s = mk(function()
			return { address = "0x1000", data = "3q2+7w==", unreadableBytes = 0 }
		end)
		s:read_memory({ memory_reference = "0x1000", count = 4 }, function(_, _, d)
			detail = d
		end)
		assert_eq("readMemory", s.requests[1].command)
		assert_eq("deadbeef", detail.hex)
		assert_eq(0xde, detail.bytes[1])
		assert_eq(4, #detail.bytes)
		assert_eq("0x1000", s.requests[1].args.memoryReference)
	end)

	it("locations resolves locationReference to source/line/column", function()
		local got
		local s = mk(function()
			return { source = { path = "/a.rs" }, line = 10, column = 3 }
		end)
		s:locations({ location_reference = 42 }, function(_, body)
			got = body
		end)
		assert_eq("locations", s.requests[1].command)
		assert_eq(42, s.requests[1].args.locationReference)
		assert_eq("/a.rs", got.source.path)
		assert_eq(10, got.line)
		assert_eq(3, got.column)
	end)

	it("locations accepts a bare reference number", function()
		local s = mk(function()
			return { source = { path = "/a.rs" }, line = 1, column = 1 }
		end)
		s:locations(7, function() end)
		assert_eq(7, s.requests[1].args.locationReference)
	end)

	it("capabilities aliases supportsLocationsRequest", function()
		local Caps = require("dap-core.capabilities")
		assert_true(Caps.new({ supportsLocationsRequest = true }):supports("locations"))
		assert_false(Caps.new({}):supports("locations"))
	end)

	it("breakpoint_locations unwraps breakpoints", function()
		local got
		local s = mk(function()
			return { breakpoints = { { line = 3, column = 5 } } }
		end)
		s:breakpoint_locations({ source = { path = "/a" }, line = 1, end_line = 9 }, function(_, list)
			got = list
		end)
		assert_eq("breakpointLocations", s.requests[1].command)
		assert_eq(9, s.requests[1].args.endLine)
		assert_eq(5, got[1].column)
	end)
end)
