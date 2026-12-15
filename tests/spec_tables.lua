-- tests/spec_tables.lua
-- nvim-dap 风格纯表接口：dap.adapters.<name> / dap.configurations.<filetype>

local core = require("dap-core")
local Adapters = require("dap-core.adapters")

describe("plain tables: adapters", function()
	it("normalizes executable/server/spawn_tcp definitions", function()
		local exe = Adapters.normalize("demo-exe", { type = "executable", command = "demo", args = { "a" } })
		assert_eq("demo-exe", exe.type)
		assert_eq("stdio", exe.transport.kind)
		assert_eq("demo", exe.transport.command)
		assert_eq("a", exe.transport.args[1])

		local srv = Adapters.normalize("demo-srv", { type = "server", host = "h", port = 1 })
		assert_eq("tcp", srv.transport.kind)
		assert_eq("h", srv.transport.host)
		assert_eq(1, srv.transport.port)

		local sp = Adapters.normalize("demo-spawn", { type = "spawn_tcp", command = "d", args = { "{port}" } })
		assert_eq("spawn_tcp", sp.transport.kind)
		assert_eq("d", sp.transport.command)
	end)

	it("supports nvim-dap style server+executable and ${port} placeholder", function()
		local n = Adapters.normalize("demo-nvim", {
			type = "server",
			host = "127.0.0.1",
			port = "${port}",
			executable = { command = "demo", args = { "--port", "${port}" } },
			ready_timeout = 200,
		})
		assert_eq("spawn_tcp", n.transport.kind)
		assert_eq("demo", n.transport.command)
		assert_eq("--port", n.transport.args[1])
		assert_eq("{port}", n.transport.args[2])
		assert_eq(200, n.transport.ready_timeout)
	end)

	it("evaluates function values in configuration fields", function()
		local v, err = require("dap-core.config").substitute({
			program = function()
				return "/tmp/" .. "demo"
			end,
			nested = {
				fn = function()
					return "${workspaceFolder}/x"
				end,
			},
		}, { workspace_folder = "/w" })
		assert_eq(nil, err)
		assert_eq("/tmp/demo", v.program)
		assert_eq("/w/x", v.nested.fn)
		local _, ferr = require("dap-core.config").substitute({
			program = function()
				error("boom")
			end,
		}, {})
		assert_eq("config_function_failed", ferr and ferr.code)
	end)

	it("registers tables assigned to dap.adapters and resolves specs", function()
		Adapters.reset()
		core.setup()
		core.adapters["demo-plain"] =
			{ type = "executable", command = "demo-bin", args = { "--x" }, aliases = { "demoalias" } }
		local s = core.snapshot()
		local found = false
		for _, name in ipairs(s.adapters) do
			if name == "demo-plain" then
				found = true
			end
		end
		assert_eq(true, found)
		local spec, err = Adapters.resolve("demo-plain", { name = "c", type = "demo-plain", program = "p" }, {})
		assert_eq(nil, err)
		assert_eq("demo-bin", spec.transport.command)
		-- type 属于客户端字段，不进 DAP arguments
		assert_eq(nil, spec.arguments.type)
		-- 别名共享同一份定义
		local alias_spec, aerr = Adapters.resolve("demoalias", { name = "c" }, {})
		assert_eq(nil, aerr)
		assert_eq("demo-plain", alias_spec.type)
		core.adapters["demo-plain"] = nil
	end)
end)

describe("plain tables: configurations", function()
	it("binds by filetype implicitly and supports multiple configs", function()
		core.setup()
		core.configurations.demolang = {
			{ name = "Demo: One", type = "debugpy", request = "launch", program = "${file}" },
			{ name = "Demo: Two", type = "debugpy", request = "launch", program = "${file}" },
		}
		local list = core.configurations_for("demolang")
		assert_eq(2, #list)
		assert_eq("Demo: One", list[1].name)
		assert_eq("Demo: Two", list[2].name)
		local cfg = core.default_configuration("demolang")
		assert_eq("Demo: One", cfg.name)
		assert_eq("Demo: One", core.filetypes().demolang)
		-- 旧 API 仍然可用：core.configurations() 返回扁平列表
		local flat = core.configurations()
		local has = false
		for _, item in ipairs(flat) do
			if item.name == "Demo: Two" then
				has = true
			end
		end
		assert_eq(true, has)
	end)

	it("syncs changes made to the table and removes stale configs", function()
		core.setup()
		core.configurations.demolang = {
			{ name = "Demo: One", type = "debugpy" },
		}
		assert_eq(1, #core.configurations_for("demolang"))
		core.configurations.demolang = {
			{ name = "Demo: Three", type = "debugpy" },
		}
		local list = core.configurations_for("demolang")
		assert_eq(1, #list)
		assert_eq("Demo: Three", list[1].name)
		local flat = core.configurations()
		for _, item in ipairs(flat) do
			assert_eq(true, item.name ~= "Demo: One")
		end
		core.configurations.demolang = nil
		assert_eq(0, #core.configurations_for("demolang"))
		assert_eq(nil, core.filetypes().demolang)
		local still = false
		for _, item in ipairs(core.configurations()) do
			if item.name == "Demo: Three" then
				still = true
			end
		end
		assert_eq(false, still)
	end)

	it("accepts declarative tables through setup()", function()
		core.configurations.demolang = nil
		core.setup({
			adapters = { ["demo-setup"] = { type = "executable", command = "x" } },
			configurations = {
				demolang = { { name = "Demo: Setup", type = "demo-setup" } },
			},
		})
		local list = core.configurations_for("demolang")
		assert_eq(1, #list)
		assert_eq("Demo: Setup", list[1].name)
		core.configurations.demolang = nil
		core.adapters["demo-setup"] = nil
	end)
end)
