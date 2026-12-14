-- tests/spec_ui_split.lua
-- split 排布的分组是数据，不是代码：这里只验证"哪些 section 属于哪个窗口"。

local Split = require("dap-ui.panel.split")

describe("dap-ui.panel.split", function()
	it("三个窗口覆盖 stack/watch/breakpoints/console", function()
		-- assert_eq 只比引用，表要逐项比
		assert_eq(1, #Split.GROUPS.left)
		assert_eq("stack", Split.GROUPS.left[1])
		assert_eq(2, #Split.GROUPS.right)
		assert_eq("watch", Split.GROUPS.right[1])
		assert_eq("breakpoints", Split.GROUPS.right[2])
		assert_eq(1, #Split.GROUPS.bottom)
		assert_eq("console", Split.GROUPS.bottom[1])
	end)

	it("组内切换只接受本组的 section", function()
		assert_true(Split.set_section("right", "breakpoints"))
		assert_eq("breakpoints", Split.section("right"))
		assert_false(Split.set_section("right", "console"), "console 属于底部窗口")
		assert_eq("breakpoints", Split.section("right"))
		assert_false(Split.set_section("nope", "stack"))
	end)

	it("没打开时 is_open/winid 都是空，close 是幂等的", function()
		assert_false(Split.is_open())
		assert_eq(nil, Split.winid("left"))
		assert_eq(nil, Split.bufnr("left"))
		Split.close()
		Split.close()
	end)
end)
