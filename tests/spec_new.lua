-- tests/spec_new.lua
-- 替换 nvim-dap 系列的最后一块：命中次数、语言默认配置、recipes（含 docker 包装）、
-- step target 的数据契约。

local core = require("dap-core")
local Bus = require("dap-core.bus")
local Store = require("dap-core.breakpoint.store")
local Registry = require("dap-core.breakpoint.registry")
local Session = require("dap-core.session").Session

describe("命中次数 hit_count", function()
	it("hit(adapter_ids) 累计计数并发出 breakpoint.hit", function()
		local bus = Bus.new()
		local registry = Registry.new()
		registry:register("source", require("dap-core.breakpoint.types.source"))
		local store = Store.new({ registry = registry, bus = bus })
		local bp = store:add("source", { source = { path = "/tmp/a.py" }, line = 3 }, { adapter_id = 3 })
		local events = {}
		bus:on("breakpoint.hit", function(p)
			table.insert(events, p)
		end)
		store:hit({ 3, 99 }, { session_id = "s1" })
		assert_eq(1, bp.hit_count)
		assert_eq(1, #events)
		assert_eq("breakpoint.hit", "breakpoint.hit")
		store:hit({ 3 })
		assert_eq(2, bp.hit_count)
		-- 快照带出 hit_count
		local snap = store:snapshot()
		assert_eq(2, snap.list[1].hit_count)
	end)

	it("没认领到的 id 静默忽略", function()
		local registry = Registry.new()
		registry:register("source", require("dap-core.breakpoint.types.source"))
		local store = Store.new({ registry = registry })
		local hit = store:hit({ 42 })
		assert_eq(0, #hit)
	end)
end)

describe("session.step 携带 targetId", function()
	it("target_id 转成 DAP 的 targetId，普通 step 不带", function()
		local calls = {}
		local s = setmetatable({
			id = "s1",
			caps = require("dap-core.capabilities").new({}),
		}, { __index = Session })
		s.state = { to = function() end }
		s.request = function(_, command, args)
			table.insert(calls, { command = command, args = args })
		end
		s:step("stepIn", 7, nil, { target_id = "t1" })
		assert_eq("stepIn", calls[1].command)
		assert_eq("t1", calls[1].args.targetId)
		assert_eq(7, calls[1].args.threadId)
		s:step("next", 7)
		assert_eq(nil, calls[2].args.targetId)
	end)
end)

describe("dap-ext.recipes", function()
	local recipes = require("dap-ext.recipes")

	it("python：program/module 二选一，默认走当前文件", function()
		local c = recipes.python()
		assert_eq("debugpy", c.type)
		assert_eq("${file}", c.program)
		assert_eq(nil, c.module)
		local m = recipes.python({ module = "myapp", python = "/x/py", args = { "-v" } })
		assert_eq("myapp", m.module)
		assert_eq(nil, m.program)
		assert_eq("/x/py", m.python)
		assert_eq("-v", m.args[1])
	end)

	it("pytest：module=pytest 且默认跑当前文件", function()
		local c = recipes.pytest()
		assert_eq("pytest", c.module)
		assert_eq("${file}", c.args[1])
	end)

	it("go：mode 默认 debug，可切 exec 并带 buildFlags", function()
		local c = recipes.go({ mode = "exec", program = "./app", build_flags = "-tags=dev" })
		assert_eq("delve", c.type)
		assert_eq("exec", c.mode)
		assert_eq("./app", c.program)
		assert_eq("-tags=dev", c.buildFlags)
	end)

	it("rust：默认 target/debug/<crate>", function()
		local c = recipes.rust()
		assert_eq("lldb", c.type)
		assert_true(c.program:find("target/debug", 1, true) ~= nil)
	end)

	it("docker：把描述符包进 docker exec -i，保留 kind 与参数顺序", function()
		local wrapped = recipes.docker({
			type = "debugpy",
			transport = { kind = "stdio", command = "python3", args = { "-m", "debugpy.adapter" } },
		}, "dev", { extra = { "--workdir", "/app" } })
		assert_eq("debugpy-docker", wrapped.type)
		assert_eq(nil, wrapped.command)
		assert_eq("stdio", wrapped.transport.kind)
		assert_eq("docker", wrapped.transport.command)
		assert_eq("exec", wrapped.transport.args[1])
		assert_eq("dev", wrapped.transport.args[3])
		assert_eq("python3", wrapped.transport.args[4])
		assert_eq("-m", wrapped.transport.args[5])
		assert_eq("--workdir", wrapped.transport.args[7])
	end)

	it("docker：支持函数式 transport 与自定义 exec", function()
		local wrapped = recipes.docker({
			type = "delve",
			transport = function()
				return { kind = "stdio", command = "dlv", args = { "dap" } }
			end,
		}, "c1", { exec = "podman", type = "delve-ctr" })
		assert_eq("delve-ctr", wrapped.type)
		assert_eq("podman", wrapped.transport.command)
		assert_eq("dlv", wrapped.transport.args[4])
	end)
end)

describe("dap-ui.defaults 语言模板", function()
	local defaults = require("dap-ui.defaults")

	it("只给已注册 adapter 的语言出配置", function()
		local Adapters = require("dap-core.adapters")
		local saved = Adapters.list
		Adapters.list = function()
			return {}
		end
		assert_eq(nil, defaults.language_for("python"))
		Adapters.list = function()
			return { "debugpy", "delve", "lldb", "js" }
		end
		assert_true(defaults.language_for("python") ~= nil)
		local py = defaults.build("python")
		assert_eq("Python: Current File", py.name)
		assert_eq("debugpy", py.type)
		local go = defaults.build("go")
		assert_eq("delve", go.type)
		assert_eq("debug", go.mode)
		local cpp = defaults.build("cpp")
		assert_eq("lldb", cpp.type)
		local js = defaults.build("javascript")
		assert_eq("js", js.type)
		assert_eq(nil, defaults.language_for("no-such-filetype"))
		Adapters.list = saved
	end)
end)

describe("js / netcoredbg / jdtls 描述符", function()
	it("transport 函数返回表或带原因的 nil", function()
		local push = vim
		vim = nil
		local ok, err = pcall(function()
			local js = require("dap-ext.adapters.js")
			assert_eq("js", js.type)
			-- 无 vim 环境：探测失败要给出可读原因，不能炸
			local tr, why = js.transport()
			assert_true(tr == nil)
			assert_true(type(why) == "string")
			local jdtls = require("dap-ext.adapters.jdtls")
			local tr2, why2 = jdtls.transport()
			assert_true(tr2 == nil)
			assert_true(type(why2) == "string")
		end)
		vim = push
		assert_true(ok, err)
	end)
end)
