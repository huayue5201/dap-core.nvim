-- tests/integration_distro.lua
-- 发行版助手（examples/pytools）：venv 探测走 prepare、文件类型绑定 → 一条命令调试当前文件。
--   nvim --headless -u NONE --cmd 'set rtp+=.,examples/pytools' -l tests/integration_distro.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
local pytools = require("dap-pytools")

local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({
	"def add(a, b):",
	"    return a + b",
	"",
	"print(add(1, 2))",
}, script)

core.setup({})
local info = pytools.setup({ python = "python3", launch_json = false })

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what)
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

check(info.python == "python3", "解释器来自显式参数", info.python)
check(info.configuration == "Python: Current File", "默认配置已注册", info.configuration)

-- adapter 用 prepare 拼 transport（没有 command 字段）
local def = require("dap-core.adapters").get("python")
check(def ~= nil and def.command == nil, "adapter 只靠 prepare 提供 transport")
local spec, serr = require("dap-core.adapters").resolve(
	"python",
	{ name = "x", request = "launch", program = script },
	{ workspace_folder = vim.fn.getcwd(), file = script, inputs = {} }
)
check(spec ~= nil, "resolve 成功（prepare 已跑）", serr and serr.message)
check(
	spec and spec.transport.command == "python3",
	"transport 用上了探测到的解释器",
	spec and spec.transport.command
)
check(spec and #spec.transport.args == 2, "transport 参数是 -m debugpy.adapter")

-- 文件类型绑定
vim.cmd("edit " .. vim.fn.fnameescape(script))
vim.bo.filetype = "python"
local default = core.default_configuration("python")
check(default ~= nil, "filetype 有默认配置")
check(default and default.name == "Python: Current File", "默认配置名字正确", default and default.name)
check(core.default_configuration().name == "Python: Current File", "无参时取当前 buffer 的 filetype")

-- 一条命令：启动当前文件
core.apply({ type = "breakpoint.toggle_at", anchor = { path = script, line = 2 } })
local hit = false
core.on("session.stopped", function()
	hit = true
end)

local started = require("dap-ui.launch").launch_default()
check(started ~= nil, "launch_default 起来了", type(started))
vim.wait(30000, function()
	return hit
end, 50)
check(hit, "命中断点")

-- 变量替换：${file} → 当前 buffer
local view = core.snapshot().sessions[1]
check(view and view.adapter.type == "python", "会话用的是 python adapter")
check(view.phase ~= "detached", "会话还活着")

core.apply({ type = "session.stop", reason = "terminate", session_id = view and view.id })

if #failures > 0 then
	print(#failures .. " failure(s)")
	os.exit(1)
end
print("integration_distro OK")
