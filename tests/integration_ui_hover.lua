-- tests/integration_ui_hover.lua
-- 行内值 + 悬停求值：真实 debugpy，停在 add() 里，Locals 的 a/b 贴到声明行，K 求值出 0。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_ui_hover.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
local ui = require("dap-ui")

local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({
	"def add(a, b):",
	"    return a + b",
	"",
	"total = 0",
	"for i in range(3):",
	"    total = add(total, i)",
	"print(total)",
}, script)

core.setup({})
ui.setup({ panel = false, stopped = { jump = false } })

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what)
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

vim.cmd("edit " .. vim.fn.fnameescape(script))
core.apply({ type = "breakpoint.toggle_at", anchor = { path = script, line = 2 } })
local hit = false
core.on("session.stopped", function()
	hit = true
end)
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

local bufnr = vim.fn.bufnr(script)
local ns = vim.api.nvim_create_namespace("dap-ui-inline")

local function inline_text()
	local out = {}
	for _, m in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })) do
		local d = m[4] or {}
		local vt = d.virt_text or {}
		local parts = {}
		for _, chunk in ipairs(vt) do
			parts[#parts + 1] = chunk[1]
		end
		out[#out + 1] = { row = m[2] + 1, text = table.concat(parts) }
	end
	table.sort(out, function(a, b)
		return a.row < b.row
	end)
	return out
end

local ok = vim.wait(5000, function()
	return #inline_text() > 0
end, 30)
check(ok, "出现行内值")
local rows = inline_text()
local blob = vim.inspect(rows)
check(#rows >= 1, "至少一行有行内值", blob)
check(blob:find("a = 0", 1, true) ~= nil, "参数 a 的值贴在声明行", blob)
check(blob:find("b = 0", 1, true) ~= nil, "参数 b 的值贴在声明行", blob)

-- 悬停求值：光标放到 return 行的 a 上
local return_line = 2
local line_text = vim.api.nvim_buf_get_lines(bufnr, return_line - 1, return_line, false)[1]
local col = line_text:find("a %+ b") - 1
vim.api.nvim_win_set_buf(0, bufnr)
vim.api.nvim_win_set_cursor(0, { return_line, col })
local floated = ui.hover()
check(floated, "hover 返回 true")

local float_lines, float_win
vim.wait(5000, function()
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		local cfg = vim.api.nvim_win_get_config(win)
		if cfg.relative and cfg.relative ~= "" then
			local fb = vim.api.nvim_win_get_buf(win)
			local lines = vim.api.nvim_buf_get_lines(fb, 0, -1, false)
			if table.concat(lines, "\n"):find("a", 1, true) ~= nil then
				float_lines = lines
				float_win = win
				return true
			end
		end
	end
	return false
end, 50)
check(float_lines ~= nil, "浮窗出现", float_lines and table.concat(float_lines, "|") or "nil")
if float_lines then
	local t = table.concat(float_lines, "\n")
	check(t:find("a", 1, true) ~= nil, "浮窗显示表达式", t)
	check(t:find("0", 1, true) ~= nil, "浮窗显示值 0", t)
end
-- 再按一次 K：焦点进入浮窗；在浮窗里 q 关闭并回到源码窗
local source_win = vim.api.nvim_get_current_win()
ui.hover()
check(vim.api.nvim_get_current_win() == float_win, "第二次 hover 把焦点移进浮窗")
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("q", true, false, true), "x", false)
check(vim.api.nvim_get_current_win() == source_win, "浮窗里 q 关闭并回到源码窗口")

-- resume 后行内值清空
core.session():continue(1)
local cleared = vim.wait(5000, function()
	return #inline_text() == 0
end, 30)
check(cleared, "resume 后行内值清空")

if #failures > 0 then
	print(#failures .. " failure(s)")
	os.exit(1)
end
print("integration_ui_hover OK")
