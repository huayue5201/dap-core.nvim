-- tests/spec_ai_tools.lua
-- 工具列表必须与 intent.TYPES 完全一致（唯一真相源），并给出可校验的参数契约。

local Tools = require("dap-ai.tools")
local intent = require("dap-core.intent")

local function names()
	local out = {}
	for _, tool in ipairs(Tools.list()) do
		out[tool.name] = true
	end
	return out
end

describe("dap-ai.tools 完整性", function()
	it("每个意图都有工具（漏一个就失败，防止 AI 看不见某能力）", function()
		local got = names()
		for _, name in ipairs(intent.TYPES) do
			assert_true(got[name], "missing tool for intent: " .. name)
		end
	end)

	it("工具不多不少：数量等于意图数量", function()
		assert_eq(#intent.TYPES, #Tools.list())
	end)

	it("每个工具都有描述（不能是空串或占位的 intent: xxx）", function()
		for _, tool in ipairs(Tools.list()) do
			assert_true(type(tool.description) == "string" and #tool.description > 0, tool.name)
			assert_true(not tool.description:find("^intent: "), "tool needs a real description: " .. tool.name)
		end
	end)

	it("has_action 的意图不是工具（它是事件，不是指令）", function()
		assert_eq(nil, names()["breakpoint.changed"])
	end)
end)

describe("dap-ai.tools 参数契约", function()
	it("必填参数从 intent.REQUIRED 派生", function()
		local tool = Tools.find("breakpoint.patch")
		assert_true(tool.params.id.required)
		assert_true(tool.params.payload.required)
		assert_false(tool.params.unset.required) -- 可选字段不带 required
	end)

	it("下划线名字也能找到（模型常常把 . 写成 _）", function()
		assert_eq("breakpoint.add_at", Tools.find("breakpoint_add_at").name)
		assert_eq(nil, Tools.find("breakpoint.nope"))
	end)

	it("未知工具的 schema 名字用下划线（OpenAI 不接受点号）", function()
		local schema = Tools.schema(Tools.find("session.restart"))
		assert_eq("session_restart", schema.name)
		assert_eq("object", schema.parameters.type)
	end)

	it("有 example 的工具，example.type 与工具名一致", function()
		for _, tool in ipairs(Tools.list()) do
			if tool.example then
				assert_eq(tool.name, tool.example.type)
			end
		end
	end)
end)

describe("dap-ai.call", function()
	it("把工具名和参数翻译成 core.apply 的意图", function()
		local real = package.loaded["dap-core"]
		local seen
		package.loaded["dap-core"] = {
			apply = function(intent)
				seen = intent
				return { ok = true }
			end,
			snapshot = function()
				return { sessions = {}, breakpoints = { list = {} } }
			end,
		}
		local ai = require("dap-ai")
		local res = ai.call("breakpoint_add_at", { anchor = { path = "a.py", line = 3 }, kind = "source" })
		package.loaded["dap-core"] = real
		assert_true(type(res) == "table" and res.ok == true)
		assert_eq("breakpoint.add_at", seen.type)
		assert_eq("source", seen.kind)
		assert_eq("a.py", seen.anchor.path)
	end)

	it("未知工具报 unknown_tool，不改 core 状态", function()
		local ai = require("dap-ai")
		local res, err = ai.call("breakpoint.teleport", {})
		assert_eq(nil, res)
		assert_eq("unknown_tool", err.code)
	end)

	it("参数不是 table 报 invalid_args", function()
		local ai = require("dap-ai")
		local _, err = ai.call("breakpoint.clear", "oops")
		assert_eq("invalid_args", err.code)
	end)

	it("schema 里没有函数值（能被 JSON 编码）", function()
		local function check(v, path)
			assert_true(type(v) ~= "function", "function leaked at " .. path)
			if type(v) == "table" then
				for k, sub in pairs(v) do
					check(sub, path .. "." .. tostring(k))
				end
			end
		end
		for _, tool in ipairs(Tools.list()) do
			check(Tools.schema(tool), tool.name)
		end
	end)
end)
