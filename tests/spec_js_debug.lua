local js = require("dap-ext.js_debug")

describe("dap-ext.js_debug excluded callers", function()
	it("识别 js 适配器", function()
		assert_true(js.adapter_is_js({ type = "js" }))
		assert_true(js.adapter_is_js("pwa-node"))
		assert_false(js.adapter_is_js({ type = "delve" }))
	end)

	it("toggle 添加/删除并按 caller+target 判重，顶部帧不能排除", function()
		js._reset()
		local calls = {}
		local core = {
			apply = function(i)
				calls[#calls + 1] = i
			end,
		}
		local top = { id = 1, name = "main", line = 10, column = 1, source = { path = "/a.js" } }
		local caller = { id = 2, name = "noisy", line = 20, column = 1, source = { path = "/b.js" } }
		local session = { id = "s1", adapter = { type = "js" } }
		local action, err = js.toggle(core, { caller = top, target = top, session = session })
		assert_eq(nil, action)
		assert_eq("top_caller", err)
		action = js.toggle(core, { caller = caller, target = top, session = session, sessions = { session } })
		assert_eq("added", action)
		assert_true(js.is_excluded(caller, top))
		assert_false(js.is_excluded(caller, { name = "x", line = 1, column = 1, source = { path = "/a.js" } }))
		assert_eq(1, #calls)
		assert_eq("setExcludedCallers", calls[1].command)
		assert_eq(1, #calls[1].arguments.callers)
		assert_eq("s1", calls[1].session_id)
		action = js.toggle(core, { caller = caller, target = top, session = session, sessions = { session } })
		assert_eq("removed", action)
		assert_false(js.is_excluded(caller, top))
		assert_eq(2, #calls)
		assert_eq(0, #calls[2].arguments.callers)
	end)

	it("非 js 会话拒绝", function()
		js._reset()
		local action, err = js.toggle({ apply = function() end }, {
			caller = { line = 2, column = 1, source = { path = "/a" } },
			target = { line = 1, column = 1, source = { path = "/a" } },
			session = { id = "s", adapter = { type = "delve" } },
		})
		assert_eq(nil, action)
		assert_eq("not_js", err)
	end)
end)
