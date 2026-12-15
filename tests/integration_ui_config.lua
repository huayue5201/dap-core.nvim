-- tests/integration_ui_config.lua
-- 断点图标 / 颜色 / 断点行高亮 / 停住行高亮 / dapview 高亮 的配置生效验证。
vim.opt.rtp:append(vim.fn.getcwd())
local core = require("dap-core")
core.setup({})
local ui = require("dap-ui")
ui.setup({
	signs = {
		icons = { verified = "V", pending = "P", rejected = "R", kinds = { column = "C" } },
		priority = { verified = 33 },
		highlights = {
			verified = { fg = "#123456" },
			kind_column = "String",
			vtext = { fg = "#654321" },
			count = { link = "Number" },
			line = { bg = "#222222" },
		},
		line_highlight = { enabled = true, hl = "DapCoreBreakpointLine" },
		vtext = { cond_prefix = "if ", cond_max = 6, count_format = "x%d" },
	},
	stopped = { highlight = { bg = "#abcdef" }, priority = 250 },
	dapview = {
		layout = "dapview",
		highlights = { FileName = { fg = "#ff00ff" }, TabSelected = "#0000ff" },
	},
})

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what .. (detail and (" — " .. tostring(detail)) or ""))
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end
local function hl(name)
	return vim.api.nvim_get_hl(0, { name = name, link = false })
end
local function hl_raw(name)
	return vim.api.nvim_get_hl(0, { name = name })
end

check(
	hl("DapCoreBreakpointVerified").fg == 0x123456,
	"断点 verified 高亮颜色可配",
	hl("DapCoreBreakpointVerified").fg
)
check(hl("DapCoreBreakpointLine").bg == 0x222222, "断点行高亮颜色可配", hl("DapCoreBreakpointLine").bg)
check(hl("DapCoreStoppedLine").bg == 0xabcdef, "停住行高亮颜色可配", hl("DapCoreStoppedLine").bg)
check(hl("DapCoreBreakpointVText").fg == 0x654321, "行尾文本高亮颜色可配", hl("DapCoreBreakpointVText").fg)
local raw_count = hl_raw("DapCoreBreakpointCount")
check(raw_count.link == "Number" or raw_count.fg ~= nil, "count 高亮支持 link 写法", vim.inspect(raw_count))
local raw_kind = hl_raw("DapCoreBreakpointKindColumn")
check(raw_kind.link == "String" or raw_kind.fg ~= nil, "类型高亮支持 link 写法", vim.inspect(raw_kind))
check(hl("DapViewFileName").fg == 0xff00ff, "dapview 高亮可配 FileName", hl("DapViewFileName").fg)
check(hl("DapViewTabSelected").fg == 0x0000ff, "dapview 高亮可配 TabSelected", hl("DapViewTabSelected").fg)

local render = require("dap-ui.render")
check(render.SIGN.verified.text == "V" and render.SIGN.pending.text == "P", "图标配置传到 render")
check(render.SIGN.verified.priority == 33, "优先级配置传到 render")
check(render.KIND_SIGN.column == "C", "类型图标配置传到 render")

-- 造一个临时文件，贴 sign 并验证 extmark 细节
local path = "/tmp/dapcfg_test.lua"
vim.fn.writefile({ "local a = 1", "local b = 2", "local c = 3", "local d = 4" }, path)
local bufnr = vim.fn.bufadd(path)
vim.fn.bufload(bufnr)
local list = {
	{
		id = "bp1",
		kind = "source",
		enabled = true,
		status = "verified",
		hit_count = 5,
		payload = { source = { path = path }, line = 2, condition = "abcdefghi" },
	},
	{
		id = "bp2",
		kind = "source",
		enabled = true,
		status = "rejected",
		payload = { source = { path = path }, line = 2 },
	},
	{
		id = "bp3",
		kind = "column",
		enabled = true,
		status = "pending",
		payload = { source = { path = path }, line = 3, column = 2 },
	},
}
ui.signs.apply(list)
local ns = vim.api.nvim_create_namespace("dap-ui-signs")
local marks = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
check(#marks == 2, "同一行合并：两行断点两条 extmark", #marks)
local by_line = {}
for _, m in ipairs(marks) do
	by_line[m[2]] = m[4]
end
local l2 = by_line[1]
check(
	l2 and vim.trim(l2.sign_text or "") == "R",
	"同一行取最高优先级状态符号（自定义 R）",
	l2 and l2.sign_text
)
check(l2 and l2.sign_hl_group == "DapCoreBreakpointRejected", "同一行状态色", l2 and l2.sign_hl_group)
check(l2 and l2.line_hl_group == "DapCoreBreakpointLine", "断点行高亮已贴上", l2 and l2.line_hl_group)
local vt = l2 and l2.virt_text or {}
local vt_text = {}
for _, c in ipairs(vt) do
	vt_text[#vt_text + 1] = c[1]
end
local joined = table.concat(vt_text)
check(joined:find("x2", 1, true) ~= nil, "count_format 生效", joined)
check(joined:find("if abcde…", 1, true) ~= nil, "vtext 前缀/截断生效", joined)
local l3 = by_line[2]
check(l3 and vim.trim(l3.sign_text or "") == "C", "按类型图标生效", l3 and l3.sign_text)
check(l3 and l3.sign_hl_group == "DapCoreBreakpointKindColumn", "按类型颜色生效", l3 and l3.sign_hl_group)

-- 停住行高亮
require("dap-ui.stopped").show({ path = path, line = 4 }, {})
local sns = vim.api.nvim_create_namespace("dap-ui-stopped")
local smarks = vim.api.nvim_buf_get_extmarks(bufnr, sns, 0, -1, { details = true })
check(#smarks == 1 and smarks[1][2] == 3, "停住行 extmark 贴在第 4 行", #smarks)
check(smarks[1] and smarks[1][4].line_hl_group == "DapCoreStoppedLine", "停住行高亮组可配")

if #failures > 0 then
	print("\n" .. #failures .. " failed")
	vim.cmd("cq")
end
print("\nui config ok")
vim.cmd("qall!")
