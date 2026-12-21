-- tests/spec_config.lua
-- 配置层：变量替换、configuration 存储、adapter 解析、launch intent、线日志。

local Config = require("dap-core.config")
local Adapters = require("dap-core.adapters")
-- 内建描述符（debugpy/delve/…）不在 core 里，这里显式装一次：
-- 本文件是唯一需要"内置描述符长什么样"的 core 侧测试。
require("dap-ext.adapters").install()
local log = require("dap-core.log")
local intent = require("dap-core.intent")
local Bus = require("dap-core.bus")

local ctx_base = {
	workspace_folder = "/home/u/proj",
	file = "/home/u/proj/src/main.py",
	inputs = {},
}

describe("config.substitute", function()
	it("resolves file variables", function()
		local out, err = Config.substitute({
			program = "${file}",
			cwd = "${workspaceFolder}",
			rel = "${relativeFile}",
			base = "${fileBasename}",
			stem = "${fileBasenameNoExtension}",
			dir = "${fileDirname}",
			ext = "${fileExtname}",
			ws_base = "${workspaceFolderBasename}",
		}, ctx_base)
		assert_eq(nil, err)
		assert_eq("/home/u/proj/src/main.py", out.program)
		assert_eq("/home/u/proj", out.cwd)
		assert_eq("src/main.py", out.rel)
		assert_eq("main.py", out.base)
		assert_eq("main", out.stem)
		assert_eq("/home/u/proj/src", out.dir)
		assert_eq(".py", out.ext)
		assert_eq("proj", out.ws_base)
	end)

	it("resolves env variables and keeps surrounding text", function()
		local out, err = Config.substitute({ args = { "--home=${env:HOME}", "plain" } }, ctx_base)
		assert_eq(nil, err)
		assert_eq("--home=" .. tostring(os.getenv("HOME")), out.args[1])
		assert_eq("plain", out.args[2])
	end)

	it("resolves inputs, lazily and eagerly", function()
		local ctx = { inputs = {
			port = 5678,
			lazy = function()
				return "z"
			end,
		} }
		local out, err = Config.substitute({ a = "${input:port}", b = "${input:lazy}" }, ctx)
		assert_eq(nil, err)
		assert_eq("5678", out.a)
		assert_eq("z", out.b)
	end)

	it("reports unresolved inputs with the input name", function()
		local out, err = Config.substitute({ a = "${input:port}" }, { inputs = {} })
		assert_eq(nil, out)
		assert_eq("unresolved_input", err.code)
		assert_eq("port", err.detail.input)
	end)

	it("reports unknown variables instead of silently emptying them", function()
		local out, err = Config.substitute({ a = "${nope}" }, ctx_base)
		assert_eq(nil, out)
		assert_eq("unknown_variable", err.code)
		assert_eq("nope", err.detail.variable)
	end)

	it("refuses ${command:...} explicitly", function()
		local _, err = Config.substitute({ a = "${command:pickArgs}" }, ctx_base)
		assert_eq("unsupported_variable", err.code)
	end)

	it("resolves nested tables but not deep cycles", function()
		local cfg = { env = { A = "${fileBasename}" }, list = { { p = "${file}" } } }
		local out, err = Config.substitute(cfg, ctx_base)
		assert_eq(nil, err)
		assert_eq("main.py", out.env.A)
		assert_eq("/home/u/proj/src/main.py", out.list[1].p)
	end)

	it("reports missing file context as unresolved", function()
		local out, err = Config.substitute({ a = "${file}" }, { workspace_folder = "/x" })
		assert_eq(nil, out)
		assert_eq("unresolved_variable", err.code)
	end)
end)

