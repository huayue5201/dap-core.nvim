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
		health.ok("libuv available")
	else
		health.error("libuv unavailable (the core transport layer depends on it)")
	end

	-- 状态
	local core = require("dap-core")
	local snap = core.snapshot()
	local ctx = core._ctx and core._ctx() or nil
	if not ctx then
		health.warn("core.setup() has not been called yet")
		return
	end

	local session_count = 0
	for _ in pairs(ctx.sessions or {}) do
		session_count = session_count + 1
	end
	health.info("Sessions: " .. tostring(session_count))
	if #(ctx.configs and ctx.configs:list() or {}) == 0 then
		health.warn("no launch configurations registered (launch.json / config.add)")
	else
		health.info("Launch configurations: " .. tostring(#ctx.configs:list()))
	end

	-- 传输 kind
	local Transport = require("dap-core.transport")
	local kinds = Transport.kind_names and Transport.kind_names() or {}
	health.info("Transports: " .. table.concat(kinds, ", "))

	-- 断点类型
	local kinds_bp = ctx.breakpoints and ctx.breakpoints.registry:kinds() or {}
	health.info("Breakpoint kinds: " .. table.concat(kinds_bp, ", "))

	-- adapter
	local adapters = require("dap-core.adapters")
	local defs = adapters.list and adapters.list() or {}
	if #defs == 0 then
		health.warn("no adapters registered")
	else
		health.info("Adapters: " .. tostring(#defs))
	end
	for _, name in ipairs({ "python3", "debugpy", "node", "go", "dlv", "rustc" }) do
		if vim.fn.executable(name) == 1 then
			health.ok("Executables: " .. name)
		end
	end

	-- 日志
	local log = ctx.log
	if log and log.enabled and log.enabled() then
		health.ok("wire log enabled")
	else
		health.info("wire log disabled (setup{ log = { enabled = true, wire = true } })")
	end
end

return M
