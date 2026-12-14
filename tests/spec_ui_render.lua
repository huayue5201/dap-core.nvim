-- tests/spec_ui_render.lua
-- 渲染层的纯函数：不碰 nvim，所以能在 luajit 里直接快照。

local render = require("dap-ui.render")

local function bp(id, path, line, status, extra)
	local b = {
		id = id,
		kind = "source",
		enabled = true,
		status = status or "pending",
		payload = { source = { path = path }, line = line },
	}
	for k, v in pairs(extra or {}) do
		b[k] = v
	end
	return b
end

describe("dap-ui.render", function()
	it("只有位置型断点有 location", function()
		local path, line = render.bp_location(bp(1, "/tmp/a.py", 3))
		assert_eq("/tmp/a.py", path)
		assert_eq(3, line)
		assert_eq(nil, render.bp_location({ id = 2, kind = "function", payload = { name = "foo" } }))
	end)

	it("enabled=false 压过 adapter 状态", function()
		assert_eq("disabled", render.bp_status(bp(1, "/a", 1, "verified", { enabled = false })))
		assert_eq("verified", render.bp_status(bp(1, "/a", 1, "verified")))
		assert_eq("pending", render.bp_status({ id = 9, payload = {} }))
	end)

	it("同一行多个断点合成一行并计数", function()
		local rows = render.breakpoint_rows({
			bp(1, "/tmp/a.py", 7, "verified"),
			bp(2, "/tmp/a.py", 7, "pending"),
		})
		assert_eq(1, #rows)
		assert_eq(2, rows[1].count)
		assert_eq("×2", render.count_label(rows[1]))
		assert_eq("verified", rows[1].status)
		assert_eq(nil, render.count_label({ count = 1 }))
	end)

	it("同行状态取最需要注意的那个", function()
		local rows = render.breakpoint_rows({
			bp(1, "/tmp/a.py", 7, "verified"),
			bp(2, "/tmp/a.py", 7, "rejected"),
		})
		assert_eq("rejected", rows[1].status)
		assert_eq("✕", rows[1].text)
	end)

	it("禁用断点不会盖掉同行的有效断点", function()
		local rows = render.breakpoint_rows({
			bp(1, "/tmp/a.py", 7, "verified"),
			bp(2, "/tmp/a.py", 7, "verified", { enabled = false }),
		})
		assert_eq(2, rows[1].count)
		assert_eq("verified", rows[1].status)
	end)

	it("按 path、line 排序", function()
		local rows = render.breakpoint_rows({
			bp(1, "/tmp/b.py", 2),
			bp(2, "/tmp/a.py", 9),
			bp(3, "/tmp/a.py", 3),
		})
		assert_eq("/tmp/a.py", rows[1].path)
		assert_eq(3, rows[1].line)
		assert_eq(9, rows[2].line)
		assert_eq("/tmp/b.py", rows[3].path)
	end)

	it("没位置信息的断点不进 sign 表", function()
		local rows = render.breakpoint_rows({ { id = 1, kind = "data", payload = { data_id = "x" } } })
		assert_eq(0, #rows)
	end)

	it("column 取同行最小列", function()
		local rows = render.breakpoint_rows({
			bp(1, "/tmp/a.py", 4, "verified", { payload = { source = { path = "/tmp/a.py" }, line = 4, column = 9 } }),
			bp(2, "/tmp/a.py", 4, "verified", { payload = { source = { path = "/tmp/a.py" }, line = 4, column = 5 } }),
		})
		assert_eq(5, rows[1].column)
	end)

	it("stopped_row 认 frame/path 两种形状", function()
		local a = render.stopped_row({ path = "/tmp/a.py", line = 3 })
		assert_eq("/tmp/a.py", a.path)
		assert_eq("DapCoreStoppedLine", a.hl)
		local b = render.stopped_row({ source = { path = "/tmp/b.py" }, line = 1 })
		assert_eq("/tmp/b.py", b.path)
		assert_eq(nil, render.stopped_row(nil))
		assert_eq(nil, render.stopped_row({ line = 1 }))
	end)

	it("状态栏文本", function()
		assert_eq("", render.status_text(nil))
		assert_eq("▶ running", render.status_text({ sessions = { { phase = "running" } } }))
		assert_eq(
			"⏸ breakpoint",
			render.status_text({ sessions = { { phase = "stopped", stopped = { reason = "breakpoint" } } } })
		)
		assert_eq("… initializing", render.status_text({ sessions = { { phase = "initializing" } } }))
	end)
end)

describe("dap-ui.render kind 颜色", function()
	it("非 source 类型用自己的颜色，符号仍是状态", function()
		local rows = render.breakpoint_rows({
			{
				id = 1,
				kind = "column",
				enabled = true,
				status = "verified",
				payload = { source = { path = "/tmp/a.py" }, line = 7, column = 3 },
			},
		})
		assert_eq("DapCoreBreakpointKindColumn", rows[1].hl)
		assert_eq("●", rows[1].text)
		assert_eq("DapCoreBreakpointVerified", rows[1].status_hl)
	end)

	it("同行混合类型退回状态色", function()
		local rows = render.breakpoint_rows({
			bp(1, "/tmp/a.py", 7, "verified"),
			{
				id = 2,
				kind = "column",
				enabled = true,
				status = "verified",
				payload = { source = { path = "/tmp/a.py" }, line = 7, column = 3 },
			},
		})
		assert_eq("DapCoreBreakpointVerified", rows[1].hl)
		assert_eq(2, rows[1].count)
	end)
end)
