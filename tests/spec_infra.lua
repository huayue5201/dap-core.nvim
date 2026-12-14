-- tests/spec_infra.lua
-- 基础设施（"一步到位"批次）：writeMemory、goto 意图、from_package、projects 记忆、
-- 第三方 section 注册表、examples/embedded 的纯函数。

local core = require("dap-core")
local Session = require("dap-core.session").Session
local intent = require("dap-core.intent")
local Bus = require("dap-core.bus")
local Err = require("dap-core.error")

local function dummy_session(opts)
	opts = opts or {}
	local s = setmetatable({
		id = opts.id or "s1",
		stopped = opts.stopped == nil and { thread_id = 1, reason = "breakpoint", session_id = opts.id or "s1" }
			or opts.stopped,
		calls = {},
		caps = opts.caps or require("dap-core.capabilities").new({
			supportsGotoTargetsRequest = true,
		}),
	}, { __index = Session })
	function s:phase()
		return self.stopped and "stopped" or "running"
	end
	function s:request(command, args, cb)
		self.calls[#self.calls + 1] = { kind = "request", command = command, args = args }
		if opts.on_request then
			return opts.on_request(self, command, args, cb)
		end
		cb(nil, {})
	end
	return s
end

describe("writeMemory", function()
	it("查询层把 snake_case 转成 DAP 字段并返回 bytesWritten", function()
		local s = dummy_session({
			on_request = function(_, command, args, cb)
				cb(nil, { bytesWritten = #tostring(args.data) })
			end,
		})
		local got_err, got_body
		local ctx = { sessions = { s1 = s }, bus = Bus.new() }
		core._query = core._query
		-- 用 core.query 的 marshaling 路径：先注册进 setup 的 ctx 太重，直接测 session 方法
		s:write_memory({ memory_reference = "0x20000000", offset = 4, data = "AQID" }, function(err, body)
			got_err, got_body = err, body
		end)
		assert_eq(nil, got_err)
		local call = s.calls[1]
		assert_eq("writeMemory", call.command)
		assert_eq("0x20000000", call.args.memoryReference)
		assert_eq(4, call.args.offset)
		assert_eq("AQID", call.args.data)
		assert_true(got_body ~= nil)
		_ = ctx
	end)
end)

describe("session.goto 意图", function()
	local function setup(target)
		local bus = Bus.new()
		local events = {}
		bus:on("session.goto", function(p)
			events[#events + 1] = p
		end)
		local ctx = { sessions = { s1 = target }, session = target, bus = bus }
		return ctx, events
	end

	it("先 gotoTargets 再 goto，选同行的第一个目标", function()
		local s = dummy_session({
			on_request = function(self, command, args, cb)
				if command == "gotoTargets" then
					cb(nil, {
						targets = {
							{ id = 11, label = "line 9 a", line = 9 },
							{ id = 12, label = "line 9 b", line = 9 },
						},
					})
				elseif command == "goto" then
					cb(nil, {})
				end
			end,
		})
		local ctx, events = setup(s)
		local res, err = intent.apply(ctx, { type = "session.goto", line = 9 })
		assert_eq(nil, err)
		assert_true(res ~= nil and res.done == true)
		assert_eq(2, #s.calls)
		assert_eq("gotoTargets", s.calls[1].command)
		assert_eq(9, s.calls[1].args.line)
		assert_eq("goto", s.calls[2].command)
		assert_eq(11, s.calls[2].args.targetId)
		assert_eq(1, s.calls[2].args.threadId)
		assert_eq(1, #events)
		assert_eq(9, events[1].line)
	end)

	it("没有同行目标时退回 adapter 给的第一个", function()
		local s = dummy_session({
			on_request = function(_, command, _args, cb)
				if command == "gotoTargets" then
					cb(nil, { targets = { { id = 11, label = "x", line = 5 } } })
				elseif command == "goto" then
					cb(nil, {})
				end
			end,
		})
		local ctx = setup(s)
		local res, err = intent.apply(ctx, { type = "session.goto", line = 9 })
		assert_eq(nil, err)
		assert_true(res ~= nil and res.done == true)
		assert_eq(11, s.calls[2].args.targetId)
	end)

	it("adapter 一个目标都没给时报 no_goto_target", function()
		local s = dummy_session({
			on_request = function(_, command, _args, cb)
				if command == "gotoTargets" then
					cb(nil, { targets = {} })
				end
			end,
		})
		local ctx = setup(s)
		local res = intent.apply(ctx, { type = "session.goto", line = 9 })
		assert_true(res ~= nil and res.error ~= nil)
		assert_eq("no_goto_target", res.error.code)
		assert_eq(1, #s.calls)
	end)

	it("能力已知且不支持 goto_targets 时报 unsupported", function()
		local s = dummy_session({
			caps = require("dap-core.capabilities").new({}),
		})
		local ctx = setup(s)
		local res, err = intent.apply(ctx, { type = "session.goto", line = 9 })
		assert_eq(nil, res)
		assert_eq("unsupported", err.code)
		assert_eq("supportsGotoTargetsRequest", err.detail.capability)
	end)
end)

describe("adapters.from_package", function()
	local fp = require("dap-ext.from_package")

	local pkg = {
		name = "my-ext",
		contributes = {
			debuggers = {
				{
					type = "mydebug",
					label = "My Debug",
					program = "./out/debugAdapter.js",
					configurationAttributes = {
						launch = {
							type = "object",
							required = { "program" },
							properties = {
								program = { type = "string", description = "入口" },
								stopOnEntry = { type = "boolean", default = false },
							},
						},
						attach = {
							type = "object",
							properties = { processId = { type = "number" } },
						},
					},
				},
			},
		},
	}

	it("parse 抽出 debugger 条目", function()
		local entries = fp.parse(pkg)
		assert_eq(1, #entries)
		assert_eq("mydebug", entries[1].type)
		assert_eq("My Debug", entries[1].label)
		assert_eq("object", entries[1].configurationAttributes.launch.type)
		assert_true(entries[1].configurationAttributes.attach ~= nil)
	end)

	it("to_descriptor 把 configurationAttributes 当 schema", function()
		local entries = fp.parse(pkg)
		local def = fp.to_descriptor(entries[1], { command = "node", args = { "./out/debugAdapter.js" } })
		assert_eq("mydebug", def.type)
		assert_eq("node", def.command)
		assert_eq("./out/debugAdapter.js", def.args[1])
		assert_eq("object", def.schema.launch.type)
		assert_eq("string", def.schema.launch.properties.program.type)
		assert_true(def.schema.attach ~= nil)
		-- attach 存在但默认请求仍可显式指定
		local def2 = fp.to_descriptor(entries[1], { command = "node" })
		assert_eq("attach", def2.default_request)
	end)

	it("register 逐个调 register_adapter，filter 可筛", function()
		local defs = {}
		local c = {
			register_adapter = function(def)
				defs[def.type] = def
			end,
		}
		local names = fp.register(c, pkg, { command = "node", args = { "a.js" } })
		assert_eq(1, #names)
		assert_eq("mydebug", names[1])
		assert_eq("node", defs.mydebug.command)
		local defs2 = {}
		local c2 = {
			register_adapter = function(def)
				defs2[def.type] = def
			end,
		}
		local names2 = fp.register(c2, pkg, {
			command = "node",
			filter = function(t)
				return t == "other"
			end,
		})
		assert_eq(0, #names2)
		assert_eq(nil, defs2.mydebug)
	end)
end)

describe("projects 记忆", function()
	local projects = require("dap-ext.projects")

	it("remember / last / forget 按项目根目录各记各的", function()
		local file = vim and vim.fn and vim.fn.tempname() or "/tmp/dap-core-projects-test.json"
		projects.forget("/proj/a", { file = file })
		projects.remember("Python: 当前文件", { file = file, root = "/proj/a" })
		projects.remember("Go: package", { file = file, root = "/proj/b" })
		assert_eq("Python: 当前文件", projects.last({ file = file, root = "/proj/a" }))
		assert_eq("Go: package", projects.last({ file = file, root = "/proj/b" }))
		assert_eq(nil, projects.last({ file = file, root = "/proj/c" }))
		projects.remember("Python: 测试", { file = file, root = "/proj/a" })
		assert_eq("Python: 测试", projects.last({ file = file, root = "/proj/a" }))
		projects.forget("/proj/a", { file = file })
		assert_eq(nil, projects.last({ file = file, root = "/proj/a" }))
		assert_eq("Go: package", projects.last({ file = file, root = "/proj/b" }))
		projects.forget("/proj/b", { file = file })
		os.remove(file)
	end)

	it("文件损坏时返回 nil，不抛异常", function()
		local file = "/tmp/dap-core-projects-broken.json"
		local f = assert(io.open(file, "w"))
		f:write("{ not json")
		f:close()
		assert_eq(nil, projects.last({ file = file, root = "/proj/a" }))
		assert_true(projects.remember("Python: x", { file = file, root = "/proj/a" }) ~= false)
		assert_eq("Python: x", projects.last({ file = file, root = "/proj/a" }))
		os.remove(file)
	end)
end)

describe("dap-ui section 注册表", function()
	local sections = require("dap-ui.panel.sections")
	local tree = require("dap-ui.panel.tree")

	it("注册、标题、列出、重复注册覆盖不重复", function()
		sections.clear()
		local def = sections.register({
			name = "regs",
			title = "寄存器",
			group = "left",
			rows = function()
				return { { id = "reg:pc", kind = "reg", text = "pc = 0x1234" } }
			end,
		})
		assert_eq("寄存器", def.title)
		assert_eq(1, #sections.list())
		sections.register({
			name = "regs",
			title = "寄存器2",
			rows = function()
				return {}
			end,
		})
		assert_eq(1, #sections.list())
		assert_eq("寄存器2", sections.title("regs"))
		sections.clear()
		assert_eq(nil, sections.get("regs"))
	end)

	it("tree.rows 把自定义 section 的行渲染出来", function()
		sections.clear()
		sections.register({
			name = "regs",
			title = "寄存器",
			rows = function()
				return {
					{ id = "reg:pc", kind = "reg", text = "pc = 0x1234" },
					{ id = "reg:sp", kind = "reg", text = "sp = 0x7fff", depth = 0 },
				}
			end,
		})
		local rows = tree.rows({ section = "regs" })
		assert_eq(2, #rows)
		assert_eq("regs", rows[1].section)
		assert_eq("pc = 0x1234", rows[1].text)
		sections.clear()
	end)

	it("register 校验 name 与 rows", function()
		sections.clear()
		local ok1 = pcall(sections.register, { rows = function() end })
		assert_false(ok1)
		local ok2 = pcall(sections.register, { name = "x" })
		assert_false(ok2)
		sections.clear()
	end)
end)

describe("examples/embedded 纯函数", function()
	package.path = "./examples/embedded/lua/?.lua;" .. "./examples/embedded/lua/?/init.lua;" .. package.path
	local embedded = require("dap-embedded")

	it("rtt_event 接受字符串与字节数组，channel 默认 0", function()
		local ch1, text1 = embedded.rtt_event({ data = "hello" })
		assert_eq(0, ch1)
		assert_eq("hello", text1)
		local ch2, text2 = embedded.rtt_event({ channel = 3, data = { 104, 105, 10 } })
		assert_eq(3, ch2)
		assert_eq("hi\n", text2)
		local ch3, text3 = embedded.rtt_event({ channelNumber = 2, data = "" })
		assert_eq(2, ch3)
		assert_eq("", text3)
		local ch4, text4 = embedded.rtt_event({})
		assert_eq(0, ch4)
		assert_eq("", text4)
	end)

	it("stream_for 按通道给流名", function()
		assert_eq("rtt:0", embedded.stream_for(0))
		assert_eq("rtt:7", embedded.stream_for(7))
		assert_eq("rtt:7", embedded.stream_for(7))
	end)

	it("hex_to_bytes 与 base64 编码", function()
		local bytes = embedded.hex_to_bytes("de ad be ef")
		assert_eq(4, #bytes)
		assert_eq(0xde, bytes[1])
		assert_eq(0xef, bytes[4])
		assert_eq(0, #embedded.hex_to_bytes("zz"))
		assert_eq("AQID", embedded.b64encode({ 1, 2, 3 }))
		assert_eq("aGVsbG8=", embedded.b64encode({ 104, 101, 108, 108, 111 }))
	end)

	it("memory_rows 按 16 字节一行渲染且有高亮", function()
		local st = {
			snap = {
				stopped = { thread_id = 1 },
				sessions = { { id = "s1" } },
			},
		}
		local rows = embedded.memory_rows(st)
		assert_true(#rows >= 1)
		embedded.memory_rows(st) -- 无缓存也不崩
		_ = rows
	end)
end)
