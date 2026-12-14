-- dap-core/schema.lua
-- adapter 的"配置字段契约"来自 VS Code 生态里唯一正式发布的机器可读定义：
-- package.json → contributes.debuggers[] → configurationAttributes: { launch = {...}, attach = {...} }
--
-- 这里不发明格式，只做三件事：
--   1. 收（registrable）：把这份 attrs 注册到 adapter type 上
--   2. 验（validate）：发请求之前就能报"缺字段/类型错/枚举错"，而不是等 adapter 回 error
--   3. 取（fields/defaults）：给 UI 表单与 AI 工具用同一份字段定义
--
-- 明确不做：JSON Schema 全集（$ref/allOf/oneOf/pattern/format 一律忽略）。
-- 我们只需要"一个对象上有哪些标量字段、默认值、必填、枚举"。

local Err = require("dap-core.error")
local util = require("dap-core.util")

local M = {}

local by_type = {}

--- 支持的标量类型 → 校验函数
local CHECK = {
	string = function(v)
		return type(v) == "string"
	end,
	number = function(v)
		return type(v) == "number"
	end,
	integer = function(v)
		return type(v) == "number" and v == math.floor(v)
	end,
	boolean = function(v)
		return type(v) == "boolean"
	end,
	array = function(v)
		return type(v) == "table" and util.is_array(v)
	end,
	object = function(v)
		return type(v) == "table" and not util.is_array(v)
	end,
	null = function(v)
		return v == nil
	end,
}

--- 属性的期望类型（可能是 { "string", "null" } 数组）
local function expected_types(prop)
	local t = prop and prop.type
	if t == nil then
		return nil
	end
	if type(t) == "table" then
		return t
	end
	return { t }
end

local function type_ok(prop, value)
	local types = expected_types(prop)
	if not types then
		return true -- 没声明类型 = 不校验
	end
	for _, t in ipairs(types) do
		local fn = CHECK[t]
		if fn and fn(value) then
			return true
		end
	end
	return false
end

local function enum_ok(prop, value)
	if type(prop.enum) ~= "table" then
		return true
	end
	for _, candidate in ipairs(prop.enum) do
		if candidate == value then
			return true
		end
	end
	return false
end

--- 注册一个 adapter 的 configurationAttributes。
---@param type_name string adapter type（也接受 aliases，由 adapters 层负责）
---@param attrs { launch:table?, attach:table? }
function M.register(type_name, attrs)
	if type(type_name) ~= "string" or type_name == "" then
		return nil, Err.new("invalid_schema", "schema.type is required")
	end
	if type(attrs) ~= "table" then
		return nil, Err.new("invalid_schema", "schema must be a table", { type = type_name })
	end
	by_type[type_name] = attrs
	return attrs
end

function M.get(type_name, request)
	local attrs = by_type[type_name]
	if not attrs then
		return nil
	end
	return attrs[request or "launch"] or attrs.launch or attrs.attach
end

function M.registered()
	local out = {}
	for name in pairs(by_type) do
		table.insert(out, name)
	end
	table.sort(out)
	return out
end

--- 从 VS Code 扩展的 package.json 里抽出 debugger 定义。
--- contributes.debuggers[{ type, label, configurationAttributes, initialConfigurations }]
---@param pkg table 已解析的 package.json
---@return { type:string, label:string?, attrs:table, initial:table[]? }[]
function M.from_package(pkg)
	local out = {}
	local contributes = pkg and pkg.contributes
	local debuggers = contributes and contributes.debuggers
	if type(debuggers) ~= "table" then
		return out
	end
	for _, dbg in ipairs(debuggers) do
		if type(dbg) == "table" and type(dbg.type) == "string" then
			table.insert(out, {
				type = dbg.type,
				label = dbg.label,
				attrs = dbg.configurationAttributes,
				initial = dbg.initialConfigurations,
			})
		end
	end
	return out
end

