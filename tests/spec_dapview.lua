-- tests/spec_dapview.lua
-- dap-view 风格布局的纯函数部分（winbar 生成 / section 列表 / 配置合并）。
local dv = require("dap-ui.dapview")

local function reset_cfg()
	local cfg = dv.cfg
	cfg.winbar.sections = { "watches", "scopes", "exceptions", "breakpoints", "threads", "repl", "sessions", "console" }
	cfg.winbar.default_section = "watches"
	cfg.winbar.show_keymap_hints = true
	cfg.winbar.separators = nil
	cfg.winbar.controls = { enabled = false, position = "right" }
	cfg.winbar.show = true
	cfg.windows.size = 0.25
	cfg.windows.position = "below"
	cfg.auto_open = true
end

describe("dapview", function()
	it("section_list 默认给八个 section，带 keymap", function()
		reset_cfg()
		local list = dv.section_list()
		assert_eq(8, #list)
		assert_eq("watches", list[1].name)
		assert_eq("W", list[1].keymap)
		assert_eq("console", list[#list].name)
		assert_eq("C", list[#list].keymap)
	end)

	it("winbar 右侧显示状态文字", function()
		dv.cfg.winbar.sections = { "watches", "scopes" }
		dv.cfg.winbar.controls = { enabled = false, position = "right" }
		local s = dv.winbar_string("watches", "Paused")
		assert(s:find("Paused", 1, true), "winbar 应包含状态文字")
	end)

	it("winbar 含全部标签与键位提示，选中项用 TabSelected", function()
		reset_cfg()
		local s = dv.winbar_string("threads")
		assert_true(s:find(" Watches [W] ", 1, true) ~= nil)
		assert_true(s:find(" Threads [T] ", 1, true) ~= nil)
		assert_true(s:find(" Console [C] ", 1, true) ~= nil)
		assert_true(s:find("DapViewTabSelected", 1, true) ~= nil)
		assert_true(s:find("v:lua.require'dap-ui.dapview'._on_click", 1, true) ~= nil)
		-- 选中项前的 index 是 5（threads 排在第五）
		assert_true(s:find("%5@v:lua", 1, true) ~= nil)
	end)

	it("关掉键位提示与自定义 section 子集", function()
		reset_cfg()
		dv.cfg.winbar.show_keymap_hints = false
		dv.cfg.winbar.sections = { "breakpoints", "console" }
		local list = dv.section_list()
		assert_eq(2, #list)
		assert_eq("breakpoints", list[1].name)
		local s = dv.winbar_string("breakpoints")
		assert_true(s:find(" Watches ", 1, true) == nil)
		assert_false(s:find("[B]", 1, true) ~= nil)
		assert_true(s:find(" Breakpoints ", 1, true) ~= nil)
		assert_true(s:find(" Console ", 1, true) ~= nil)
	end)

	it("separators 与 controls 的位置", function()
		reset_cfg()
		dv.cfg.winbar.sections = { "watches", "scopes" }
		dv.cfg.winbar.separators = { "", "" }
		dv.cfg.winbar.controls.enabled = true
		dv.cfg.winbar.controls.position = "left"
		local s = dv.winbar_string("watches")
		assert_true(s:find("_on_control", 1, true) ~= nil)
		assert_true(s:find("", 1, true) ~= nil)
		-- controls 在左侧：control 出现在 %= 之前
		assert_true(s:find("_on_control", 1, true) < s:find("%=", 1, true))
	end)

	it("未注册的 section 不产生标签", function()
		reset_cfg()
		dv.cfg.winbar.sections = { "watches", "nope", "threads" }
		local list = dv.section_list()
		assert_eq(2, #list)
		local s = dv.winbar_string("watches")
		assert_true(s:find("nope", 1, true) == nil)
	end)

	it("setup 合并嵌套配置而不丢其他字段", function()
		reset_cfg()
		local model = require("dap-ui.panel.model")
		-- setup 会建 Model（纯 Lua），这里只验证配置合并结果
		local ok = pcall(function()
			dv.setup({
				dapview = {
					windows = { size = 0.3 },
					winbar = { show_keymap_hints = false },
					icons = { breakpoint = "X" },
				},
			}, require("dap-core"))
		end)
		assert_true(ok, "setup 不应报错")
		assert_eq(0.3, dv.cfg.windows.size)
		assert_eq("below", dv.cfg.windows.position)
		assert_eq(false, dv.cfg.winbar.show_keymap_hints)
		assert_eq("X", dv.cfg.icons.breakpoint)
		assert_true(type(dv.cfg.icons.pending) == "string")
		assert_true(type(model) == "table")
	end)
end)
