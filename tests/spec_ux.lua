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
