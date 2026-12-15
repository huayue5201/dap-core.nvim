-- tests/integration_bp_form.lua
-- 断点编辑表单端到端（不需要 adapter）：面板的 e → 表单 → 提交 → store 里 payload 变了。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_bp_form.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
local ui = require("dap-ui")
local panel = require("dap-ui.panel")
local prompt = require("dap-ui.prompt")

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what .. (detail and (" — " .. tostring(detail)) or ""))
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

core.setup({})
ui.setup({ panel = { auto_open = false } })
vim.cmd("edit " .. vim.fn.fnameescape(vim.fn.tempname() .. ".lua"))
vim.api.nvim_buf_set_lines(0, 0, -1, false, { "local a = 1", "local b = 2" })
local path = vim.api.nvim_buf_get_name(0)

local res = core.apply({ type = "breakpoint.add_at", anchor = { path = path, line = 2 } })
local bp = res and res.breakpoint
check(bp ~= nil, "先放一个断点")

-- 表单：三个字段，值回填自现有断点
panel.edit_breakpoint(bp)
local opened = vim.wait(1000, function()
	return prompt.is_open()
end, 10)
check(opened, "edit_breakpoint 打开表单")
local st = prompt.state()
check(st and #st.fields == 3, "表单有三个字段")
check(st and st.fields[1].key == "condition", "第一个字段是 condition")
check(prompt.field_value("condition") == "", "空断点的条件行是空行")
check(#st.windows == 3, "每个字段一个输入框")
check(st.windows[1].win == vim.api.nvim_get_current_win(), "默认聚焦第一个输入框")

-- 填条件 + 命中次数后提交
prompt.set_field("condition", "a > 0")
prompt.set_field("hit_condition", "3")
prompt.submit()
check(not prompt.is_open(), "提交后表单关闭")
check(bp.payload.condition == "a > 0", "payload.condition 写进去了", bp.payload.condition)
check(bp.payload.hit_condition == "3", "payload.hit_condition 写进去了", bp.payload.hit_condition)
check(prompt.last_history("condition") == "a > 0", "条件进了历史")

-- 再打开一次：值从 store 回填
panel.edit_breakpoint(bp)
vim.wait(1000, function()
	return prompt.is_open()
end, 10)
st = prompt.state()
check(prompt.field_value("condition") == "a > 0", "第二次打开回填了条件", prompt.field_value("condition"))
check(prompt.field_value("hit_condition") == "3", "第二次打开回填了命中次数")

-- 清空后提交：条件被清掉
prompt.set_field("condition", "")
prompt.submit()
check(bp.payload.condition == nil, "清空后条件被移除", tostring(bp.payload.condition))

-- 取消：什么都不改
panel.edit_breakpoint(bp)
vim.wait(1000, function()
	return prompt.is_open()
end, 10)
st = prompt.state()
prompt.set_field("condition", "should not stick")
prompt.cancel()
check(not prompt.is_open(), "取消后表单关闭")
check(bp.payload.condition == nil, "取消没有改 store")

-- 异常断点 picker 的字段构造（纯函数）
local Tree = require("dap-ui.panel.tree")
local fields, values = Tree.exception_fields({
	{ filter = "raised", label = "Raised Exceptions", default = true },
	{ filter = "uncaught", label = "Uncaught", supports_condition = true },
}, { { kind = "exception", payload = { filter = "uncaught" } } })
check(#fields[1].options == 2, "两个 filter 选项")
check(fields[1].options[2].label:find("supports condition") ~= nil, "选项标签标出支持条件")
check(#values.filters == 1 and values.filters[1] == "uncaught", "已启用的 filter 作为初值")

-- 面板键位：断点 section 里 `e` 编辑、`x` 删除（走真实 keymap，而不是直接调函数）
if core.apply({ type = "breakpoint.toggle_at", anchor = { path = path, line = 1 } }) then
	panel.open()
	vim.wait(500, function()
		return panel.winid() ~= nil
	end, 10)
	-- 切到断点 section（winbar 的默认是 stack）
	vim.api.nvim_set_current_win(panel.winid())
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Tab>", true, false, true), "x", false)
	vim.wait(300, function()
		return panel.model().section == "breakpoints"
	end, 10)
	check(panel.model().section == "breakpoints", "Tab 切到断点 section")
	-- 断点 section 现在是"文件头 + 断点行"，光标要落在断点行上
	local bpidx
	for i, l in ipairs(vim.api.nvim_buf_get_lines(panel.bufnr(), 0, -1, false)) do
		if l:find(":1", 1, true) and not l:find("(", 1, true) then
			bpidx = i
		end
	end
	bpidx = bpidx or 2
	vim.api.nvim_win_set_cursor(panel.winid(), { bpidx, 0 })
	local before = #core.snapshot().breakpoints.list
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("e", true, false, true), "x", false)
	check(
		vim.wait(1000, function()
			return prompt.is_open()
		end, 10),
		"e 打开编辑表单"
	)
	if prompt.is_open() then
		prompt.cancel()
	end
	vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("x", true, false, true), "x", false)
	check(
		vim.wait(500, function()
			return #core.snapshot().breakpoints.list == before - 1
		end, 10),
		"x 删掉了断点",
		#core.snapshot().breakpoints.list
	)
	panel.close()
end

ui.disable()
if #failures > 0 then
	print("\n" .. #failures .. " failed")
	vim.cmd("cq")
end
print("\nbp form ok")
vim.cmd("qall!")
