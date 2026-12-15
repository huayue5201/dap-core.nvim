-- UX 增强的纯函数测试：断点行尾提示、状态栏配置名、错误提示、项目断点文件名。
local render = require("dap-ui.render")

describe("dap-ui.render 断点行尾提示", function()
	it("条件/命中条件/日志消息/命中次数都显示", function()
		local s = render.breakpoint_vtext({
			enabled = true,
			payload = {
				source = { path = "/a.lua" },
				line = 3,
				condition = "a == 2",
				hit_condition = ">=3",
				log_message = "x={x}",
			},
			hit_count = 4,
		})
		assert(s:find("cond: a == 2", 1, true), s)
		assert(s:find("hit: >=3", 1, true), s)
		assert(s:find("log: x={x}", 1, true), s)
		assert(s:find("×4", 1, true), s)
	end)

	it("没有附加信息返回 nil；停用时隐藏条件但保留命中次数", function()
		assert_eq(nil, render.breakpoint_vtext({ payload = { source = { path = "/a" }, line = 1 } }))
		local s = render.breakpoint_vtext({
			enabled = false,
			payload = { condition = "a == 2" },
			hit_count = 2,
		})
		assert(s and not s:find("cond", 1, true) and s:find("×2", 1, true), s)
	end)
end)

describe("dap-ui.render 状态栏带配置名", function()
	it("session.name 会拼进状态文字", function()
		local s = render.status_text({
			sessions = { { phase = "stopped", stopped = { reason = "breakpoint" }, name = "Rust: 当前文件" } },
		})
		assert_eq("⏸ breakpoint · Rust: 当前文件", s)
	end)
end)

describe("dap-ui 错误提示", function()
	local ui = require("dap-ui")
	it("program 不存在 → 提示 cargo build / 配置", function()
		local h = ui.error_hint("'/x/target/debug/app' does not exist")
		assert(h and h:find("cargo build", 1, true), tostring(h))
	end)
	it("adapter 未安装 → 提示 checkhealth", function()
		local h = ui.error_hint("ENOENT: no such file or directory")
		assert(h and h:find("checkhealth", 1, true), tostring(h))
	end)
	it("连接失败 → 提示看 wire 日志", function()
		local h = ui.error_hint("Connection refused")
		assert(h and h:find("wire", 1, true), tostring(h))
	end)
	it("未知错误返回 nil", function()
		assert_eq(nil, ui.error_hint("some business error"))
	end)
end)

describe("dap-ext.breakpoint_state 文件名", function()
	local bs = require("dap-ext.breakpoint_state")
	it("不同项目根映射到不同文件且包含可读名", function()
		local a = bs.file_for("/Users/x/proj-a", "/tmp/bps")
		local b = bs.file_for("/Users/x/proj-b", "/tmp/bps")
		assert(a ~= b)
		assert(a:find("/tmp/bps/", 1, true), a)
		assert(a:find("Users_x_proj-a", 1, true), a)
	end)
end)

describe("dap-core.adapters keep 字段与 js-debug 参数", function()
	local Adapters = require("dap-core.adapters")
	local js = require("dap-ext.adapters.js")
	it("strip 默认剥掉 type 与 __ 字段，keep 里指定的保留", function()
		local out = Adapters.strip({ name = "x", type = "js", __pendingTargetId = "p1", __other = 1 }, js.keep)
		assert_eq("js", out.type)
		assert_eq("p1", out.__pendingTargetId)
		assert_eq(nil, out.__other)
		assert_eq(nil, out.name)
	end)
	it("js prepare 把 type 映射成 js-debug 的 pwa-* 类型", function()
		assert_eq("pwa-node", js.prepare({ type = "js", program = "/tmp/a.js" }).type)
		assert_eq("node", js.prepare({ type = "node", program = "/tmp/a.js" }).type)
		assert_eq("pwa-chrome", js.prepare({ type = "js", url = "http://x" }).type)
		assert_eq("pwa-node", js.prepare({ type = "pwa-node" }).type)
	end)
end)