describe("config store", function()
	it("adds, overrides by name, removes and lists", function()
		local store = Config.store({})
		assert_table(store:add({ name = "a", type = "debugpy" }))
		assert_table(store:add({ name = "b", type = "delve" }))
		local err
		_, err = store:add({ type = "debugpy" })
		assert_eq("invalid_configuration", err.code)

		store:add({ name = "a", type = "debugpy", program = "x.py" })
		assert_eq(2, #store:list(), "same name overrides, does not duplicate")
		assert_eq("x.py", store:get("a").program)
		assert_eq("b", store:get(2).name)

		assert_true(store:remove("a"))
		assert_false(store:remove("a"))
		assert_eq(1, #store:names())
	end)

	it("merges overrides without mutating the stored config", function()
		local store = Config.store({})
		store:add({ name = "a", type = "debugpy", args = { "1" } })
		local merged = store:merge(store:get("a"), { args = { "2" } })
		assert_eq("2", merged.args[1])
		assert_eq("1", store:get("a").args[1])
	end)
end)

describe("adapters", function()
	it("builds a stdio spec from a builtin definition", function()
		local spec, err = Adapters.resolve("debugpy", {
			name = "py",
			type = "debugpy",
			program = "${file}",
			console = "internalConsole",
		}, ctx_base)
		assert_eq(nil, err)
		assert_eq("debugpy", spec.type)
		assert_eq("py", spec.name)
		assert_eq("launch", spec.request)
		assert_eq("stdio", spec.transport.kind)
		assert_eq("python3", spec.transport.command)
		assert_eq("-m", spec.transport.args[1])
		assert_eq("/home/u/proj/src/main.py", spec.arguments.program)
		assert_eq("internalConsole", spec.arguments.console)
		-- client 自己的键不能漏给 adapter
		assert_eq(nil, spec.arguments.name)
		assert_eq(nil, spec.arguments.type)
		assert_eq(nil, spec.arguments.request)
		assert_eq(nil, spec.arguments.transport)
	end)

	it("resolves aliases to the same definition", function()
		local spec = Adapters.resolve("go", { name = "g" }, ctx_base)
		assert_eq("delve", spec.type)
		assert_eq("dlv", spec.transport.command)
		assert_eq("dap", spec.transport.args[1])
		-- delve 是 TCP server：走 spawn_tcp，端口占位符用单花括号（${} 归配置层）
		assert_eq("spawn_tcp", spec.transport.kind)
		assert_eq("--listen=127.0.0.1:{port}", spec.transport.args[2])
	end)

	it("lets a configuration override the transport", function()
		local spec = Adapters.resolve("debugpy", {
			name = "py",
			transport = { kind = "tcp", host = "127.0.0.1", port = 5678 },
		}, ctx_base)
		assert_eq("tcp", spec.transport.kind)
		assert_eq(5678, spec.transport.port)
	end)

	it("supports a transport function and substitutes inside transport", function()
		Adapters.register({
			type = "fake",
			transport = function(config)
				return { kind = "stdio", command = config.exe, args = { config.script } }
			end,
		})
		local spec, err = Adapters.resolve("fake", {
			name = "f",
			exe = "/bin/sh",
			script = "${file}",
		}, ctx_base)
		assert_eq(nil, err)
		assert_eq("/bin/sh", spec.transport.command)
		assert_eq("/home/u/proj/src/main.py", spec.transport.args[1])
		-- 配置里的原样字段仍会透传（adapter 忽略未知字段；要裁剪由 adapter 定义决定）
		assert_eq("/bin/sh", spec.arguments.exe)
	end)

	it("reports unknown adapters with the known list", function()
		local spec, err = Adapters.resolve("nope", { name = "x" }, ctx_base)
		assert_eq(nil, spec)
		assert_eq("unknown_adapter", err.code)
		assert_true(#err.detail.known >= 2)
	end)

	it("strips internal __ keys", function()
		local spec = Adapters.resolve("debugpy", { name = "x", __tmp = 1, program = "a" }, ctx_base)
		assert_eq(nil, spec.arguments.__tmp)
		assert_eq("a", spec.arguments.program)
	end)
end)

describe("intent session.launch", function()
	local function make_ctx(opts)
		opts = opts or {}
		local started = {}
		local bus = Bus.new()
		local store = Config.store({
			configurations = opts.configurations,
			inputs = opts.inputs,
		})
		local function fake_session()
			return {
				id = "s" .. (#started + 1),
				start = function(_, spec)
					if opts.start_error then
						return nil, opts.start_error
					end
					table.insert(started, spec)
					return true
				end,
				phase = function()
					return "initializing"
				end,
			}
		end
		local ctx = {
			bus = bus,
			configs = store,
			adapters = Adapters,
			session = {
				phase = function()
					return "detached"
				end,
			},
			new_session = fake_session,
			config_context = function()
				return ctx_base
			end,
		}
		return ctx, started, bus
	end

	it("launches a named configuration", function()
		local ctx, started = make_ctx({
			configurations = {
				{ name = "py", type = "debugpy", program = "${fileBasenameNoExtension}.py" },
			},
		})
		local res, err = intent.apply(ctx, { type = "session.launch", name = "py" })
		assert_eq(nil, err)
		assert_eq("py", started[1].name)
		assert_eq("main.py", started[1].arguments.program)
		assert_eq("initializing", res.phase)
		assert_eq("py", res.spec.name)
	end)

	it("launches an inline configuration and applies overrides", function()
		local ctx, started = make_ctx()
		local res, err = intent.apply(ctx, {
			type = "session.launch",
			config = { name = "py", type = "debugpy", program = "a.py" },
			overrides = { program = "b.py" },
		})
		assert_eq(nil, err)
		assert_eq("b.py", started[1].arguments.program)
		assert_eq("b.py", res.spec.arguments.program)
	end)

	it("launches by adapter name only", function()
		local ctx, started = make_ctx()
		assert_table(intent.apply(ctx, { type = "session.launch", adapter = "debugpy" }))
		assert_eq("debugpy", started[1].type)
		assert_eq("launch", started[1].request)
	end)

	it("errors on unknown configuration names", function()
		local ctx = make_ctx()
		local res, err = intent.apply(ctx, { type = "session.launch", name = "ghost" })
		assert_eq(nil, res)
		assert_eq("unknown_configuration", err.code)
	end)

	it("propagates adapter resolution errors", function()
		local ctx = make_ctx()
		local res, err = intent.apply(ctx, {
			type = "session.launch",
			config = { name = "a", type = "debugpy", program = "${input:which}" },
		})
		assert_eq(nil, res)
		assert_eq("unresolved_input", err.code)
	end)

	it("propagates start errors", function()
		local ctx = make_ctx({
			configurations = { { name = "py", type = "debugpy" } },
			start_error = { code = "already_started", message = "nope" },
		})
		local res, err = intent.apply(ctx, { type = "session.launch", name = "py" })
		assert_eq(nil, res)
		assert_eq("already_started", err.code)
	end)

	it("adds / removes configurations and answers inputs", function()
		local ctx = make_ctx()
		local events = {}
		for _, name in ipairs({ "config.added", "config.removed", "config.input" }) do
			ctx.bus:on(name, function()
				table.insert(events, name)
			end)
		end
		assert_table(intent.apply(ctx, {
			type = "config.add",
			config = { name = "go", type = "delve" },
		}))
		assert_eq("go", ctx.configs:get("go").name)
		assert_table(intent.apply(ctx, { type = "config.set_input", name = "port", value = 5678 }))
		assert_eq(5678, ctx.configs.inputs.port)
		assert_table(intent.apply(ctx, { type = "config.remove", name = "go" }))
		assert_eq(nil, ctx.configs:get("go"))
		assert_eq(3, #events)
	end)
end)

describe("wire log", function()
	it("is a no-op when disabled", function()
		log.configure(nil)
		log.clear()
		log.wire("→", "{}")
		log.write("info", "hello %s", "world")
		assert_eq(0, #log.tail())
	end)

	it("keeps a bounded ring buffer and honours levels", function()
		log.configure({ enabled = true, level = "info", wire = true, sink = function() end })
		log.clear()
		log.write("debug", "hidden")
		log.write("info", "visible")
		log.wire("←", '{"seq":1}')
		local lines = log.tail()
		assert_eq(2, #lines)
		assert_true(lines[1]:find("visible", 1, true) ~= nil)
		assert_true(lines[2]:find("←", 1, true) ~= nil)
		assert_eq(1, #log.tail(1))
		log.configure(nil)
	end)

	it("persists and restores configuration", function()
		local file = os.tmpname()
		log.configure({ enabled = true, level = "debug", persist = true, file = file })
		local saved = log.load_persisted(file)
		assert_table(saved)
		assert_true(saved.enabled)
		assert_eq("debug", saved.level)
		assert_true(saved.wire)
		log.configure({ enabled = false, persist = true, file = file })
		saved = log.load_persisted(file)
		assert_table(saved)
		assert_false(saved.enabled)
		assert_eq("info", saved.level)
		assert_false(saved.wire)
		os.remove(file)
		log.configure(nil)
	end)
end)
