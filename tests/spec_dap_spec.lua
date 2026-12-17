-- tests/spec_dap_spec.lua
-- DAP 协议元数据一致性：capabilities / requests / events 各自唯一，并与实现互相校验。

local Spec = require("dap-core.dap_spec")
local Caps = require("dap-core.capabilities")
local Session = require("dap-core.session")
local core = require("dap-core")

describe("DAP capabilities manifest", function()
	it("has unique standard fields and unique aliases", function()
		local fields, aliases = {}, {}
		for _, c in ipairs(Spec.CAPABILITIES) do
			assert_true(type(c.field) == "string" and c.field ~= "", "field must be a string")
			assert_true(type(c.alias) == "string" and c.alias ~= "", "alias must be a string")
			assert_false(fields[c.field], "duplicate capability field: " .. c.field)
			assert_false(aliases[c.alias], "duplicate capability alias: " .. c.alias)
			fields[c.field] = true
			aliases[c.alias] = true
		end
	end)

	it("maps every alias to a known field and exposes field normalization", function()
		for alias, field in pairs(Spec.CAPABILITY_ALIAS) do
			assert_true(Spec.CAPABILITY_BY_FIELD[field] ~= nil, alias .. " maps to unknown field " .. field)
			assert_eq(field, Caps.field(alias))
			assert_eq(field, Caps.field(field))
		end
		assert_eq("supportSuspendDebuggee", Caps.field("suspend_debuggee"))
		assert_eq("supportSuspendDebuggee", Caps.field("supportSuspendDebuggee"))
		assert_eq("supportTerminateDebuggee", Caps.field("terminate_debuggee"))
		assert_eq("supportsStepBack", Caps.field("step_back"))
		assert_eq(nil, Spec.capability("reverse_continue"))
	end)

	it("supports() only answers boolean capabilities; get() returns raw values", function()
		local c = Caps.new({
			supportsConditionalBreakpoints = true,
			supportSuspendDebuggee = true,
			exceptionBreakpointFilters = { { filter = "all", label = "All" } },
		})
		assert_true(c:supports("conditional_breakpoints"))
		assert_true(c:supports("supportsConditionalBreakpoints"))
		assert_true(c:supports("suspend_debuggee"))
		assert_false(c:supports("exception_filters"))
		assert_eq("All", c:get("exception_filters")[1].label)
		assert_false(c:supports("supportsStepBack"))
	end)

	it("does not treat the old misspelled debuggee flags as supported", function()
		local c = Caps.new({ supportsSuspendDebuggee = true, supportsTerminateDebuggee = true })
		assert_false(c:supports("suspend_debuggee"))
		assert_false(c:supports("terminate_debuggee"))
	end)
end)

describe("DAP requests manifest", function()
	local session = Session.new({})

	it("has unique commands and valid directions", function()
		local seen = {}
		for _, r in ipairs(Spec.REQUESTS) do
			assert_true(type(r.command) == "string" and r.command ~= "", "command must be a string")
			assert_false(seen[r.command], "duplicate request command: " .. r.command)
			seen[r.command] = true
			assert_true(r.direction == "client" or r.direction == "reverse", "bad direction for " .. r.command)
		end
	end)

	it("declares only existing Session wrappers and capability aliases", function()
		for _, r in ipairs(Spec.REQUESTS) do
			if r.wrapper then
				assert_true(
					type(session[r.wrapper]) == "function",
					r.command .. " references missing Session:" .. r.wrapper
				)
			end
			if r.capability then
				assert_true(
					Spec.capability(r.capability) ~= nil,
					r.command .. " references unknown capability " .. r.capability
				)
			end
		end
	end)

	it("keeps public queries and the request manifest in sync", function()
		local declared = {}
		for _, r in ipairs(Spec.REQUESTS) do
			if r.query then
				assert_false(declared[r.query], "duplicate query mapping: " .. r.query)
				declared[r.query] = r.command
			end
		end
		local available = {}
		for _, name in ipairs(core.queries()) do
			available[name] = true
			if name ~= "configurations" and name ~= "request" then
				assert_true(declared[name] ~= nil, "public query missing from request manifest: " .. name)
			end
		end
		for name, command in pairs(declared) do
			assert_true(available[name], "manifest references unknown query " .. name .. " (" .. command .. ")")
		end
	end)

	it("covers every literal DAP command used in core lua sources", function()
		local scanned = {}
		for _, rel in ipairs({
			"lua/dap-core/session.lua",
			"lua/dap-core/init.lua",
			"lua/dap-core/breakpoint/sync.lua",
			"lua/dap-core/breakpoint/types/source.lua",
			"lua/dap-core/breakpoint/types/function.lua",
			"lua/dap-core/breakpoint/types/column.lua",
			"lua/dap-core/breakpoint/types/data.lua",
			"lua/dap-core/breakpoint/types/instruction.lua",
			"lua/dap-core/breakpoint/types/exception.lua",
		}) do
			local f = assert(io.open(rel, "r"))
			local src = f:read("*a")
			f:close()
			for cmd in src:gmatch('request%s*%(%s*"([A-Za-z]+)"') do
				scanned[cmd] = rel
			end
			for cmd in src:gmatch('request%s*=%s*"([A-Za-z]+)"') do
				scanned[cmd] = rel
			end
		end
		for cmd, rel in pairs(scanned) do
			assert_true(Spec.request(cmd) ~= nil, rel .. " sends undeclared request " .. cmd)
		end
	end)
end)

describe("DAP events manifest", function()
	it("declares unique event names and matches Session handlers", function()
		local seen = {}
		local handled = {}
		for _, e in ipairs(Spec.EVENTS) do
			assert_true(type(e.event) == "string" and e.event ~= "", "event must be a string")
			assert_false(seen[e.event], "duplicate event: " .. e.event)
			seen[e.event] = true
			if e.handled then
				table.insert(handled, e.event)
			end
		end
		table.sort(handled)
		assert_eq(table.concat(handled, ","), table.concat(Session.handled_events(), ","))
	end)
end)
