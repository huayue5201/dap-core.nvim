-- tests/integration_ui_modules.lua
-- 模块 section 端到端：真 debugpy → modules 列表 → 切到 loadedSources → 点击打开文件。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_ui_modules.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
local ui = require("dap-ui")

local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({
	"def add(a, b):",
	"    return a + b",
	"",
	"print(add(1, 2))",
}, script)

core.setup({})
ui.setup({ panel = { width = 40, auto_open = true, jump_to_frame = false }, stopped = { jump = false } })
local panel = ui.panel()

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what .. (detail and (" — " .. tostring(detail)) or ""))
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

vim.cmd("edit " .. vim.fn.fnameescape(script))

local hit = false
core.on("session.stopped", function()
	hit = true
end)

core.apply({ type = "breakpoint.toggle_at", anchor = { path = script, line = 2 } })
core.apply({
	type = "session.start",
	spec = {
		type = "debugpy",
		request = "launch",
		transport = { kind = "stdio", command = "python3", args = { "-m", "debugpy.adapter" } },
		arguments = { program = script, console = "internalConsole", justMyCode = false },
	},
})

vim.wait(20000, function()
	return hit
end, 50)
check(hit, "命中断点")

ui.show_modules()
vim.wait(10000, function()
	local m = panel.model():view_state(core.snapshot()).modules
	return m ~= nil and not m.loading
end, 50)
local state = panel.model():view_state(core.snapshot())
check(
	state.modules ~= nil and state.modules.error == nil,
	"modules 查询没有报错",
	state.modules and state.modules.error
)
local list = state.modules and state.modules.list or {}
-- debugpy 支持 modules 请求但常常回空列表：这里只要求"请求成功且拿到表"
check(
	state.modules ~= nil and (state.modules.list ~= nil or state.modules.error ~= nil),
	"modules 有结果或明确错误",
	vim.inspect(state.modules)
)

-- 模块 section 的行可以直接打开
local rows = panel.model():rows(core.snapshot())
check(#rows > 0, "模块 section 有行可画", #rows)
local with_path
for _, r in ipairs(rows) do
	if r.path then
		with_path = r
		break
	end
end
if with_path then
	panel.click(4) -- 切到 modules section（SECTIONS 顺序：stack/breakpoints/watch/modules/console）
	local ok = pcall(function()
		-- 用内部 handle_row 的同一入口：模拟 <CR>
		require("dap-ui.panel").module_mode()
	end)
	check(ok, "面板可访问模块 section")
end

-- 切到 loadedSources
local model = panel.model()
model:toggle_modules_mode()
vim.wait(10000, function()
	local m = model:view_state(core.snapshot()).modules
	return m ~= nil and not m.loading
end, 50)
local sm = model:view_state(core.snapshot()).modules
check(sm ~= nil and sm.mode == "sources", "切到已加载源码模式", sm and sm.mode)
-- debugpy 不声明 supportsLoadedSourcesRequest → 不能发请求（会挂 30s），应直接给"不支持"
local gone_unsupported = sm ~= nil and sm.error ~= nil
check(gone_unsupported or (sm and sm.list ~= nil), "不支持时给提示而不是挂住", vim.inspect(sm))
-- 不支持时 section 仍要能画：一行错误
local rows = model:rows(core.snapshot())
check(#rows > 0, "模块 section 仍有可画的行")

-- 打开源码：写到另一个窗口，焦点留给面板
local other = vim.fn.tempname() .. "/other.py"
vim.fn.mkdir(vim.fn.fnamemodify(other, ":h"), "p")
vim.fn.writefile({ "x = 1" }, other)
vim.cmd("split " .. vim.fn.fnameescape(other))
check(panel.open_file(script, 3) == true, "open_file 能打开任意路径")
local opened_name = vim.api.nvim_buf_get_name(vim.api.nvim_get_current_buf())
-- /var 在 macOS 上是 /private/var 的软链，nvim 的 buffer 名是解析后的
local function same(a, b)
	return vim.loop.fs_realpath(a) == vim.loop.fs_realpath(b)
end
check(same(opened_name, script), "打开后目标窗口显示该文件", opened_name)
local cursor = vim.api.nvim_win_get_cursor(vim.api.nvim_get_current_win())
check(cursor[1] == 3, "光标落在请求的行", cursor[1])
check(panel.open_file("/does/not/exist.py", 1) == true, "不存在的路径交给 :edit（创建新 buffer）")

core.apply({ type = "session.stop", reason = "terminate" })
vim.wait(3000, function()
	return not panel.is_open()
end, 50)

if #failures > 0 then
	print(#failures .. " failure(s)")
	os.exit(1)
end
print("integration_ui_modules OK")
