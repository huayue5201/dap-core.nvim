-- dap-core/breakpoint/persist.lua
-- 断点落盘：只存"用户意图"，不存 adapter 反馈。
--
-- 存什么由描述符的 `persist` 白名单决定 —— 这是唯一能保证"新断点类型自动可持久化"
-- 的做法。verified / adapter_id / message 都是会话内的东西，重启后必然重新协商。

local Err = require("dap-core.error")
local util = require("dap-core.util")
local json = require("dap-core.json")
local anchor = require("dap-core.breakpoint.anchor")

local M = {}

local VERSION = 1

local function lines_cache(cache, path)
	if cache[path] ~= nil then
		return cache[path] or nil
	end
	local lines = anchor.read_lines(path)
	cache[path] = lines or false
	return lines
end

--- 序列化为纯数据（不含 io）：payload 只保留 persist 白名单，
--- 另附 anchor（源码锚点）供文件变动后重新定位，不进入 DAP 协议。
function M.dump(store, registry)
	local out = { version = VERSION, breakpoints = {} }
	local cache = {}
	for _, bp in ipairs(store:list()) do
		local d = registry:get(bp.kind)
		if d and #d.persist > 0 then
			local payload = util.pick(bp.payload, d.persist)
			local item = { kind = bp.kind, enabled = bp.enabled, payload = payload }
			local src = type(payload.source) == "table" and payload.source.path or nil
			if src and type(payload.line) == "number" then
				local lines = lines_cache(cache, src)
				local cap = lines and anchor.capture(lines, payload.line) or nil
				item.anchor = cap or bp.anchor
			end
			if item.anchor == nil then
				item.anchor = nil
			end
			table.insert(out.breakpoints, item)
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
	local cache = {}
	for i, item in ipairs(data.breakpoints) do
		local kind = type(item) == "table" and item.kind or nil
		if kind and registry:get(kind) then
			local payload = util.copy(item.payload or {})
			local saved_anchor = type(item.anchor) == "table" and item.anchor or nil
			local src = type(payload.source) == "table" and payload.source.path or nil
			if src and type(payload.line) == "number" and saved_anchor then
				local lines = lines_cache(cache, src)
				if lines then
					local new_line = anchor.locate(lines, payload.line, saved_anchor)
					if new_line and new_line ~= payload.line then
						payload.line = new_line
					end
					saved_anchor = anchor.capture(lines, payload.line) or saved_anchor
				end
			end
			local bp, err = store:add(kind, payload, {
				enabled = item.enabled ~= false,
				anchor = saved_anchor,
			})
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

local tmp_seq = 0

--- 原子写：先写同目录临时文件再 rename，避免多个 Neovim 实例同时写时读到半截 JSON。
---@return boolean ok, table? err
function M.write_data(path, data)
	local text, err = json.encode(data)
	if not text then
		return false, err
	end
	ensure_parent(path)
	tmp_seq = tmp_seq + 1
	local tmp = string.format("%s.tmp.%d.%d", path, os.time(), tmp_seq)
	local f, oerr = io.open(tmp, "w")
	if not f then
		return false, Err.new("persist_failed", "cannot write " .. tostring(path), { error = oerr })
	end
	local ok_write, werr = f:write(text)
	f:close()
	if not ok_write then
		pcall(os.remove, tmp)
		return false, Err.new("persist_failed", "cannot write " .. tostring(path), { error = werr })
	end
	local ok_rename, rerr = os.rename(tmp, path)
	if not ok_rename then
		pcall(os.remove, tmp)
		return false, Err.new("persist_failed", "cannot replace " .. tostring(path), { error = rerr })
	end
	return true
end

--- 读取原始持久化数据（不写入 store）。文件不存在或损坏返回 nil。
function M.read_data(path)
	local f = io.open(path, "r")
	if not f then
		return nil
	end
	local text = f:read("*a")
	f:close()
	local data, err = json.decode(text)
	if not data then
		return nil, err
	end
	return data
end

---@return boolean ok, table? err
function M.write(path, store, registry)
	return M.write_data(path, M.dump(store, registry))
end

---@return integer count, table? err  （文件不存在不算错误）
function M.read(path, store, registry)
	local data, err = M.read_data(path)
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