--- 校验一份配置。未知字段放行（DAP 明确说 launch 参数是 adapter 自定义的）。
---@param attrs table { launch = { properties, required } }
---@param config table
---@return boolean ok, table[]? problems
function M.validate(attrs, config)
	if type(attrs) ~= "table" or type(config) ~= "table" then
		return true
	end
	local props = attrs.properties or {}
	local problems = {}

	for _, key in ipairs(attrs.required or {}) do
		if config[key] == nil then
			table.insert(
				problems,
				{ key = key, problem = "missing", expected = props[key] and expected_types(props[key]) }
			)
		end
	end

	for key, prop in pairs(props) do
		local value = config[key]
		if value ~= nil and type(prop) == "table" then
			if not type_ok(prop, value) then
				table.insert(problems, { key = key, problem = "type", expected = expected_types(prop) })
			elseif not enum_ok(prop, value) then
				table.insert(problems, { key = key, problem = "enum", expected = prop.enum })
			end
		end
	end

	if #problems == 0 then
		return true
	end
	table.sort(problems, function(a, b)
		return a.key < b.key
	end)
	return false, problems
end

--- 默认值（只取有 default 的字段），用于"和配置合并"前先垫一层。
function M.defaults(attrs)
	local out = {}
	local props = attrs and attrs.properties or {}
	for key, prop in pairs(props) do
		if type(prop) == "table" and prop.default ~= nil then
			out[key] = util.copy(prop.default)
		end
	end
	return out
end

--- 表单字段：只收标量、枚举、布尔、字符串数组（数组在表单里按逗号分隔编辑）。
--- 返回顺序：schema 里的 order（VS Code 用 order 排序）→ 字段名。
---@param attrs table
---@param config table? 当前值（用于回填）
---@return { key:string, label:string, kind:string, value:any, options:any[]?, required:boolean }[]
function M.fields(attrs, config)
	local props = attrs and attrs.properties or {}
	local required = {}
	for _, key in ipairs(attrs and attrs.required or {}) do
		required[key] = true
	end
	config = config or {}

	local list = {}
	for key, prop in pairs(props) do
		if type(prop) == "table" then
			local types = expected_types(prop) or {}
			local function has(t)
				for _, item in ipairs(types) do
					if item == t then
						return true
					end
				end
				return false
			end
			local kind
			if prop.enum then
				kind = "option"
			elseif has("array") and prop.items and prop.items.type == "string" then
				kind = "list"
			elseif has("boolean") and not has("string") then
				-- { "boolean", "null" } 这种可选布尔也给勾选框
				kind = "bool"
			elseif has("string") or has("number") or has("integer") then
				kind = "text"
			end
			-- object / 混合类型 / 无类型：不进表单（属于"高级字段"，直接改配置更好）
			if kind then
				local value = config[key]
				if value == nil then
					value = prop.default
				end
				if kind == "list" and type(value) == "table" then
					local parts = {}
					for _, item in ipairs(value) do
						table.insert(parts, tostring(item))
					end
					value = table.concat(parts, ",")
				end
				table.insert(list, {
					key = key,
					label = key,
					markdown = prop.markdownDescription,
					kind = kind,
					value = value,
					-- default 单独留一份：UI 用 value（已回填），AI 需要知道"没填时会是什么"
					default = prop.default,
					options = prop.enum,
					order = prop.order or 1000,
					required = required[key] == true,
					hint = type(prop.description) == "string" and prop.description or nil,
					types = types,
				})
			end
		end
	end
	table.sort(list, function(a, b)
		if a.order ~= b.order then
			return a.order < b.order
		end
		return a.key < b.key
	end)
	for _, f in ipairs(list) do
		f.order = nil
		f.types = nil
	end
	return list
end

--- 把表单/工具给的标量还原成配置字段（list 逗号分隔还原成数组）。
function M.from_fields(fields, values)
	local out = {}
	for _, field in ipairs(fields or {}) do
		local value = values and values[field.key]
		if value ~= nil then
			if field.kind == "list" and type(value) == "string" then
				local items = {}
				for piece in value:gmatch("[^,]+") do
					local trimmed = piece:gsub("^%s+", ""):gsub("%s+$", "")
					if trimmed ~= "" then
						table.insert(items, trimmed)
					end
				end
				value = items
			end
			out[field.key] = value
		end
	end
	return out
end

return M
