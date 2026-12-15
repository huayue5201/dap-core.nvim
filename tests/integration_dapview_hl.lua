-- tests/integration_dapview_hl.lua
-- 验证 dap-view 高亮在 colorscheme 缺组/与 Normal 同色时的回退，以及 ColorScheme 自动重算。
local dv = require("dap-ui.dapview")

local failures = {}
local function check(ok, msg, detail)
	if not ok then
		table.insert(failures, msg .. (detail and (" (" .. tostring(detail) .. ")") or ""))
	end
end

vim.api.nvim_set_hl(0, "Normal", { fg = "#e8eef5", bg = "#141a28" })
-- 模拟 blade-runner：qf* 组为空，Identifier 与 Normal 前景同色
vim.api.nvim_set_hl(0, "qfFileName", {})
vim.api.nvim_set_hl(0, "qfLineNr", {})
vim.api.nvim_set_hl(0, "Identifier", { fg = "#e8eef5" })
vim.api.nvim_set_hl(0, "Directory", { fg = "#72e7cc" })
vim.api.nvim_set_hl(0, "Type", { fg = "#ffd088" })
vim.api.nvim_set_hl(0, "Number", { fg = "#ff5266" })
vim.api.nvim_set_hl(0, "Comment", { fg = "#606870" })

dv.setup({})
local function hl(name)
	return vim.api.nvim_get_hl(0, { name = name, link = true })
end
check(hl("DapViewFileName").link == "Directory", "FileName 回退到 Directory", vim.inspect(hl("DapViewFileName")))
check(hl("DapViewLineNumber").link == "Number", "LineNumber 回退到 Number", vim.inspect(hl("DapViewLineNumber")))
check(
	hl("DapViewWatchExpr").link == "Type",
	"Identifier 与 Normal 同色时 WatchExpr 回退到 Type",
	vim.inspect(hl("DapViewWatchExpr"))
)

-- 显式配置优先
dv.setup({ highlights = { FileName = { fg = "#ff00ff" }, TabSelected = "#0000ff" } })
check(hl("DapViewFileName").fg == 0xff00ff, "显式 FileName 生效", vim.inspect(hl("DapViewFileName")))
check(hl("DapViewTabSelected").fg == 0x0000ff, "显式 TabSelected 生效", vim.inspect(hl("DapViewTabSelected")))

-- colorscheme 变化后重算（且保留显式配置）
vim.api.nvim_set_hl(0, "DapViewFileName", {})
vim.api.nvim_set_hl(0, "DapViewThread", {})
vim.cmd("doautocmd ColorScheme")
check(
	hl("DapViewFileName").fg == 0xff00ff,
	"ColorScheme 后显式 FileName 仍生效",
	vim.inspect(hl("DapViewFileName"))
)
check(
	hl("DapViewThread").link ~= nil and hl("DapViewThread").link ~= "",
	"ColorScheme 后默认组被重新定义",
	vim.inspect(hl("DapViewThread"))
)

if #failures > 0 then
	print(#failures .. " failure(s)")
	for _, f in ipairs(failures) do
		print(" - " .. f)
	end
	os.exit(1)
end
print("integration_dapview_hl OK")
