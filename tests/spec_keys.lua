-- tests/spec_keys.lua
-- 标准键位：动作表与 core 意图的接线（用最小 vim stub，不需要真实 nvim）。

local RealVim = _G.vim
local notified = {}
local registered = {}
_G.vim = {
	api = {
		nvim_buf_get_name = function()
			return _G.__bufname or ""
		end,
		nvim_win_get_cursor = function()
			return { _G.__line or 1, 0 }
		end,
	},
	notify = function(msg)
		table.insert(notified, msg)
	end,
	log = { levels = { WARN = 1, ERROR = 2, INFO = 3 } },
	keymap = {
		set = function(mode, lhs, rhs, opts)
			table.insert(registered, { mode = mode, lhs = lhs, rhs = rhs, desc = opts and opts.desc })
		end,
	},
	g = { mapleader = "," },
}

local keymaps = require("dap-ui.keymaps")
local core = require("dap-core")

describe("dap-ui 键位", function()
	it("默认键位都指向存在的动作", function()
		local n = 0
		for lhs, def in pairs(keymaps.defaults) do
			assert(keymaps.actions[def.action], lhs .. " -> " .. tostring(def.action))
			assert(type(def.desc) == "string" and def.desc ~= "", lhs .. " 缺 desc")
			n = n + 1
		end
		assert(n >= 8)
	end)

	it("apply 默认映射 + 自定义映射 + prefix（<leader> 已展开）", function()
		registered = {}
		local out = keymaps.apply({ mappings = { ["<F7>"] = "restart" }, prefix = "<leader>x" })
		local n = 0
		for _ in pairs(out) do
			n = n + 1
		end
		assert_eq(17, n)
		local by_lhs = {}
		for _, r in ipairs(registered) do
			by_lhs[r.lhs] = r
		end
		assert(by_lhs["<F5>"], "F5")
		assert(by_lhs["<F9>"], "F9")
		assert(by_lhs[",dR"], "运行到光标默认键位")
		assert(by_lhs["]B"], "下一个断点")
		assert(by_lhs["[B"], "上一个断点")
		assert(by_lhs[",dg"], "执行指针跳到当前行")
		assert(by_lhs[",dL"], "启动上次配置")
		assert(by_lhs[",x<F7>"], "prefix 里的 <leader> 要展开")
		assert_eq("dap: restart", by_lhs[",x<F7>"].desc)
	end)

	it("apply 只注册自定义（defaults=false）", function()
		registered = {}
		keymaps.apply({ defaults = false, mappings = { ["<F8>"] = "toggle_panel" } })
		assert_eq(1, #registered)
		assert_eq("<F8>", registered[1].lhs)
	end)

	it("未命名 buffer 不下断点，并提示", function()
		notified = {}
		core.setup()
		_G.__bufname = ""
		keymaps.actions.toggle_breakpoint()
		assert_eq(0, core.snapshot().breakpoints.count)
		assert(#notified >= 1)
		assert(notified[1]:find("file name", 1, true))
	end)

	it("命名 buffer 的当前行下断点", function()
		notified = {}
		core.setup()
		_G.__bufname = "/tmp/dap_keys_demo.py"
		_G.__line = 3
		keymaps.actions.toggle_breakpoint()
		local snap = core.snapshot()
		assert_eq(1, snap.breakpoints.count)
		assert_eq(3, snap.breakpoints.list[1].payload.line)
	end)

	it("没有会话时 step 不炸（错误被 notify 吃掉）", function()
		notified = {}
		core.setup()
		keymaps.actions.step_over()
		assert(#notified >= 1)
	end)

	it("stop 在空会话上不报未捕获错误", function()
		keymaps.actions.stop()
		keymaps.actions.restart()
		assert(true)
	end)
end)

_G.vim = RealVim
