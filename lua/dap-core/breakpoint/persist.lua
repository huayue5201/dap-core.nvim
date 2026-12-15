-- dap-core/breakpoint/persist.lua
-- 断点落盘：只存"用户意图"，不存 adapter 反馈。
--
-- 存什么由描述符的 `persist` 白名单决定 —— 这是唯一能保证"新断点类型自动可持久化"
-- 的做法。verified / adapter_id / message 都是会话内的东西，重启后必然重新协商。

local Err = require("dap-core.error")
local util = require("dap-core.util")
local json = require("dap-core.json")

local M = {}

local VERSION = 1

--- 序列化为纯数据（不含 io）
function M.dump(store, registry)
	local out = { version = VERSION, breakpoints = {} }
	for _, bp in ipairs(store:list()) do
		local d = registry:get(bp.kind)
		if d and #d.persist > 0 then
			table.insert(out.breakpoints, {
				kind = bp.kind,
				enabled = bp.enabled,
				payload = util.pick(bp.payload, d.persist),
			})
		end
	end
	return out
end

--- 从纯数据恢复。返回 (count, errors[]) —— 坏数据不阻断其余断点。
function M.load(store, registry, data)
	if type(data) ~= "table" or type(data.breakpoints) ~= "table" then
		return 0, { Err.new("invalid_persisted", "persisted breakpoints must be a table") }
	end
	local count, errors = 0, {}
	for i, item in ipairs(data.breakpoints) do
		local kind = type(item) == "table" and item.kind or nil
		if kind and registry:get(kind) then
			local bp, err = store:add(kind, item.payload or {}, { enabled = item.enabled ~= false })
			if bp then
				count = count + 1
			elseif err and err.code ~= "duplicate" then
				table.insert(errors, err)
			end
		else
			table.insert(
				errors,
				Err.new("unknown_kind", "persisted breakpoint has unknown kind", {
					index = i,
					kind = kind,
				})
			)
		end
	end
	return count, errors
end

local function ensure_parent(path)
	if not (vim and vim.fn and vim.fn.mkdir) then
		return
	end
	local dir = path:match("^(.*)/[^/]+$")
	if dir and dir ~= "" then
		pcall(vim.fn.mkdir, dir, "p")
	end
end

---@return boolean ok, table? err
function M.write(path, store, registry)
	local text, err = json.encode(M.dump(store, registry))
	if not text then
		return false, err
	end
	ensure_parent(path)
	local f, oerr = io.open(path, "w")
	if not f then
		return false, Err.new("persist_failed", "cannot write " .. tostring(path), { error = oerr })
	end
	f:write(text)
	f:close()
	return true
end

---@return integer count, table? err  （文件不存在不算错误）
function M.read(path, store, registry)
	local f = io.open(path, "r")
	if not f then
		return 0
	end
	local text = f:read("*a")
	f:close()
	local data, err = json.decode(text)
	if not data then
		return 0, err
	end
	local count, errors = M.load(store, registry, data)
	if #errors > 0 then
		return count, errors[1]
	end
	return count
end

return M
