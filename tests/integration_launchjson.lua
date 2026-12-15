-- tests/integration_launchjson.lua
-- 从 .vscode/launch.json（jsonc）读配置 → 启动 → 命中断点；schema 在发请求前拦截坏配置。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_launchjson.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
require("dap-ext.adapters").install()
local adapters = require("dap-core.adapters")
local launchjson = require("dap-ext.launchjson")

local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({
	"def add(a, b):",
	"    return a + b",
	"",
	"total = add(1, 2)",
	"print(total)",
}, script)

core.setup({})

-- adapter 自带字段契约（真实生态里来自 package.json 的 contributes.debuggers）
core.register_adapter({
	type = "pyjson",
	command = "python3",
	args = { "-m", "debugpy.adapter" },
	default_request = "launch",
	schema = {
		launch = {
			type = "object",
			required = { "program" },
			properties = {
				program = { type = "string", order = 1 },
				stopOnEntry = { type = { "boolean", "null" }, default = false, order = 2 },
				console = {
					type = "string",
					enum = { "internalConsole", "integratedTerminal" },
					default = "internalConsole",
					order = 3,
				},
			},
		},
	},
})

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what)
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

-- schema：默认值被垫上
local spec, err = adapters.resolve("pyjson", { name = "x", request = "launch", program = script }, { configs = {} })
check(spec ~= nil, "schema 校验通过", err and err.message)
check(spec and spec.arguments.stopOnEntry == false, "默认值已合并进 arguments")
check(spec and spec.arguments.console == "internalConsole", "枚举默认值已合并")

-- schema：缺必填/类型错在 resolve 阶段就报
local bad, bad_err = adapters.resolve("pyjson", { name = "x", request = "launch" }, { configs = {} })
check(bad == nil and bad_err and bad_err.code == "invalid_config", "缺必填被拦截", bad_err and bad_err.code)
check(
	bad_err and bad_err.detail.problems[1].key == "program",
	"问题定位到字段",
	bad_err and bad_err.detail.problems[1].key
)

local bad2, bad2_err = adapters.resolve("pyjson", { name = "x", request = "launch", program = 1 }, { configs = {} })
check(bad2 == nil and bad2_err and bad2_err.code == "invalid_config", "类型错被拦截")

-- launch.json：注释、尾逗号、${file}、inputs 默认值
local lj = vim.fn.tempname() .. ".json"
vim.fn.writefile({
	"{",
	"  // 团队共享配置",
	'  "version": "0.2.0",',
	'  "configurations": [',
	"    {",
	'      "name": "pyjson demo",',
	'      "type": "pyjson",',
	'      "request": "launch",',
	'      "program": "${file}",',
	'      "console": "internalConsole",',
	"    },",
	"  ],",
	'  "inputs": [ { "id": "x", "type": "promptString", "default": "v" } ],',
	"}",
}, lj)

local report, lerr = launchjson.load(core, lj)
check(report ~= nil, "launch.json 已加载", lerr and lerr.message)
check(report and report.added == 1, "注册了 1 条配置", report and report.added)
check(#(core.snapshot().configurations or {}) == 1, "snapshot 里能看到配置")

vim.cmd("edit " .. vim.fn.fnameescape(script))
core.apply({ type = "breakpoint.toggle_at", anchor = { path = script, line = 2 } })

local hit = false
core.on("session.stopped", function()
	hit = true
end)
check(core.launch("pyjson demo") ~= nil, "按名字启动")
vim.wait(20000, function()
	return hit
end, 50)
check(hit, "命中断点")

core.apply({ type = "session.stop", reason = "terminate" })

if #failures > 0 then
	print(#failures .. " failure(s)")
	os.exit(1)
end
print("integration_launchjson OK")
