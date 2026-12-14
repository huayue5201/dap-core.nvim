-- plugin/dap-core.lua
-- 唯一职责：让用户"装上就能用"，但不强制。
--   * 不 setup、不注册键位、不开窗口 —— 那些是用户的选择；
--   * g:dap_core_no_load = 1 时完全不碰，方便 rtp 里临时关掉；
--   * 命令名统一 DapCore*，:DapCoreUI 打开面板。
if vim.g.dap_core_no_load == 1 or vim.g.loaded_dap_core == 1 then
	return
end
vim.g.loaded_dap_core = 1

vim.api.nvim_create_user_command("DapCoreInfo", function()
	local core = require("dap-core")
	local snap = core.snapshot()
	print(
		("dap-core: %d 个会话, %d 个断点, %d 个配置, %d 个 adapter"):format(
			#snap.sessions,
			#snap.breakpoints.list,
			#snap.configurations,
			#core.adapters()
		)
	)
end, { desc = "dap-core: 打印一行状态" })
