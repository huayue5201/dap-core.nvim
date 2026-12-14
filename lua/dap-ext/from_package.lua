-- dap-ext/from_package.lua
-- 从 VS Code 扩展的 package.json 生成 adapter 描述符。
--
-- 为什么可行：VS Code 的 contributes.debuggers[].configurationAttributes 本身就是
-- JSON Schema，而 core 的 schema 校验/表单生成吃的是同一套形状（type/required/
-- properties/enum/default/description）。所以"配置字段知识"可以照着搬，
-- 而不是每个 adapter 手抄一遍。真正搬不了的是运行方式（command/args/transport）——
-- 那是包自己的事，调用方给。
local M = {}

--- 从 package.json 的表（已 decode）里抽出 debugger 条目。
---@param pkg table
---@return { type:string, label:string?, configurationAttributes:table?, initialConfigurations:table[]? }[]
function M.parse(pkg)
	local out = {}
	if type(pkg) ~= "table" then
		return out
	end
	local dbg = pkg.contributes and pkg.contributes.debuggers
	if type(dbg) ~= "table" then
		return out
	end
	for _, d in ipairs(dbg) do
		if type(d) == "table" and type(d.type) == "string" then
			out[#out + 1] = {
				type = d.type,
				label = d.label,
				languages = d.languages,
				configurationAttributes = d.configurationAttributes,
				initialConfigurations = d.initialConfigurations,
				configurationSnippets = d.configurationSnippets,
			}
		end
	end
	return out
end

--- 把一个 debugger 条目转成 core.register_adapter 能吃的描述符。
---@param entry table
---@param opts { command:string?, args:string[]?, transport:table?, default_request:string? }?
function M.to_descriptor(entry, opts)
	opts = opts or {}
	local attrs = entry.configurationAttributes or {}
	local schema = {}
	if type(attrs.launch) == "table" then
		schema.launch = attrs.launch
	end
	if type(attrs.attach) == "table" then
		schema.attach = attrs.attach
	end
	local def = {
		type = entry.type,
		label = entry.label or entry.type,
		default_request = opts.default_request or (schema.attach and "attach" or "launch"),
		command = opts.command,
		args = opts.args,
		transport = opts.transport,
		schema = next(schema) and schema or nil,
	}
	if def.transport == nil and def.command == nil then
		def.transport = nil
	end
	return def
end

--- 从 package.json（表或路径）注册所有 debugger；opts 里给启动方式。
---@param core table
---@param pkg table|string
---@param opts { command:string?, args:string[]?, transport:table|fun(c:table,ctx:table):table?, default_request:string?, filter:fun(type:string):boolean?, decode:fun(s:string):table? }?
---@return string[] registered
function M.register(core, pkg, opts)
	opts = opts or {}
	if type(pkg) == "string" then
		local ok, jsonc = pcall(require, "dap-ext.jsonc")
		local f = assert(io.open(pkg, "r"))
		local text = f:read("*a")
		f:close()
		local data, err
		if ok then
			data, err = jsonc.decode(text, opts.decode)
		else
			local json = require("dap-core.json")
			data, err = json.decode(text)
		end
		if not data then
			error("from_package: cannot parse " .. pkg .. ": " .. tostring(err))
		end
		pkg = data
	end
	local registered = {}
	for _, entry in ipairs(M.parse(pkg)) do
		if not opts.filter or opts.filter(entry.type) then
			local def = M.to_descriptor(entry, opts)
			-- 没有启动方式的条目注册了也没法起；仍注册 schema（表单能用），但调用方应传 command
			core.register_adapter(def)
			registered[#registered + 1] = entry.type
		end
	end
	return registered
end

return M
