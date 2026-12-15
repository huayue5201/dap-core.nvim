-- tests/spec_ai_context.lua
-- dap-ai 的读侧投影：纯函数，不 require nvim、不发请求。

local Context = require("dap-ai.context")

-- pattern-safe find（断言里常有 [ ] ( ) = 等魔法字符）
local function has(text, needle)
	return text:find(needle, 1, true) ~= nil
end

local function snap(opts)
	opts = opts or {}
	return {
		sessions = {
			{
				id = "s1",
				phase = opts.phase or "stopped",
				adapter = { type = "python" },
				stopped = opts.stopped,
				threads = { [1] = { id = 1, name = "MainThread" } },
			},
		},
		breakpoints = { list = opts.breakpoints or {} },
	}
end

describe("dap-ai.context session_text", function()
	it("没有会话", function()
		assert_eq("Session: none", Context.session_text({ sessions = {} }))
	end)

	it("停住时带原因和线程", function()
		local text = Context.session_text(snap({ stopped = { reason = "breakpoint", thread_id = 7 } }))
		assert_true(has(text, "python"))
		assert_true(has(text, "stopped"))
		assert_true(has(text, "breakpoint"))
		assert_true(has(text, "Thread: 7"))
	end)

	it("能力未协商会明说（模型据此知道断点状态可能不完整）", function()
		local s = snap({ phase = "running" })
		s.sessions[1].capabilities_known = false
		assert_true(Context.session_text(s):find("Capabilities: not negotiated") ~= nil)
	end)
end)

describe("dap-ai.context frames_text", function()
	local frames = {
		{ id = 1, name = "add", source = { path = "/tmp/t.py" }, line = 2, args = { a = 0, b = 0 } },
		{ id = 2, name = "main", source = { path = "/tmp/t.py" }, line = 6 },
		{ id = 3, name = "<module>", source = { path = "/tmp/t.py" }, line = 9 },
		{ id = 4, name = "deep", source = { path = "/tmp/t.py" }, line = 20 },
	}

	it("只列前 max 帧，并说明总共有多少", function()
		local text = Context.frames_text(frames, { max = 2 })
		assert_true(has(text, "4 frames"))
		assert_true(has(text, "showing 1-2"))
		assert_true(has(text, "#0 add(a=0, b=0)"))
		assert_true(has(text, "#1 main"))
		assert_false(has(text, "#2 "))
	end)

	it("位置只给文件名，不给全路径（省 token 且够用）", function()
		local text = Context.frames_text(frames, { max = 1 })
		assert_true(has(text, "t.py:2"))
		assert_false(has(text, "/tmp/t.py"))
	end)

	it("空栈返回 nil（调用方据此不插入空段）", function()
		assert_eq(nil, Context.frames_text({}, {}))
	end)
end)

describe("dap-ai.context vars_text", function()
	it("列出 name = value，可展开的标出 reference", function()
		local text = Context.vars_text("Locals", {
			{ name = "a", value = "0", variables_reference = 0 },
			{ name = "obj", value = "{...}", variables_reference = 12 },
		}, {})
		assert_true(has(text, "Locals (2 items)"))
		assert_true(has(text, "a = 0"))
		assert_true(has(text, "expandable #12"))
	end)

	it("超长值截断、超过上限时说明省略了多少", function()
		local vars = {}
		for i = 1, 30 do
			table.insert(vars, { name = "v" .. i, value = string.rep("x", 100), variables_reference = 0 })
		end
		local text = Context.vars_text("Locals", vars, { max = 3, max_value = 10 })
		assert_true(has(text, "showing 1-3"))
		assert_false(has(text, "v4 ="))
		assert_true(has(text, "…"))
	end)
end)

