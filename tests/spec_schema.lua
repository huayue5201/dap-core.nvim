-- tests/spec_schema.lua
-- adapter 的 configurationAttributes：收（register）/验（validate）/取（fields）。

local Schema = require("dap-core.schema")

local function vim_like_has(list, want)
	for _, v in ipairs(list) do
		if v == want then
			return true
		end
	end
	return false
end

-- 形状与 VS Code 扩展 package.json 里的一致（这里取 debugpy 的简化版）
local attrs = {
	launch = {
		type = "object",
		required = { "program" },
		properties = {
			program = { type = "string", description = "Python 文件", order = 1 },
			args = { type = "array", items = { type = "string" }, description = "命令行参数", order = 2 },
			python = { type = "string", default = "python3", order = 3 },
			justMyCode = { type = "boolean", default = true, description = "只调试自己的代码", order = 4 },
			console = {
				type = "string",
				enum = { "internalConsole", "integratedTerminal", "externalTerminal" },
				default = "internalConsole",
				order = 5,
			},
			env = { type = "object", description = "环境变量", order = 6 },
			stopOnEntry = { type = { "boolean", "null" }, order = 7 },
		},
	},
	attach = {
		type = "object",
		properties = { processId = { type = "string", default = "${command:pickProcess}" } },
	},
}

describe("dap-core.schema 注册与取用", function()
	it("register / get / registered", function()
		assert_true(Schema.register("schemademo", attrs) ~= nil)
		assert_eq(attrs.launch, Schema.get("schemademo", "launch"))
		assert_eq(attrs.attach, Schema.get("schemademo", "attach"))
		local list = Schema.registered()
		assert_true(#list >= 1)
	end)

	it("未知 type 返回 nil（调用方据此跳过校验，不是报错）", function()
		assert_eq(nil, Schema.get("nope", "launch"))
	end)

	it("request 缺失时退回 launch", function()
		assert_eq(attrs.launch, Schema.get("schemademo", nil))
	end)

	it("非法注册报 invalid_schema", function()
		local _, err = Schema.register("", {})
		assert_eq("invalid_schema", err.code)
	end)
end)

describe("dap-core.schema.validate", function()
	local function check(config)
		return Schema.validate(attrs.launch, config)
	end

	it("必填缺失", function()
		local ok, problems = check({})
		assert_false(ok)
		assert_eq("program", problems[1].key)
		assert_eq("missing", problems[1].problem)
	end)

	it("类型不符", function()
		local ok, problems = check({ program = 3 })
		assert_false(ok)
		assert_eq("type", problems[1].problem)
		assert_eq("program", problems[1].key)
	end)

	it("数组字段给了标量", function()
		local ok, problems = check({ program = "a.py", args = "-x" })
		assert_false(ok)
		assert_eq("args", problems[1].key)
	end)

	it("枚举外取值", function()
		local ok, problems = check({ program = "a.py", console = "tmux" })
		assert_false(ok)
		assert_eq("enum", problems[1].problem)
	end)

	it("未知字段放行（DAP 说 launch 参数是 adapter 自定义的）", function()
		local ok = check({ program = "a.py", mySecretOption = { any = "thing" } })
		assert_true(ok)
	end)

	it("多类型（boolean|null）都能过", function()
		assert_true(check({ program = "a.py", stopOnEntry = false }))
		assert_true(check({ program = "a.py", stopOnEntry = nil }))
	end)

	it("多个问题按 key 排序（错误信息稳定，便于断言与展示）", function()
		local _, problems = check({ console = 1, args = 2 })
		assert_eq(3, #problems)
		assert_eq("args", problems[1].key)
		assert_eq("console", problems[2].key)
		assert_eq("program", problems[3].key)
	end)

	it("没有 schema 时不校验", function()
		assert_true(Schema.validate(nil, { anything = true }))
	end)
end)

describe("dap-core.schema.defaults / fields / from_fields", function()
	it("defaults 只取有默认值的字段", function()
		local d = Schema.defaults(attrs.launch)
		assert_eq("python3", d.python)
		assert_eq(true, d.justMyCode)
		assert_eq(nil, d.program)
		assert_eq(nil, d.env)
	end)

	it("fields 按 order 排序，去掉 object 类型字段", function()
		local fields = Schema.fields(attrs.launch, { program = "a.py" })
		local keys = {}
		for _, f in ipairs(fields) do
			table.insert(keys, f.key)
		end
		assert_eq("program", keys[1])
		assert_eq("args", keys[2])
		assert_eq("python", keys[3])
		assert_eq("justMyCode", keys[4])
		assert_eq("console", keys[5])
		assert_eq("stopOnEntry", keys[6])
		-- env 是 object，不进表单
		assert_false(vim_like_has(keys, "env"))
	end)

	it("fields 回填当前值，没值用默认值", function()
		local fields = Schema.fields(attrs.launch, { program = "${file}" })
		local by_key = {}
		for _, f in ipairs(fields) do
			by_key[f.key] = f
		end
		assert_eq("${file}", by_key.program.value)
		assert_eq("python3", by_key.python.value)
		assert_eq("option", by_key.console.kind)
		assert_eq("bool", by_key.justMyCode.kind)
		assert_eq("list", by_key.args.kind)
		assert_true(by_key.program.required)
		assert_false(by_key.python.required)
	end)

	it("数组在表单里是逗号串，from_fields 能还原", function()
		local fields = Schema.fields(attrs.launch, { program = "a.py", args = { "-x", "--y" } })
		local by_key = {}
		for _, f in ipairs(fields) do
			by_key[f.key] = f
		end
		assert_eq("-x,--y", by_key.args.value)
		local merged = Schema.from_fields(fields, { args = " -x , --y ,, " })
		assert_eq(2, #merged.args)
		assert_eq("-x", merged.args[1])
		assert_eq("--y", merged.args[2])
	end)
end)

describe("dap-core.schema.from_package", function()
	it("从 package.json 的 contributes.debuggers 抽出定义", function()
		local list = Schema.from_package({
			contributes = {
				debuggers = {
					{ type = "debugpy", label = "Python", configurationAttributes = attrs, initialConfigurations = {} },
					{ label = "no type" },
				},
			},
		})
		assert_eq(1, #list)
		assert_eq("debugpy", list[1].type)
		assert_eq(attrs, list[1].attrs)
	end)

	it("没有 contributes 时返回空表", function()
		assert_eq(0, #Schema.from_package({}))
	end)
end)
