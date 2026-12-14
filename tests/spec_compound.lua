-- tests/spec_compound.lua
-- compound（同时启动多条配置）与 adapter 字段契约的查询意图。
-- 这里不启动进程：登记与校验都是纯状态变更。

local core = require("dap-core")

local function env()
	return {
		notify = function() end,
		schedule = function(fn)
			fn()
		end,
		set_timeout = function(fn)
			fn()
			return function() end
		end,
		now = function()
			return 0
		end,
		log = function() end,
	}
end

local function fresh()
	core.setup({ env = env() })
	return core
end

describe("compound", function()
	it("登记后能在 snapshot 里看到（按名字排序）", function()
		local c = fresh()
		local _, first_err =
			c.apply({ type = "config.add_compound", compound = { name = "b", configurations = { "x" } } })
		assert_eq(nil, first_err)
		c.apply({ type = "config.add_compound", compound = { name = "a", configurations = { "y", "z" } } })
		local list = c.snapshot().compounds
		assert_eq(2, #list)
		assert_eq("a", list[1].name)
		assert_eq(2, #list[1].configurations)
		assert_eq("b", list[2].name)
		assert_eq(false, list[2].stop_all)
	end)

	it("stopAll 两种写法都认", function()
		local c = fresh()
		c.apply({
			type = "config.add_compound",
			compound = { name = "s", configurations = { "x" }, stopAll = true },
		})
		assert_eq(true, c.snapshot().compounds[1].stop_all)
	end)

	it("没有配置成员的 compound 被拒绝", function()
		local c = fresh()
		local res, err = c.apply({ type = "config.add_compound", compound = { name = "empty" } })
		assert_eq(nil, res)
		assert_eq("invalid_compound", err.code)
		assert_eq("empty", err.detail.name)
	end)

	it("启动不存在的 compound 报 unknown_compound 并列出已知的", function()
		local c = fresh()
		c.apply({ type = "config.add_compound", compound = { name = "both", configurations = { "a" } } })
		local res, err = c.apply({ type = "session.launch_compound", name = "nope" })
		assert_eq(nil, res)
		assert_eq("unknown_compound", err.code)
		assert_eq("both", err.detail.known[1])
	end)

	it("成员配置不存在时进 failed，不抛错", function()
		local c = fresh()
		c.apply({
			type = "config.add_compound",
			compound = { name = "broken", configurations = { "missing-a", "missing-b" } },
		})
		local res, err = c.apply({ type = "session.launch_compound", name = "broken" })
		assert_eq(nil, err)
		assert_eq(0, #res.sessions)
		assert_eq(2, #res.failed)
		assert_eq("missing-a", res.failed[1].name)
		assert_eq("unknown_configuration", res.failed[1].err.code)
	end)
end)

describe("config.schema", function()
	it("返回 adapter 的字段契约", function()
		local c = fresh()
		c.register_adapter({
			type = "demo",
			command = "demo-adapter",
			schema = {
				launch = {
					type = "object",
					required = { "program" },
					properties = {
						program = { type = "string", order = 1 },
						verbose = { type = "boolean", default = false, order = 2 },
					},
				},
			},
		})
		local res, err = c.apply({ type = "config.schema", adapter_type = "demo" })
		assert_eq(nil, err)
		assert_eq("demo", res.adapter_type)
		assert_eq("launch", res.request)
		local by_key = {}
		for _, f in ipairs(res.fields) do
			by_key[f.key] = f
		end
		assert_eq("program", res.fields[1].key, "按 order 排序")
		assert_eq("text", by_key.program.kind)
		assert_eq(true, by_key.program.required)
		assert_eq("bool", by_key.verbose.kind)
		assert_eq(false, by_key.verbose.default)
	end)

	it("adapter 没有字段契约时报 unknown_schema，并列出已注册的", function()
		local c = fresh()
		c.register_adapter({ type = "demo" })
		local res, err = c.apply({ type = "config.schema", adapter_type = "nope" })
		assert_eq(nil, res)
		assert_eq("unknown_schema", err.code)
		assert_eq("nope", err.detail.type)
		assert_eq("demo", err.detail.known[1])
	end)
end)