describe("dap-ai.context breakpoints_text", function()
	it("没有断点", function()
		assert_eq("Breakpoints: none", Context.breakpoints_text({}, {}))
	end)

	it("状态符号 + 类型 + 位置 + 条件 + id", function()
		local text = Context.breakpoints_text({
			{
				id = "b1",
				kind = "source",
				status = "verified",
				enabled = true,
				payload = { source = { path = "/tmp/t.py" }, line = 2, condition = "x > 0" },
			},
			{ id = "b2", kind = "exception", status = "pending", enabled = false, payload = { filter = "raised" } },
		}, {})
		assert_true(has(text, "Breakpoints: 2"))
		assert_true(has(text, "✓ [source] t.py:2"))
		assert_true(has(text, "condition: x > 0"))
		assert_true(has(text, "○ [exception] filter=raised"))
		assert_true(has(text, "id=b1"))
	end)

	it("超过上限说明还剩多少（提醒调用方翻页/筛选）", function()
		local list = {}
		for i = 1, 12 do
			table.insert(
				list,
				{ id = "b" .. i, kind = "source", status = "pending", payload = { source = {}, line = i } }
			)
		end
		assert_true(Context.breakpoints_text(list, { max = 5 }):find("and 7 more") ~= nil)
	end)
end)

describe("dap-ai.context join", function()
	it("丢掉空段，并在总行数超限时截断", function()
		assert_eq("a\nb", Context.join({ "a", "", false, "b" }))
		local many = {}
		for i = 1, 10 do
			many[i] = "line" .. i
		end
		local text = Context.join({ table.concat(many, "\n") }, { max_lines = 4 })
		assert_true(has(text, "line4"))
		assert_false(has(text, "line5"))
		assert_true(has(text, "truncated"))
	end)

	it("hint 明确只说只读、写要走 intent", function()
		assert_true(Context.hint():find("read-only", 1, true) ~= nil)
		assert_true(Context.hint():find("intent") ~= nil)
	end)
end)

describe("ai.context 监视段", function()
	it("没有监视时不占行数（返回 nil）", function()
		assert_eq(nil, Context.watches_text({}))
		assert_eq(nil, Context.watches_text(nil))
	end)

	it("已求值/错误/停用/未求值四种写法", function()
		local text = Context.watches_text({
			{ id = "w1", expression = "retries", result = { value = "3" } },
			{ id = "w2", expression = "boom", error = "name 'boom' is not defined" },
			{ id = "w3", expression = "flag", enabled = false },
			{ id = "w4", expression = "later" },
		})
		assert(text:find("Watches: 4", 1, true))
		assert(text:find("retries = 3", 1, true))
		assert(text:find("<error: name 'boom' is not defined>", 1, true))
		assert(text:find("flag (disabled)", 1, true))
		assert(text:find("later = <not evaluated>", 1, true))
	end)
end)

describe("dap-ai.context 分页与模板", function()
	it("offset 从中间开始列，并说清区间", function()
		local frames = {}
		for i = 1, 10 do
			table.insert(frames, { id = i, name = "f" .. i, line = i })
		end
		local text = Context.frames_text(frames, { max = 2, offset = 4 })
		assert_true(has(text, "showing 5-6"))
		assert_true(has(text, "#4 f5"))
		assert_false(has(text, "#0 f1"))
	end)

	it("变量 offset 同理", function()
		local vars = {}
		for i = 1, 10 do
			table.insert(vars, { name = "v" .. i, value = tostring(i) })
		end
		local text = Context.vars_text("Locals", vars, { max = 2, offset = 2 })
		assert_true(has(text, "showing 3-4"))
		assert_true(has(text, "v3 = 3"))
	end)

	it("模板渲染：没有现场就只给模板，未知名字返回 nil", function()
		assert_eq(nil, Context.render_prompt("nope", "x"))
		local tpl = Context.render_prompt("explain_stop", nil)
		assert_true(has(tpl, "why it stopped"))
		local full = Context.render_prompt("explain_stop", "现场：a.py:2")
		assert_true(has(full, "a.py:2"))
	end)
end)
