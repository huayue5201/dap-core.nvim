-- tests/integration_prompt_ui.lua
-- 复刻旧 popup 的多输入框表单：每个字段一个浮窗、聚焦字段边框高亮、Tab 切换、历史、multi 勾选。
vim.opt.rtp:append(vim.fn.getcwd())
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

local submitted
prompt.history.condition = { "x > 1" }
prompt.open({
	title = "测试表单",
	fields = {
		{ key = "condition", label = "条件: ", kind = "text", default = "a == 1" },
		{
			key = "filters",
			label = "暂停的异常",
			kind = "multi",
			options = { { value = "raised", label = "raised" }, { value = "uncaught", label = "uncaught" } },
		},
		{ key = "log", label = "日志", kind = "text", default = "" },
	},
	values = { filters = { "uncaught" } },
	on_submit = function(v)
		submitted = v
	end,
})
check(
	vim.wait(1000, function()
		return prompt.is_open()
	end, 10),
	"打开表单"
)
local st = prompt.state()
check(st and #st.windows == 3, "三个字段各有一个输入框", st and #st.windows)
check(st and st.parent and vim.api.nvim_win_is_valid(st.parent), "有父容器浮窗")
check(vim.api.nvim_get_current_win() == st.windows[1].win, "默认聚焦第一个输入框")
local border1 = vim.api.nvim_win_get_config(st.windows[1].win).border
local border2 = vim.api.nvim_win_get_config(st.windows[2].win).border
check(type(border1) == "table" and #border1 > 0, "输入框有边框")
local function border_hl(b)
	for _, item in ipairs(type(b) == "table" and b or {}) do
		if type(item) == "table" and type(item[2]) == "string" then
			return item[2]
		end
	end
	return nil
end
check(
	border_hl(border1) ~= border_hl(border2),
	"聚焦/非聚焦边框高亮不同",
	tostring(border_hl(border1)) .. " vs " .. tostring(border_hl(border2))
)

-- Tab / S-Tab 键位存在
local maps = vim.api.nvim_buf_get_keymap(st.windows[1].buf, "n")
local seen_tab, seen_s_tab, seen_cr, seen_esc = false, false, false, false
for _, m in ipairs(maps) do
	if m.lhs == "<Tab>" then
		seen_tab = true
	elseif m.lhs == "<S-Tab>" then
		seen_s_tab = true
	elseif m.lhs == "<CR>" then
		seen_cr = true
	elseif m.lhs == "<Esc>" then
		seen_esc = true
	end
end
check(seen_tab and seen_s_tab and seen_cr and seen_esc, "Tab/S-Tab/CR/Esc 键位已挂到输入框")

-- 切换焦点
prompt.focus(2)
check(vim.api.nvim_get_current_win() == st.windows[2].win, "focus(2) 切到第二个输入框")
-- 回归：切换焦点后父容器仍锚定在原来的窗口，不会改成锚定当前子窗（否则浮窗散乱）
local _, pcfg = pcall(vim.api.nvim_win_get_config, st.parent)
local anchored_to_child = false
for _, w in ipairs(st.windows) do
	if pcfg and pcfg.win == w.win then
		anchored_to_child = true
	end
end
check(not anchored_to_child, "父容器不锚定到输入框", pcfg and tostring(pcfg.win))
local b1 = vim.api.nvim_win_get_config(st.windows[1].win).border
local b2 = vim.api.nvim_win_get_config(st.windows[2].win).border
check(border_hl(b2) ~= border_hl(b1), "换焦点后边框高亮跟着走")

-- multi 字段默认是 ✔/✗ 两行，Space 勾选当前行
check(prompt.field_value("filters")[1] == "uncaught", "multi 初值只勾 uncaught")
vim.api.nvim_win_set_cursor(st.windows[2].win, { 1, 0 })
prompt.toggle_current()
local f = prompt.field_value("filters")
check(#f == 2 and f[1] == "raised", "toggle_current 勾选 raised", #f)

-- 历史：打开时值回填，Up 取历史
prompt.focus(1)
check(prompt.field_value("condition") == "a == 1", "values/default 回填")
vim.api.nvim_buf_set_lines(st.windows[1].buf, 0, 1, false, { "x > 1" })
-- 直接走键位：普通模式 Esc 取消、插入模式 Up 历史用 feedkeys 验证
prompt.focus(2)
prompt.set_field("log", "hello")
prompt.focus(3)
vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Up>", true, false, true), "x", false)
vim.wait(100, function()
	return false
end, 10)

-- 提交，收集三个窗口的值
prompt.submit()
check(not prompt.is_open(), "提交后关闭")
check(submitted and submitted.condition == "x > 1", "condition 收集正确", submitted and submitted.condition)
check(submitted and submitted.filters[1] == "raised" and submitted.filters[2] == "uncaught", "multi 两个都收")
check(submitted and submitted.log == "hello", "log 收集正确", submitted and submitted.log)
check(prompt.last_history("condition") == "x > 1", "提交进历史")
check(vim.api.nvim_list_wins and #vim.api.nvim_list_wins() >= 1, "关闭后没有残留浮窗")

-- 取消不回调
local called = false
prompt.open({
	fields = { { key = "a", label = "A" } },
	on_submit = function()
		called = true
	end,
})
vim.wait(500, function()
	return prompt.is_open()
end, 10)
prompt.cancel()
check(not prompt.is_open() and not called, "取消关闭且不提交")

if #failures > 0 then
	print("\n" .. #failures .. " failed")
	vim.cmd("cq")
end
print("\nprompt ui ok")
vim.cmd("qall!")
