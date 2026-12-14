-- dap-ui/panel/sections.lua
-- 面板 section 注册表（扩展点）。
--
-- panel/init.lua 与 panel/split.lua 仍然自己负责"内置 section"的渲染，
-- 这里只登记第三方塞进来的 section：名字、标题、放在哪一组、行怎么生成、
-- 选中一行做什么。面板只认这张表，不认具体是谁注册的。
--
-- 契约：
--   rows(st, snap) -> { { id, kind, text, hl?, depth?, ... } }  纯函数，别碰窗口
--   on_select(row, ctx)                                          ctx = { core, model, panel }
--   keys = { lhs = function(row) ... end }                       可选，缓冲区局部键位
local M = {}

local list = {}
local by_name = {}

--- 注册或替换一个 section。
---@param def { name:string, title:string?, group:"left"|"right"|"bottom"?, rows:fun(st:table, snap:table):table[], on_select:fun(row:table, ctx:table)?, keys:table? }
function M.register(def)
	if type(def) ~= "table" or type(def.name) ~= "string" or def.name == "" then
		error("dap-ui: section needs a name", 2)
	end
	if type(def.rows) ~= "function" then
		error("dap-ui: section " .. def.name .. " needs a rows function", 2)
	end
	local item = {
		name = def.name,
		title = def.title or def.name,
		group = def.group or "right",
		rows = def.rows,
		on_select = def.on_select,
		keys = def.keys,
	}
	if not by_name[item.name] then
		list[#list + 1] = item.name
	end
	by_name[item.name] = item
	return item
end

function M.get(name)
	return by_name[name]
end

function M.list()
	local out = {}
	for _, name in ipairs(list) do
		out[#out + 1] = by_name[name]
	end
	return out
end

function M.title(name)
	local def = by_name[name]
	return def and def.title or nil
end

--- 测试用：清空注册表。
function M.clear()
	list = {}
	by_name = {}
end

return M
