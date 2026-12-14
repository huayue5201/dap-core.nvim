-- dap-core/bus.lua
-- 类型化事件总线。
-- 与 nvim-dap 的 dap.listeners 的差别：
--   1. 事件名是点分命名空间（"breakpoint.added"），不是 DAP 线协议的命令名；
--   2. 支持 "breakpoint.*" 通配订阅；
--   3. 订阅返回句柄，可精确注销（避免字符串 key 撞车）；
--   4. handler 抛错被隔离并上报，不会污染状态机。

local env = require("dap-core.env")
local Err = require("dap-core.error")

local M = {}

local Bus = {}
Bus.__index = Bus

function M.new()
	return setmetatable({ _handlers = {}, _seq = 0 }, Bus)
end

---@param name string   事件名，支持 "prefix.*"
---@param fn fun(payload:table, name:string)
---@param opts table?   { once = boolean, priority = number } 小的 priority 先执行
function Bus:on(name, fn, opts)
	opts = opts or {}
	if type(fn) ~= "function" then
		error(Err.new("invalid_handler", "handler must be a function", { event = name }), 2)
	end
	self._seq = self._seq + 1
	local entry = {
		id = self._seq,
		fn = fn,
		once = opts.once == true,
		priority = opts.priority or 50,
	}
	local list = self._handlers[name]
	if not list then
		list = {}
		self._handlers[name] = list
	end
	table.insert(list, entry)
	table.sort(list, function(a, b)
		if a.priority ~= b.priority then
			return a.priority < b.priority
		end
		return a.id < b.id
	end)
	return {
		name = name,
		id = entry.id,
		off = function()
			self:off(name, entry.id)
		end,
	}
end

function Bus:off(name, id)
	local list = self._handlers[name]
	if not list then
		return
	end
	for i = #list, 1, -1 do
		if list[i].id == id then
			table.remove(list, i)
		end
	end
	if #list == 0 then
		self._handlers[name] = nil
	end
end

function Bus:clear(name)
	if name then
		self._handlers[name] = nil
	else
		self._handlers = {}
	end
end

--- 收集匹配的 entry（精确名 + 通配），按 (priority, id) 稳定排序
function Bus:_matching(name)
	local out = {}
	local function add(list)
		for _, e in ipairs(list) do
			table.insert(out, e)
		end
	end
	local exact = self._handlers[name]
	if exact then
		add(exact)
	end
	-- 通配：注册为 "a.b.*" 的订阅匹配 "a.b.c" 及其后代
	for pattern, list in pairs(self._handlers) do
		if pattern:sub(-2) == ".*" then
			local prefix = pattern:sub(1, -2) -- 去掉 "*"，保留末尾 "."
			if #name > #prefix and name:sub(1, #prefix) == prefix then
				add(list)
			end
		end
	end
	table.sort(out, function(a, b)
		if a.priority ~= b.priority then
			return a.priority < b.priority
		end
		return a.id < b.id
	end)
	return out
end

---@return integer handled
function Bus:emit(name, payload)
	payload = payload or {}
	local matched = self:_matching(name)
	-- 深拷贝一层，允许 handler 中增删订阅
	local list = {}
	for i, e in ipairs(matched) do
		list[i] = e
	end
	local handled = 0
	for _, e in ipairs(list) do
		if e.once then
			self:off(name, e.id)
			-- 通配订阅按注册名注销
			for pattern, plist in pairs(self._handlers) do
				for _, pe in ipairs(plist) do
					if pe == e then
						self:off(pattern, e.id)
					end
				end
			end
		end
		local ok, err = pcall(e.fn, payload, name)
		if not ok then
			env.notify(string.format("dap-core: handler error on %q: %s", name, tostring(err)), 4)
		else
			handled = handled + 1
		end
	end
	return handled
end

return M
