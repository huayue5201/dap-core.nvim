-- tests/spec_ui_console.lua
-- 输出 section 的纯函数：多行拆分 + 行摊平。

local Tree = require("dap-ui.panel.tree")

local function rows(section, console)
	return Tree.rows({ section = section, console = console })
end

describe("dap-ui.panel.tree console", function()
	it("多行输出拆成多行", function()
		local out = Tree.console_rows("a\nb\nc")
		assert_eq(3, #out)
		assert_eq("b", out[2].text)
		assert_eq("console", out[2].kind)
	end)

	it("空输出也占一行（保持 section 可见）", function()
		local out = Tree.console_rows("")
		assert_eq(1, #out)
		assert_eq("", out[1].text)
	end)

	it("保留尾随换行前的空行但不留末尾空行", function()
		local out = Tree.console_rows("x\n\n")
		assert_eq(2, #out)
		assert_eq("x", out[1].text)
		assert_eq("", out[2].text)
	end)

	it("console section 只画 console 行", function()
		local rs = rows("console", {
			{ text = "> a + b", kind = "echo" },
			{ text = "3", kind = "console" },
			{ text = "✕ boom", kind = "error" },
		})
		assert_eq(3, #rs)
		assert_eq("console", rs[2].kind)
		assert_eq("DapCoreEcho", rs[1].hl)
		assert_eq("DapCoreError", rs[3].hl)
		assert_eq(
			"> a + b",
			Tree.lines({ section = "console", console = { { text = "> a + b", kind = "echo" } } })[1].text
		)
	end)

	it("stack section 不画 console 行", function()
		local rs = rows("stack", { { text = "x" } })
		assert_eq(0, #rs)
	end)
end)
