-- tests/spec_ui_hover.lua
-- 悬停求值的纯函数：取词 + 结果排版。

local hover = require("dap-ui.hover")

describe("dap-ui.hover", function()
	it("取光标所在的词", function()
		local line = "    return self.total + add(x, y)"
		assert_eq("return", hover.word_at(line, 4))
		assert_eq("self.total", hover.word_at(line, line:find("total", 1, true) - 1))
		assert_eq("add", hover.word_at(line, line:find("add", 1, true) - 1))
		assert_eq("y", hover.word_at(line, #line - 1))
		assert_eq(nil, hover.word_at(line, 1)) -- 空白
		assert_eq(nil, hover.word_at("", 0))
		assert_eq(nil, hover.word_at("1 + 2", 0))
	end)

	it("光标在词尾也算命中", function()
		assert_eq("abc", hover.word_at("abc", 2))
	end)

	it("结果是表达式 + 值 + 类型", function()
		local lines = hover.lines("foo", nil, { result = "42", type = "int" })
		assert_eq("foo", lines[1])
		assert_eq("42", lines[2])
		assert_eq("type: int", lines[3])
	end)

	it("错误以 ✕ 开头且只占一行", function()
		local lines = hover.lines("foo", { message = "NameError: foo\n  more" }, nil)
		assert_eq("foo", lines[1])
		assert_eq("✕ NameError: foo…", lines[2])
	end)

	it("空值显示 unavailable，多行结果折叠", function()
		assert_eq("<unavailable>", hover.lines(nil, nil, { result = "" })[1])
		assert_eq("1 ↵ 2", hover.lines(nil, nil, { result = "1\n2" })[1])
	end)
end)
