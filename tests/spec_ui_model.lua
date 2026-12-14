-- tests/spec_ui_model.lua
-- view-model：惰性查询、展开/折叠、失效。用假 core.query 驱动，不需要 adapter。

local Model = require("dap-ui.panel.model")

local function fake_core()
	local core = { calls = {} }
	function core.query(name, args, cb)
		table.insert(core.calls, { name = name, args = args })
		if name == "stack_trace" then
			cb(nil, { { id = 10, name = "main", source = { path = "/tmp/a.py" }, line = 6 } })
		elseif name == "scopes" then
			cb(nil, { { name = "Locals", variablesReference = 100 }, { name = "Globals", variablesReference = 0 } })
		elseif name == "variables" then
			cb(nil, {
				{ name = "total", value = "3", variablesReference = 0 },
				{ name = "obj", value = "{}", variablesReference = 200 },
			})
		else
			cb({ message = "unsupported" })
		end
	end
	return core
end

local snap = {
	sessions = {
		{ id = "s1", phase = "stopped", threads = { [1] = { id = 1, name = "MainThread" } } },
	},
	breakpoints = { list = {} },
}

describe("dap-ui.panel.model", function()
	it("stopped → 线程/帧/作用域自动展开到当前帧", function()
		local m = Model.new(fake_core())
		m:sync_threads(snap)
		m:on_stopped({ thread_id = 1 })
		assert_eq(1, m.selected_thread)
		assert_eq(10, m.selected_frame)
		assert_eq(1, #m.frames)
		assert_eq(2, #m.scopes)
		local rows = m:rows(snap)
		assert_eq("thread", rows[1].kind)
		assert_eq("frame", rows[2].kind)
		assert_eq("scope", rows[3].kind)
	end)

	it("展开作用域才查变量（惰性）", function()
		local core = fake_core()
		local m = Model.new(core)
		m:sync_threads(snap)
		m:on_stopped({ thread_id = 1 })
		local before = #core.calls
		m:toggle("scope:10:Locals", 100)
		assert_true(#core.calls == before + 1, "应该发了一次 variables")
		assert_eq("variables", core.calls[#core.calls].name)
		local rows = m:rows(snap)
		local has_total = false
		for _, r in ipairs(rows) do
			if r.text == "total = 3" then
				has_total = true
			end
		end
		assert_true(has_total, "展开后应该有 total")
	end)

	it("折叠不重复查询", function()
		local core = fake_core()
		local m = Model.new(core)
		m:sync_threads(snap)
		m:on_stopped({ thread_id = 1 })
		m:toggle("scope:10:Locals", 100)
		local n = #core.calls
		m:toggle("scope:10:Locals", 100) -- 折叠
		m:toggle("scope:10:Locals", 100) -- 再展开
		assert_eq(n, #core.calls)
	end)

	it("变量引用 0 不可展开", function()
		local m = Model.new(fake_core())
		m:sync_threads(snap)
		m:on_stopped({ thread_id = 1 })
		local rows = m:rows(snap)
		assert_true(rows[3].expandable, "Locals 可展开")
		assert_false(rows[4].expandable, "Globals 的 variablesReference = 0")
	end)

	it("resume 之后树作废，但线程选择保留", function()
		local m = Model.new(fake_core())
		m:sync_threads(snap)
		m:on_stopped({ thread_id = 1 })
		m:reset({ keep_thread = true })
		assert_eq(1, m.selected_thread)
		assert_eq(nil, m.frames)
		local rows = m:rows(snap)
		assert_eq(1, #rows)
	end)

	it("查询失败不崩，显示错误行", function()
		local core = {
			query = function(name, _, cb)
				cb({ message = name .. " failed" })
			end,
		}
		local m = Model.new(core)
		m:sync_threads(snap)
		m:on_stopped({ thread_id = 1 })
		local rows = m:rows(snap)
		assert_eq("error", rows[2].kind)
		assert_eq("stack_trace failed", rows[2].text)
	end)
end)
