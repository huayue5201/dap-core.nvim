-- dap-core/breakpoint/init.lua
-- 断点子系统的组合根：把 registry / store / sync 装在一起，并注册内置类型。
-- 外部只需要 require("dap-core").breakpoint 或通过 core.register_breakpoint_kind 扩展。

local registry_mod = require("dap-core.breakpoint.registry")
local store_mod = require("dap-core.breakpoint.store")
local sync_mod = require("dap-core.breakpoint.sync")

local M = {}

M.registry = registry_mod
M.store = store_mod
M.sync = sync_mod
M.persist = require("dap-core.breakpoint.persist")

M.types = {
	source = require("dap-core.breakpoint.types.source"),
	column = require("dap-core.breakpoint.types.column"),
	["function"] = require("dap-core.breakpoint.types.function"),
	data = require("dap-core.breakpoint.types.data"),
	instruction = require("dap-core.breakpoint.types.instruction"),
	exception = require("dap-core.breakpoint.types.exception"),
}

--- 按 order 注册内置类型
function M.register_defaults(registry)
	for _, name in ipairs({ "exception", "source", "column", "function", "data", "instruction" }) do
		registry:register(name, M.types[name])
	end
	return registry
end

---@param opts { bus:table?, env:table?, registry:table? }
function M.new(opts)
	opts = opts or {}
	local registry = opts.registry or M.register_defaults(registry_mod.new())
	local store = store_mod.new({ registry = registry, bus = opts.bus })
	local sync = sync_mod.new({
		store = store,
		registry = registry,
		bus = opts.bus,
		env = opts.env,
	})
	return { registry = registry, store = store, sync = sync, persist = M.persist }
end

return M
