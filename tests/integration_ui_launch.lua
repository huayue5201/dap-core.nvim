-- tests/integration_ui_launch.lua
-- launch 表单 + 缺值 ${input:} 追问（表单用 stub 自动填），真实 debugpy。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_ui_launch.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
local launchjson = require("dap-ext.launchjson")
local launch = require("dap-ui.launch")
local prompt = require("dap-ui.prompt")

local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({
	"def add(a, b):",
	"    return a + b",
	"",
	"total = add(1, 2)",
	"print(total)",
}, script)

core.setup({})

core.register_adapter({
	type = "pyui",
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
				args = { type = "array", items = { type = "string" }, order = 3 },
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

-- launch.json：program 用 ${input:target}，input 没有 default
local lj = vim.fn.tempname() .. ".json"
vim.fn.writefile({
	"{",
	'  "configurations": [ {',
	'    "name": "ui demo",',
	'    "type": "pyui",',
	'    "request": "launch",',
	'    "program": "${input:target}"',
	"  } ],",
	'  "inputs": [ { "id": "target", "type": "promptString", "description": "脚本路径" } ]',
	"}",
}, lj)
local report = launchjson.load(core, lj)
check(report and report.added == 1, "加载配置")

local config
for _, c in ipairs(core.snapshot().configurations) do
	if c.name == "ui demo" then
		config = c
	end
end
check(config ~= nil, "找到配置")

-- 表单字段来自 adapter schema（不是猜的）
local fields, from_schema = launch.fields(config)
local keys = {}
for _, f in ipairs(fields) do
	keys[f.key] = f.kind
end
check(from_schema == true, "字段来自 schema")
check(keys.program == "text", "program 是文本字段", tostring(keys.program))
check(keys.stopOnEntry == "bool", "可选布尔给勾选框", tostring(keys.stopOnEntry))
check(keys.args == "list", "数组给逗号列表", tostring(keys.args))

-- 缺值 input 在 snapshot 里可见且标记 missing
local missing
for _, input in ipairs(core.inputs()) do
	if input.id == "target" then
		missing = input
	end
end
check(missing and missing.missing == true, "input 标记为 missing")

-- 直接启动：被 unresolved_input 挡住
local session, err = core.launch("ui demo")
check(session == nil and err and err.code == "unresolved_input", "缺 input 时启动被拦住", err and err.code)
check(
	err and err.detail and err.detail.input == "target",
	"错误里指明是哪个 input",
	err and err.detail and err.detail.input
)

-- 用 stub 替换表单：断言它确实是为这个 input 打开的，然后填值
local opened
prompt.open = function(opts)
	opened = opts
	check(opts.fields[1].key == "value", "表单只有一个 value 字段")
	check(opts.title == "${input:target}", "标题指明是哪个 input", opts.title)
	check(opts.fields[1].label == "脚本路径: ", "用 input 的 description 当标签", opts.fields[1].label)
	opts.on_submit({ value = script })
end

local hit = false
core.on("session.stopped", function()
	hit = true
end)

-- 第二次尝试应当自己问出来
core.apply({ type = "breakpoint.toggle_at", anchor = { path = script, line = 2 } })
local s2, err2 = launch.run("ui demo")
check(opened ~= nil, "弹出了 input 表单")
check(s2 == nil and err2 and err2.code == "unresolved_input", "第一次 run 返回 unresolved_input（异步重试）")

vim.wait(30000, function()
	return hit
end, 50)
check(hit, "追问后启动并命中断点")

-- 值已经写回：再启动不会重复问
opened = nil
local s3 = launch.run("ui demo")
check(opened == nil, "值已记住，不再追问")
check(s3 ~= nil, "第三次直接启动", s3 and s3.id)

core.apply({ type = "session.stop", reason = "terminate" })
core.apply({ type = "session.stop", reason = "terminate", session_id = s3 and s3.id })

if #failures > 0 then
	print(#failures .. " failure(s)")
	os.exit(1)
end
print("integration_ui_launch OK")
