-- tests/run.lua
-- 零依赖测试入口：luajit tests/run.lua
-- 不依赖 busted / plenary / 真实 adapter。core 的所有语义都能在纯 Lua 下验证，
-- 这正是 "core 与 UI 分离 + env 注入" 的直接收益。

local here = (arg and arg[0] or ""):match("^(.*)/[^/]+$") or "."
package.path = here
	.. "/../lua/?.lua;"
	.. here
	.. "/../lua/?/init.lua;"
	.. here
	.. "/../examples/adapters/lua/?.lua;"
	.. here
	.. "/../examples/adapters/lua/?/init.lua;"
	.. package.path

local pass, fail = 0, 0
local failures = {}
local stack = {}

function describe(name, fn)
	table.insert(stack, name)
	local ok, err = pcall(fn)
	table.remove(stack)
	if not ok then
		fail = fail + 1
		table.insert(failures, { name = table.concat(stack, " > "), err = tostring(err) })
		print("  !! describe crashed: " .. tostring(err))
	end
end

function it(name, fn)
	local ok, err = pcall(fn)
	if ok then
		pass = pass + 1
	else
		fail = fail + 1
		local full = table.concat(stack, " > ") .. " > " .. name
		table.insert(failures, { name = full, err = tostring(err) })
		print("  FAIL " .. name .. "\n       " .. tostring(err))
	end
end

local function render(v)
	if type(v) == "table" then
		local ks = {}
		for k in pairs(v) do
			table.insert(ks, tostring(k))
		end
		table.sort(ks)
		local out = {}
		for _, k in ipairs(ks) do
			table.insert(out, k .. "=" .. render(v[k]))
		end
		return "{" .. table.concat(out, ", ") .. "}"
	end
	return tostring(v)
end

function assert_eq(expected, actual, msg)
	if expected ~= actual then
		error(string.format("%sexpected %s, got %s", msg and (msg .. ": ") or "", render(expected), render(actual)), 2)
	end
end

function assert_true(v, msg)
	if not v then
		error((msg or "expected truthy") .. ", got " .. render(v), 2)
	end
end

function assert_false(v, msg)
	if v then
		error((msg or "expected falsy") .. ", got " .. render(v), 2)
	end
end

function assert_table(v, msg)
	if type(v) ~= "table" then
		error((msg or "expected table") .. ", got " .. render(v), 2)
	end
end

local _json_lite = require("tests.json_lite")
require("dap-core.json").configure({ encode = _json_lite.encode, decode = _json_lite.decode })

require("dap-core.env").configure({
	notify = function(msg, level)
		if level and level >= 4 then
			error("notify(level=4): " .. tostring(msg))
		end
	end,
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
})

for _, spec in ipairs({
	"spec_adapters_dir",
	"spec_attach",
	"spec_ai_context",
	"spec_ai_tools",
	"spec_anchor",
	"spec_persist_anchor",
	"spec_boundary",
	"spec_breakpoint",
	"spec_compound",
	"spec_config",
	"spec_dap_spec",
	"spec_distro",
	"spec_env",
	"spec_example_kind",
	"spec_intent",
	"spec_jsonc",
	"spec_launchjson",
	"spec_mcp",
	"spec_multi",
	"spec_p1",
	"spec_p2",
	"spec_protocol",
	"spec_schema",
	"spec_session",
	"spec_sourcemap",
	"spec_state",
	"spec_sync",
	"spec_tables",
	"spec_var",
	"spec_watch",
	"spec_js_debug",
}) do
	print("# " .. spec)
	dofile(here .. "/" .. spec .. ".lua")
end

print(string.format("\n%d passed, %d failed", pass, fail))
if fail > 0 then
	for _, f in ipairs(failures) do
		print("  - " .. f.name)
	end
	os.exit(1)
end
os.exit(0)
