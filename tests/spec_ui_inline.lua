-- tests/spec_ui_inline.lua
-- 行内值的纯函数：摊行 + 截断 + 词边界。

local inline = require("dap-ui.inline")

local function v(name, value)
	return { name = name, value = value, variablesReference = 0 }
end

describe("dap-ui.inline", function()
	it("格式化：单行、多行折叠、超长截断", function()
		assert_eq("a = 1", inline.format_var(v("a", "1")))
		assert_eq("s = hello…", inline.format_var(v("s", "hello\nworld")))
		assert_eq("x = <unavailable>", inline.format_var(v("x", "")))
		assert_eq(nil, inline.format_var({ value = "1" }))
		local long = inline.format_var(v("y", string.rep("a", 100)))
		assert_true(#long > 12 and long:find("…", 1, true) ~= nil)
	end)

	it("词边界：跳过属性、前缀、后缀", function()
		local line = "self.total = total_count + x"
		assert_eq(6, inline.find_word(line, "total"))
		assert_eq(nil, inline.find_word(line, "tot"))
		assert_eq(1, inline.find_word(line, "self"))
		assert_eq(nil, inline.find_word(line, "count"))
		assert_eq(nil, inline.find_word("", "a"))
		assert_eq(nil, inline.find_word("abc", " d"))
	end)

	it("变量贴在第一次出现的行", function()
		local lines = {
			"def add(a, b):",
			"    return a + b",
			"",
			"total = 0",
		}
		local places = inline.placements(lines, { v("b", "2"), v("a", "1"), v("total", "0") }, {})
		assert_eq(2, #places)
		assert_eq(1, places[1].lnum)
		assert_eq(" b = 2  a = 1", places[1].text)
		assert_eq(4, places[2].lnum)
		assert_eq(" total = 0", places[2].text)
	end)

	it("范围内找不到就退回停住行；超出 max 的丢掉", function()
		local lines = { "x = 1", "y = 2" }
		local places = inline.placements(lines, { v("zz", "9") }, { fallback = 2, max = 1 })
		assert_eq(1, #places)
		assert_eq(2, places[1].lnum)
		assert_eq(" zz = 9", places[1].text)

		local many = {}
		for i = 1, 30 do
			many[i] = v("v" .. i, tostring(i))
		end
		local capped = inline.placements(lines, many, { fallback = 1, max = 3 })
		assert_eq(1, #capped)
		assert_eq(" v1 = 1  v2 = 2  v3 = 3", capped[1].text)
	end)

	it("重复变量只贴一次", function()
		local lines = { "a = 1", "a = 2" }
		local places = inline.placements(lines, { v("a", "1"), v("a", "2") }, {})
		assert_eq(1, #places)
		assert_eq(" a = 1", places[1].text)
	end)

	it("两个变量落在同一行只生成一条 extmark", function()
		local lines = { "let x = 8;", "  let sum = a + b;" }
		local places = inline.placements(lines, { v("a", "2"), v("b", "3") }, { fallback = 2 })
		assert_eq(1, #places)
		assert_eq(2, places[1].lnum)
		assert_eq(" a = 2  b = 3", places[1].text)
	end)
end)
