-- tests/spec_ui_watch.lua
-- 面板"监视"section 的行渲染（纯函数，不碰 nvim API）。

local Tree = require("dap-ui.panel.tree")

describe("dap-ui 监视 section", function()
	local function rows(state)
		local st = { section = "watch" }
		for k, v in pairs(state) do
			st[k] = v
		end
		return Tree.rows(st)
	end

	it("空列表给一行提示", function()
		local r = rows({ watches = {} })
		assert_eq(1, #r)
		assert_eq("empty", r[1].kind)
		assert(r[1].text:find("a", 1, true))
	end)

	it("已求值显示 name = value", function()
		local r = rows({ watches = {
			{ id = "w1", expression = "x + 1", result = { value = "42" } },
		} })
		assert_eq("x + 1 = 42", r[1].text)
		assert_eq("watch:w1", r[1].id)
		assert_eq("w1", r[1].watch.id)
	end)

	it("label 优先于表达式；错误用 ✕", function()
		local r = rows({
			watches = {
				{ id = "w1", expression = "boom", label = "重试次数", error = "not defined" },
			},
		})
		assert_eq("重试次数 ✕ not defined", r[1].text)
		assert_eq("DapCoreError", r[1].hl)
	end)

	it("停用加 ○ 前缀，未求值只有短横线", function()
		local r = rows({
			watches = {
				{ id = "w1", expression = "a", enabled = false, result = { value = "1" } },
				{ id = "w2", expression = "b" },
			},
		})
		assert_eq("○ a", r[1].text)
		assert_eq("b —", r[2].text)
	end)

	it("其它 section 不含 watch 行", function()
		local r = Tree.rows({ section = "console", watches = { { id = "w1", expression = "x" } }, console = {} })
		for _, row in ipairs(r) do
			assert(row.kind ~= "watch")
		end
	end)
end)
