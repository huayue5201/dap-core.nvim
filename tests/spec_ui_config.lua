-- tests/spec_ui_config.lua
-- 断点图标 / 颜色 / 行尾文本配置的纯函数部分（不碰 nvim）。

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

describe("dap-ui.render 配置", function()
	it("默认符号与优先级", function()
		render.reset()
		assert_eq("●", render.SIGN.verified.text)
		assert_eq("◐", render.SIGN.pending.text)
		assert_eq(20, render.SIGN.verified.priority)
		assert_eq("DapCoreBreakpointVerified", render.SIGN.verified.hl)
		local rows = render.breakpoint_rows({ bp(1, "/a", 1, "verified") })
		assert_eq("●", rows[1].text)
	end)

	it("configure 可改状态符号与按类型符号", function()
		render.configure({ icons = { verified = "V", pending = "P", kinds = { ["function"] = "ƒ" } } })
		local rows = render.breakpoint_rows({
			bp(1, "/a", 1, "verified"),
			bp(2, "/a", 2, "verified"),
			{ id = 3, kind = "function", enabled = true, status = "verified", payload = { name = "foo" } },
		})
		assert_eq("V", render.SIGN.verified.text)
		assert_eq("P", render.SIGN.pending.text)
		assert_eq("V", rows[1].text)
		-- function 断点没有源码位置 → 不出 sign 行，只有两条 source 行
		assert_eq(2, #rows)
		-- 带位置的非 source 类型（column）会换用类型符号
		render.configure({ icons = { kinds = { column = "▏" } } })
		local bp_col = bp(4, "/a", 3, "verified")
		bp_col.kind = "column"
		bp_col.payload.column = 2
		local r2 = render.breakpoint_rows({ bp_col })
		assert_eq("▏", r2[1].text)
		assert_eq("DapCoreBreakpointKindColumn", r2[1].hl)
	end)

	it("configure 可改高亮组名与优先级", function()
		render.reset()
		render.configure({
			kind_hl = { data = "MyDataHl" },
			priority = { pending = 77 },
		})
		assert_eq("MyDataHl", render.KIND_HL.data)
		assert_eq(77, render.SIGN.pending.priority)
		local b = bp(1, "/a", 1, "pending")
		b.kind = "data"
		local row = render.breakpoint_rows({ b })[1]
		assert_eq("MyDataHl", row.hl)
	end)

	it("行尾文本前缀 / 截断 / 计数格式可配置", function()
		render.reset()
		render.configure({
			vtext = {
				cond_prefix = "if ",
				cond_max = 4,
				count_format = "x%d",
				hit_prefix = "h:",
			},
		})
		local b = bp(1, "/a", 1, "verified")
		b.payload.condition = "abcdefgh"
		b.payload.hit_condition = "3"
		b.hit_count = 2
		assert_eq("if abc… · h:3 · x2", render.breakpoint_vtext(b))
		assert_eq("x3", render.count_label({ count = 3 }))

		render.configure({ vtext = { enabled = false } })
		assert_eq(nil, render.breakpoint_vtext(b))
		-- count_label 仍然给出数量（行合并提示不受 vtext.enabled 影响）
		assert_eq("x3", render.count_label({ count = 3 }))
	end)

	it("reset 还原默认", function()
		render.reset()
		assert_eq("●", render.SIGN.verified.text)
		assert_eq(20, render.SIGN.verified.priority)
		assert_eq(nil, next(render.KIND_SIGN))
		assert_eq("cond: ", render.VTEXT.cond_prefix)
		assert_eq(32, render.VTEXT.cond_max)
	end)
end)
