-- dap-core/intent.lua
-- 写操作的唯一入口（P7 / 契约）。
--
-- intent 是**纯数据 + 同步**的：它只改变 core 的状态，不做网络往返。
-- 需要往返的事情（读线程、求值、取 dataId）走 core.query，异步回调。
-- 这条分界线让 AI/UI 的输入可以被完整校验、回放、单测，而不需要 mock 掉 adapter。

local Err = require("dap-core.error")

local M = {}

--- intent 的静态校验：未知 type 立即失败，未知字段不做猜测
local REQUIRED = {
	["breakpoint.add"] = { "kind" },
	["breakpoint.remove"] = { "id" },
	["breakpoint.patch"] = { "id", "payload" },
	["breakpoint.set_enabled"] = { "id", "enabled" },
	["breakpoint.toggle"] = { "id" },
	["breakpoint.clear"] = {},
	["breakpoint.import"] = { "data" },
	["session.start"] = { "spec" },
	["session.stop"] = {},
	["session.request"] = { "command" },
}

M.TYPES = (function()
	local out = {}
	for k in pairs(REQUIRED) do
		table.insert(out, k)
	end
	table.sort(out)
	return out
end)()

---@param ctx { breakpoints:table, session:table }
---@param intent table
---@return table|nil result, table|nil err
function M.apply(ctx, intent)
	if type(intent) ~= "table" or type(intent.type) ~= "string" then
		return nil, Err.new("invalid_intent", "intent.type is required")
	end
	local required = REQUIRED[intent.type]
	if not required then
		return nil, Err.new("unknown_intent", "unknown intent type: " .. intent.type, { types = M.TYPES })
	end
	for _, f in ipairs(required) do
		if intent[f] == nil then
			return nil, Err.new("invalid_intent", "missing field: " .. f, { type = intent.type })
		end
	end

	local store = ctx.breakpoints.store
	local registry = ctx.breakpoints.registry
	local sync = ctx.breakpoints.sync
	local session = ctx.session

	if intent.type == "breakpoint.add" then
		if not registry:get(intent.kind) then
			return nil, Err.new("unknown_kind", "unknown breakpoint kind: " .. tostring(intent.kind), {
				kinds = (function()
					local ks = {}
					for _, d in ipairs(registry:kinds()) do
						table.insert(ks, d.name)
					end
					return ks
				end)(),
			})
		end
		local payload = intent.payload or {}
		-- 允许扁平写法：{ type="breakpoint.add", kind="function", name="main" }
		for k, v in pairs(intent) do
			if k ~= "type" and k ~= "kind" and k ~= "payload" and k ~= "origin" and k ~= "enabled" then
				if payload[k] == nil then
					payload[k] = v
				end
			end
		end
		local bp, err = store:add(intent.kind, payload, {
			origin = intent.origin,
			enabled = intent.enabled,
		})
		if not bp then
			return nil, err
		end
		return { breakpoint = bp, duplicate = err ~= nil }

	elseif intent.type == "breakpoint.remove" then
		local bp = store:remove(intent.id)
		if not bp then
			return nil, Err.new("unknown_breakpoint", "no breakpoint with id " .. tostring(intent.id))
		end
		return { breakpoint = bp }

	elseif intent.type == "breakpoint.patch" then
		local bp, err = store:patch(intent.id, intent.payload)
		if not bp then
			return nil, err
		end
		return { breakpoint = bp }

	elseif intent.type == "breakpoint.set_enabled" then
		local bp, err = store:set_enabled(intent.id, intent.enabled == true)
		if not bp then
			return nil, err
		end
		return { breakpoint = bp }

	elseif intent.type == "breakpoint.toggle" then
		local bp = store:get(intent.id)
		if not bp then
			return nil, Err.new("unknown_breakpoint", "no breakpoint with id " .. tostring(intent.id))
		end
		local updated, err = store:set_enabled(intent.id, not bp.enabled)
		if not updated then
			return nil, err
		end
		return { breakpoint = updated }

	elseif intent.type == "breakpoint.clear" then
		local removed = store:clear(intent.kind)
		return { removed = removed }

	elseif intent.type == "breakpoint.import" then
		local res, err = store:import(intent.data)
		if not res then
			return nil, err
		end
		sync:invalidate()
		return res

	elseif intent.type == "session.start" then
		local ok, err = session:start(intent.spec)
		if not ok then
			return nil, err
		end
		return { phase = session:phase() }

	elseif intent.type == "session.stop" then
		session:stop(intent.reason)
		return { phase = session:phase() }

	elseif intent.type == "session.request" then
		-- 透传任意 DAP 请求；回调通过 bus 的 session.response.<command> 事件外发
		local seq, err = session:request(intent.command, intent.arguments or {}, function(e, body)
			session.bus:emit("session.response", {
				command = intent.command,
				err = e,
				body = body,
				correlation = intent.correlation,
			})
		end)
		if not seq then
			return nil, err
		end
		return { seq = seq }
	end

	return nil, Err.new("unknown_intent", "unhandled intent: " .. intent.type)
end

return M
