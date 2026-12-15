-- tests/integration_ai_launch.lua
-- AI 先查 adapter 的字段契约，再用一张"手写的配置表"一步启动（不先 config.add）。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_ai_launch.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
require("dap-ext.adapters").install()
local ai = require("dap-ai").setup({})

local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({
	"def add(a, b):",
	"    return a + b",
	"",
	"print(add(1, 2))",
}, script)

core.setup({})
core.register_adapter({
	type = "pyai",
	command = "python3",
	args = { "-m", "debugpy.adapter" },
	default_request = "launch",
	schema = {
		launch = {
			type = "object",
			required = { "program" },
			properties = {
				program = { type = "string", order = 1, description = "要调试的脚本" },
				args = { type = "array", items = { type = "string" }, order = 2 },
				stopOnEntry = { type = { "boolean", "null" }, default = false, order = 3 },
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

-- 工具清单里能看到这两个新工具
local names = {}
for _, tool in ipairs(ai.tools()) do
	names[tool.name] = true
end
check(names["config.schema"] == true, "有 config.schema 工具")
check(names["session.launch_compound"] == true, "有 session.launch_compound 工具")
local launch_tool = require("dap-ai.tools").find("session_launch")
check(launch_tool ~= nil, "session_launch 工具存在")

-- 第 1 步：查字段契约
local schema, serr = ai.call("config_schema", { adapter_type = "pyai" })
check(schema ~= nil, "查到字段契约", serr and serr.message)
local by_key = {}
for _, f in ipairs(schema and schema.fields or {}) do
	by_key[f.key] = f
end
check(by_key.program ~= nil and by_key.program.required == true, "program 是必填")
check(by_key.program.kind == "text", "program 是文本字段")
check(by_key.program.hint == "要调试的脚本", "字段描述也传出来了", by_key.program.hint)
check(by_key.args ~= nil and by_key.args.kind == "list", "args 是数组字段")
check(
	by_key.stopOnEntry.default == false,
	"默认值可见（false 也要能传出来）",
	tostring(by_key.stopOnEntry.default)
)

-- 字段缺失时启动被结构化拦住（模型能据此改参数）
local bad, berr = ai.call("session_launch", { config = { name = "ai", type = "pyai", request = "launch" } })
check(bad == nil and berr and berr.code == "invalid_config", "缺必填被拦截", berr and berr.code)
check(berr and berr.detail.problems[1].key == "program", "错误定位到 program")

-- 第 2 步：一张表直接启动（不需要先 config.add）
core.apply({ type = "breakpoint.toggle_at", anchor = { path = script, line = 2 } })
local hit = false
core.on("session.stopped", function()
	hit = true
end)

local res, lerr = ai.call("session_launch", {
	config = {
		name = "ai-oneoff",
		type = "pyai",
		request = "launch",
		program = script,
		args = { "--verbose" },
	},
})
check(res ~= nil, "一步启动成功", lerr and lerr.message)
check(res and res.session_id ~= nil, "拿到 session id")
check(#core.snapshot().configurations == 0, "没有把一次性配置留在注册表里")

vim.wait(30000, function()
	return hit
end, 50)
check(hit, "命中断点")

-- 一次性的配置表也走了变量替换与 schema 默认值
check(res and res.spec.arguments.stopOnEntry == false, "schema 默认值已合并")

core.apply({ type = "session.stop", reason = "terminate", session_id = res and res.session_id })

if #failures > 0 then
	print(#failures .. " failure(s)")
	os.exit(1)
end
print("integration_ai_launch OK")
