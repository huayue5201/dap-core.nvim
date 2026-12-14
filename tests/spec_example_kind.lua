-- tests/spec_example_kind.lua
-- 第三方断点类型示例（examples/assert-kind）的纯逻辑：从源码行里找 assert 表达式。

package.path = "examples/assert-kind/lua/?.lua;examples/assert-kind/lua/?/init.lua;" .. package.path

local assert_kind = require("dap-assert-kind")

describe("example assert kind: parse", function()
	it("assert 语句无括号", function()
		assert_eq("x > 0", assert_kind.parse("assert x > 0"))
		assert_eq("x > 0", assert_kind.parse("  assert x > 0  "))
	end)

	it("assert(...) 形式", function()
		assert_eq("x > 0", assert_kind.parse("assert(x > 0)"))
	end)

	it("带 message 时只取表达式", function()
		assert_eq("x > 0", assert_kind.parse('assert x > 0, "boom"'))
		assert_eq("x > 0", assert_kind.parse('assert(x > 0, "boom")'))
	end)

	it("表达式里的逗号/括号不会把 message 的切分搞错", function()
		assert_eq("f(a, b) > 0", assert_kind.parse('assert f(a, b) > 0, "boom"'))
		assert_eq("t[1] == 2", assert_kind.parse("assert t[1] == 2"))
	end)

	it("不是 assert 行就没有表达式", function()
		assert_eq(nil, assert_kind.parse("local x = 1"))
		assert_eq(nil, assert_kind.parse("assertion(x)"))
		assert_eq(nil, assert_kind.parse("assert "))
		assert_eq(nil, assert_kind.parse(nil))
	end)
end)
