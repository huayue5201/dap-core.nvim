-- tests/spec_ui_launch.lua
-- launch 表单的纯函数部分：字段来源（adapter schema / 退化）、值合并。

local launch = require("dap-ui.launch")

describe("dap-ui launch 字段", function()
	it("没有 schema 时退化成配置里已有的标量/布尔/数组键", function()
		local fields = launch.guess_fields({
			name = "demo",
			type = "python",
			request = "launch",
			program = "a.py",
			stopOnEntry = false,
			args = { "x", "y" },
			env = { A = "1" },
		})
		local keys = {}
		for _, f in ipairs(fields) do
			keys[f.key] = f.kind
		end
		assert_eq(nil, keys.name, "name 属于 client 语义，不该进表单")
		assert_eq(nil, keys.type)
		assert_eq(nil, keys.request)
		assert_eq(nil, keys.env, "object 字段不上表单，直接改配置")
		assert_eq("text", keys.program)
		assert_eq("bool", keys.stopOnEntry)
		assert_eq("list", keys.args)
		assert_eq("x,y", fields[1].value, "数组回填成逗号串")
	end)

	it("字段按 key 排序（顺序稳定，不随 pairs 抖动）", function()
		local fields = launch.guess_fields({ name = "d", z = 1, a = 2, m = 3 })
		assert_eq("a", fields[1].key)
		assert_eq("m", fields[2].key)
		assert_eq("z", fields[3].key)
	end)

	it("merge：逗号串 → 数组，空项丢弃", function()
		local out = launch.merge({ name = "d", args = { "old" } }, { args = "u, v ,, w " })
		assert_eq(3, #out.args)
		assert_eq("u", out.args[1])
		assert_eq("v", out.args[2])
		assert_eq("w", out.args[3])
	end)

	it("merge：空串 = 没填 = 删掉这个键", function()
		local out = launch.merge({ name = "d", program = "a.py" }, { program = "" })
		assert_eq(nil, out.program)
	end)

	it("merge：bool 认 on/true", function()
		local fields = { { key = "stopOnEntry", kind = "bool" } }
		assert_true(launch.merge({ name = "d" }, { stopOnEntry = "on" }, fields).stopOnEntry)
		assert_true(launch.merge({ name = "d" }, { stopOnEntry = "true" }, fields).stopOnEntry)
		assert_false(launch.merge({ name = "d" }, { stopOnEntry = "off" }, fields).stopOnEntry)
	end)

	it("merge：保留表单里没有的键（env / 未知字段）", function()
		local out = launch.merge(
			{ name = "d", env = { A = "1" }, custom = "keep" },
			{ program = "b.py" },
			{ { key = "program", kind = "text" } }
		)
		assert_eq("keep", out.custom)
		assert_eq("1", out.env.A)
		assert_eq("b.py", out.program)
	end)

	it("merge：不修改原配置（表单可以反复打开）", function()
		local config = { name = "d", program = "a.py" }
		launch.merge(config, { program = "b.py" })
		assert_eq("a.py", config.program)
	end)
end)
