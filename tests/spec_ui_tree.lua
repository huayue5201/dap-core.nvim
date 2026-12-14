-- tests/spec_ui_tree.lua
-- 面板树的纯函数：怎么摊平、怎么缩进、折叠符在哪。

local Tree = require("dap-ui.panel.tree")

describe("dap-ui.panel.tree", function()
	it("标签文本", function()
		assert_eq("MainThread", Tree.label_thread({ id = 1, name = "MainThread" }))
		assert_eq("线程 3", Tree.label_thread({ id = 3 }))
		assert_eq("main.py:6", Tree.label_frame({ id = 1, name = nil, source = { path = "/tmp/main.py" }, line = 6 }))
		assert_eq("add  a.py:2", Tree.label_frame({ id = 2, name = "add", source = { path = "/tmp/a.py" }, line = 2 }))
		assert_eq("Locals", Tree.label_scope({ name = "Locals", variablesReference = 1 }))
		assert_eq("total = 3", Tree.label_variable({ name = "total", value = "3" }))
	end)

	it("没选中线程时只有线程行", function()
		local rows = Tree.rows({ threads = { { id = 1, name = "MainThread" } } })
		assert_eq(1, #rows)
		assert_eq("thread", rows[1].kind)
		assert_eq("  MainThread", Tree.prefix(rows[1]) .. rows[1].text)
	end)

	it("选中线程 → 帧，选中帧 → 作用域", function()
		local rows = Tree.rows({
			threads = { { id = 1, name = "T" } },
			selected_thread = 1,
			frames = { { id = 10, name = "main", source = { path = "/tmp/a.py" }, line = 6 } },
			selected_frame = 10,
			scopes = { { name = "Locals", variablesReference = 100 } },
		})
		assert_eq(3, #rows)
		assert_eq("frame", rows[2].kind)
		assert_eq("scope", rows[3].kind)
		assert_eq("    ▸ ", Tree.prefix(rows[3]))
		assert_eq(2, rows[3].depth)
	end)

	it("展开作用域 → 变量；可展开变量递归", function()
		local rows = Tree.rows({
			threads = { { id = 1 } },
			selected_thread = 1,
			frames = { { id = 10, name = "main", source = { path = "/a.py" }, line = 1 } },
			selected_frame = 10,
			scopes = { { name = "Locals", variablesReference = 100 } },
			expanded = { ["scope:10:Locals"] = true, ["var:100:2:obj"] = true },
			vars = {
				[100] = {
					{ name = "total", value = "3", variablesReference = 0 },
					{ name = "obj", value = "{}", variablesReference = 200 },
				},
				[200] = { { name = "x", value = "1", variablesReference = 0 } },
			},
		})
		local kinds = {}
		for _, r in ipairs(rows) do
			table.insert(kinds, r.kind .. ":" .. r.text)
		end
		assert_eq("thread:线程 1", kinds[1])
		assert_eq("frame:main  a.py:1", kinds[2])
		assert_eq("scope:Locals", kinds[3])
		assert_eq("var:total = 3", kinds[4])
		assert_eq("var:obj = {}", kinds[5])
		assert_eq("var:x = 1", kinds[6])
		assert_eq(4, rows[6].depth)
	end)

	it("变量行带着父容器引用（改变量要发给容器，不是它自己的子引用）", function()
		local rows = Tree.rows({
			threads = { { id = 1 } },
			selected_thread = 1,
			frames = { { id = 10, name = "main", source = { path = "/a.py" }, line = 1 } },
			selected_frame = 10,
			scopes = { { name = "Locals", variablesReference = 100 } },
			expanded = { ["scope:10:Locals"] = true, ["var:100:2:obj"] = true },
			vars = {
				[100] = {
					{ name = "total", value = "3", variablesReference = 0 },
					{ name = "obj", value = "{}", variablesReference = 200 },
				},
				[200] = { { name = "x", value = "1", variablesReference = 0 } },
			},
		})
		assert_eq(100, rows[4].parent_ref, "total 的容器是 100")
		assert_eq(100, rows[5].parent_ref, "obj 的容器也是 100")
		assert_eq(200, rows[6].parent_ref, "嵌套变量的容器是它父亲 200")
	end)

	it("折叠的作用域不显示变量", function()
		local rows = Tree.rows({
			threads = { { id = 1 } },
			selected_thread = 1,
			frames = { { id = 10, name = "main", source = { path = "/a.py" }, line = 1 } },
			selected_frame = 10,
			scopes = { { name = "Locals", variablesReference = 100 } },
			vars = { [100] = { { name = "total", value = "3" } } },
		})
		assert_eq(3, #rows)
		assert_false(rows[3].expanded)
	end)

	it("查询失败显示一行错误，而不是空面板", function()
		local rows = Tree.rows({
			threads = { { id = 1 } },
			selected_thread = 1,
			frames = { error = "stackTrace failed" },
		})
		assert_eq("error", rows[2].kind)
		assert_eq("stackTrace failed", rows[2].text)
	end)

	it("breakpoints section 只显示断点", function()
		local rows = Tree.rows({
			section = "breakpoints",
			threads = { { id = 1 } },
			breakpoints = {
				{
					id = 1,
					kind = "source",
					enabled = true,
					payload = { source = { path = "/a.py" }, line = 6, condition = "x > 1" },
				},
				{ id = 2, kind = "source", enabled = false, payload = { source = { path = "/a.py" }, line = 9 } },
			},
		})
		assert_eq(2, #rows)
		assert_eq("breakpoint", rows[1].kind)
		assert_eq("a.py:6  [if x > 1]", rows[1].text)
		assert_eq("DapCoreMuted", rows[2].hl)
	end)

	it("lines 带缩进和折叠符", function()
		local lines = Tree.lines({
			section = "breakpoints",
			breakpoints = { { id = 1, kind = "source", payload = { source = { path = "/a.py" }, line = 2 } } },
		})
		assert_eq("  a.py:2", lines[1].text)
	end)
end)
