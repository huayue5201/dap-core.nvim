-- dap-core/health.lua
-- :checkhealth dap-core
local M = {}

function M.check()
	local health = vim.health
	if not health then
		return
	end
	health.start("dap-core")

	-- nvim 版本
	local ok_uv = (vim.uv or vim.loop) ~= nil
	health.info("Neovim " .. tostring(vim.version and tostring(vim.version()) or "?"))
	if ok_uv then
		health.ok("libuv 可用")
	else
		health.error("libuv 不可用（core 的传输层依赖它）")
	end

	-- 状态
	local core = require("dap-core")
	local snap = core.snapshot()
	local ctx = core._ctx and core._ctx() or nil
	if not ctx then
		health.warn("还没有调用 core.setup()")
		return
	end

	local session_count = 0
	for _ in pairs(ctx.sessions or {}) do
		session_count = session_count + 1
	end
	health.info("会话: " .. tostring(session_count) .. " 个")
	if #(ctx.configs and ctx.configs:list() or {}) == 0 then
		health.warn("没有注册任何启动配置（launch.json / config.add）")
	else
		health.info("启动配置: " .. tostring(#ctx.configs:list()))
	end

	-- 传输 kind
	local Transport = require("dap-core.transport")
	local kinds = Transport.kind_names and Transport.kind_names() or {}
	health.info("传输方式: " .. table.concat(kinds, ", "))

	-- 断点类型
	local kinds_bp = ctx.breakpoints and ctx.breakpoints.registry:kinds() or {}
	health.info("断点类型: " .. table.concat(kinds_bp, ", "))

	-- adapter
	local adapters = require("dap-core.adapters")
	local defs = adapters.list and adapters.list() or {}
	if #defs == 0 then
		health.warn("没有注册任何 adapter")
	else
		health.info("adapter: " .. tostring(#defs))
	end
	for _, name in ipairs({ "python3", "debugpy", "node", "go", "dlv", "rustc" }) do
		if vim.fn.executable(name) == 1 then
			health.ok("可执行: " .. name)
		end
	end

	-- 日志
	local log = ctx.log
	if log and log.enabled and log.enabled() then
		health.ok("线日志已开启")
	else
		health.info("线日志未开启（setup{ log = { enabled = true, wire = true } }）")
	end
end

return M
