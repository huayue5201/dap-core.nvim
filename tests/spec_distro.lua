-- tests/spec_distro.lua
-- 两个"发行版钩子"：adapter 的 prepare（在 schema 校验之前改配置）、文件类型绑定。

local core = require("dap-core")

local function env(extra)
	local base = {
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
	for k, v in pairs(extra or {}) do
		base[k] = v
	end
	return base
end

local function fresh(extra)
	core.setup({ env = env(extra) })
	return core
end

describe("adapter.prepare", function()
	it("在 schema 校验之前跑，补出来的字段也受校验", function()
		local c = fresh()
		local reg, reg_err = c.register_adapter({
			type = "preps",
			prepare = function(config)
				config.program = config.program or "/tmp/injected.py"
				return config
			end,
			schema = {
				launch = { required = { "program" }, properties = { program = { type = "string" } } },
			},
		})
		assert_eq(nil, reg_err)
		local spec, err = require("dap-core.adapters").resolve("preps", { name = "x" }, {})
		assert_eq(nil, err)
		assert_eq("/tmp/injected.py", spec.arguments.program)
	end)

	it("校验仍然生效：prepare 补的是错类型也会被拦", function()
		local c = fresh()
		local reg, reg_err = c.register_adapter({
			type = "preps",
			prepare = function(config)
				config.program = 42
				return config
			end,
			schema = { launch = { properties = { program = { type = "string" } } } },
		})
		assert_eq(nil, reg_err)
		local spec, err = require("dap-core.adapters").resolve("preps", { name = "x" }, {})
		assert_eq(nil, spec)
		assert_eq("invalid_config", err.code)
	end)

	it("抛错变成 adapter_prepare_failed", function()
		local c = fresh()
		local reg, reg_err = c.register_adapter({
			type = "preps",
			prepare = function()
				error("venv 找不到")
			end,
		})
		assert_eq(nil, reg_err)
		local spec, err = require("dap-core.adapters").resolve("preps", { name = "x" }, {})
		assert_eq(nil, spec)
		assert_eq("adapter_prepare_failed", err.code)
		assert_true(err.message:find("venv", 1, true) ~= nil, "错误信息带上原因")
	end)

	it("prepare 可以拼 transport（venv 决定用哪个解释器）", function()
		local c = fresh()
		local reg, reg_err = c.register_adapter({
			type = "preps",
			prepare = function(config)
				config.transport = { kind = "stdio", command = "/venv/bin/python", args = { "-m", "debugpy.adapter" } }
				return config
			end,
		})
		local spec = require("dap-core.adapters").resolve("preps", { name = "x" }, {})
		assert_eq("/venv/bin/python", spec.transport.command)
		assert_eq("debugpy.adapter", spec.transport.args[2])
	end)
end)

describe("filetype 绑定", function()
	local function add(c, name)
		c.apply({
			type = "config.add",
			config = { name = name, type = "demo", request = "launch", program = "a.py" },
		})
	end

	it("绑定后能按 filetype 拿到配置", function()
		local c = fresh()
		add(c, "py 调试")
		assert_eq(nil, c.default_configuration("python"), "没绑定时没有默认")
		local res, err = c.apply({ type = "config.set_filetype", filetype = "python", name = "py 调试" })
		assert_eq(nil, err)
		assert_eq("python", res.filetype)
		local config = c.default_configuration("python")
		assert_eq("py 调试", config.name)
		assert_eq("py 调试", c.snapshot().filetypes.python)
	end)

	it("省略 name 即解绑", function()
		local c = fresh()
		add(c, "py 调试")
		c.apply({ type = "config.set_filetype", filetype = "python", name = "py 调试" })
		c.apply({ type = "config.set_filetype", filetype = "python" })
		assert_eq(nil, c.default_configuration("python"))
	end)

	it("绑定到不存在的配置被拒绝", function()
		local c = fresh()
		local res, err = c.apply({ type = "config.set_filetype", filetype = "python", name = "nope" })
		assert_eq(nil, res)
		assert_eq("unknown_configuration", err.code)
		assert_eq(nil, c.snapshot().filetypes.python)
	end)

	it("默认取当前 buffer 的 filetype", function()
		local c = fresh({
			filetype = function()
				return "python"
			end,
		})
		add(c, "py 调试")
		c.apply({ type = "config.set_filetype", filetype = "python", name = "py 调试" })
		assert_eq("py 调试", c.default_configuration().name)
	end)
end)
