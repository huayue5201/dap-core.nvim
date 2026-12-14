-- tests/spec_ui_prompt.lua
-- dap-ui.prompt 的纯逻辑部分（没有浮窗、没有 vim）：布局、初始行、收集、历史。

local prompt = require("dap-ui.prompt")

local FIELDS = {
	{ key = "condition", label = "条件", kind = "text" },
	{ key = "hit_condition", label = "命中次数", kind = "text" },
	{ key = "log_message", label = "日志", kind = "text" },
}

local MULTI = {
	{
		key = "filters",
		label = "暂停的异常",
		kind = "multi",
		options = {
			{ value = "raised", label = "raised" },
			{ value = "uncaught", label = "uncaught" },
		},
	},
	{ key = "condition", label = "条件", kind = "text" },
}

describe("dap-ui.prompt layout", function()
	it("每个字段一行，行号从 1 起，text 字段标签带冒号", function()
		local rows = prompt.layout(FIELDS)
		assert_eq(#rows, 3)
		assert_eq(rows[1].line, 1)
		assert_eq(rows[1].label, "条件: ")
		assert_eq(rows[1].kind, "text")
		assert_eq(rows[3].line, 3)
		assert_eq(rows[3].field, 3)
	end)

	it("multi 字段每个选项一行，后面的字段行号被推后", function()
		local rows = prompt.layout(MULTI)
		assert_eq(#rows, 3)
		assert_eq(rows[1].kind, "option")
		assert_eq(rows[1].value, "raised")
		assert_eq(rows[3].line, 3)
		assert_eq(rows[3].kind, "text")
	end)
end)

describe("dap-ui.prompt build_lines", function()
	it("初始行来自 values，缺省为空行，bool 用 on/off", function()
		local lines = prompt.build_lines({
			{ key = "a", label = "A", kind = "text" },
			{ key = "b", label = "B", kind = "bool" },
			{ key = "c", label = "C", kind = "bool" },
		}, { a = "x > 1" })
		assert_eq(lines[1], "x > 1")
		assert_eq(lines[2], "off")
		assert_eq(#lines, 3)
	end)

	it("multi 的初始行用 ✔ / ✗ 前缀", function()
		local lines = prompt.build_lines(MULTI, { filters = { "uncaught" } })
		assert_eq(lines[1], "✗ ")
		assert_eq(lines[2], "✔ ")
		assert_eq(lines[3], "")
		local rows = prompt.layout(MULTI)
		assert_eq(rows[1].label, "raised")
	end)
end)

describe("dap-ui.prompt collect", function()
	it("把行还原成值", function()
		local lines = prompt.build_lines(FIELDS, { condition = "x > 1", hit_condition = "3" })
		local v = prompt.collect(FIELDS, lines)
		assert_eq(v.condition, "x > 1")
		assert_eq(v.hit_condition, "3")
		assert_eq(v.log_message, "")
	end)

	it("multi 只收 ✔ 的选项，bool 认 on/true/✔", function()
		local v = prompt.collect(MULTI, { "✔ raised", "✗ uncaught", " e > 0 " })
		assert_eq(#v.filters, 1)
		assert_eq(v.filters[1], "raised")
		assert_eq(v.condition, " e > 0 ")

		assert_eq(prompt.collect({ { key = "b", label = "B", kind = "bool" } }, { "true" }).b, true)
		assert_eq(prompt.collect({ { key = "b", label = "B", kind = "bool" } }, { "off" }).b, false)
	end)

	it("缺行不会报错（buffer 被外力改短）", function()
		local v = prompt.collect(FIELDS, { "only" })
		assert_eq(v.condition, "only")
		assert_eq(v.hit_condition, "")
	end)
end)

describe("dap-ui.prompt history", function()
	it("非空才记，重复置顶，超过上限丢最旧", function()
		prompt.history.condition = {}
		prompt.push_history("condition", "")
		prompt.push_history("condition", "x > 1")
		prompt.push_history("condition", "y == 2")
		prompt.push_history("condition", "x > 1")
		assert_eq(prompt.history.condition[1], "x > 1")
		assert_eq(#prompt.history.condition, 2)
		assert_eq(prompt.last_history("condition"), "x > 1")
		assert_eq(prompt.last_history("nope"), nil)

		for i = 1, prompt.HISTORY_MAX + 5 do
			prompt.push_history("log_message", "m" .. i)
		end
		assert_eq(#prompt.history.log_message, prompt.HISTORY_MAX)
	end)
end)