describe("breakpoint.store 未绑定消息与命中升级", function()
	local Store = require("dap-core.breakpoint.store")
	local Registry = require("dap-core.breakpoint.registry")
	it("命中后把断点升级为 verified 并累加命中次数", function()
		local types = require("dap-core.breakpoint")
		local reg = types.register_defaults(Registry.new())
		local store = Store.new({ registry = reg })
		local bp = store:add("source", { source = { path = "/tmp/a.js" }, line = 3 })
		store:set_status(bp.id, "pending", "Unbound breakpoint", { session_id = "s1", adapter_id = 1 })
		store:hit({ 1 }, { session_id = "s1" })
		local got = store:get(bp.id)
		assert_eq("verified", got.status)
		assert_eq(1, got.hit_count)
		assert_eq("verified", got.sessions.s1.status)
	end)
end)

describe("codelldb adapter 描述符", function()
	it("走 spawn_tcp 且默认 console 终端、复用 cargo 解析", function()
		local def = require("dap-ext.adapters.codelldb")
		assert_eq("codelldb", def.type)
		local cfg = def.prepare({ program = "/nonexistent/x", cwd = "/tmp" })
		assert_eq("console", cfg.terminal)
		assert_eq(
			"console",
			def.prepare({ program = "/tmp", terminal = "integrated" }).terminal == "integrated" and "console" or "other"
		)
	end)
end)

describe("adapter repl_context 映射", function()
	local Session = require("dap-core.session").Session
	it("codelldb 的 repl 求值改用 watch 上下文", function()
		local captured
		local s = setmetatable({
			adapter = { repl_context = "watch" },
			request = function(_, command, args)
				captured = { command = command, args = args }
			end,
		}, { __index = Session })
		s:evaluate("cli", 7, "repl", function() end)
		assert_eq("evaluate", captured.command)
		assert_eq("watch", captured.args.context)
		assert_eq(7, captured.args.frameId)
	end)
	it("其他 adapter 保持 repl 上下文", function()
		local captured
		local s = setmetatable({
			adapter = { type = "debugpy" },
			request = function(_, _, args)
				captured = args
			end,
		}, { __index = Session })
		s:evaluate("1 + 1", nil, "repl", function() end)
		assert_eq("repl", captured.context)
	end)
end)

describe("dap-ui.util.eval_hint", function()
	local util = require("dap-ui.util")
	it("Rust 没有调试信息时给出可执行提示", function()
		assert(util.eval_hint("Expression evaluation in Rust not supported. Falling back to default language."))
		assert(util.eval_hint("<error> = no variable information is available in debug info for this compile unit"))
		assert_eq(nil, util.eval_hint("some other error"))
	end)
end)

describe("尼尔森原则相关纯函数", function()
	local dv = require("dap-ui.dapview")
	local help_mod = require("dap-ui.dapview.help")
	local ui = require("dap-ui")

	it("帮助按真实键位生成并去掉内部前缀", function()
		local lines = help_mod.format({
			{ lhs = "q", desc = "dap-view: 关闭" },
			{ lhs = "a", desc = "dap-view: 添加" },
			{ lhs = "z", desc = "" },
		}, "当前视图：监视")
		assert_eq("当前视图：监视", lines[1])
		local body = table.concat(lines, "\n")
		assert_true(body:find("添加", 1, true) ~= nil)
		assert_true(body:find("关闭", 1, true) ~= nil)
		assert_false(body:find("dap-view:", 1, true) ~= nil)
		assert_eq(3, #lines)
	end)

	it("状态文字附带进度百分比", function()
		assert_eq("Paused", dv.format_status("Paused", {}))
		assert_eq("Running · 下载 42%", dv.format_status("Running", { { title = "下载", percentage = 42.7 } }))
		assert_eq("编译", dv.format_status("", { { title = "编译" } }))
	end)

	it("错误码翻译成可执行的中文文案", function()
		local ui2 = require("dap-ui")
		assert_true(ui2.error_message({ code = "not_stopped" }):find("paused", 1, true))
		local u = ui2.error_message({ code = "unsupported", detail = { capability = "supportsGotoTargetsRequest" } })
		assert_true(u:find("supportsGotoTargetsRequest", 1, true) ~= nil)
		local c = ui2.error_message({
			code = "invalid_config",
			detail = { problems = { { field = "program", message = "required" } } },
		})
		assert_true(c:find("program", 1, true) and c:find("required", 1, true))
	end)
end)
