-- dap-core/config.lua
-- 配置层：变量替换 + configurations 存储。
--
-- 只做 launch.json 的**语义**那一半（变量、覆盖、名字），不做文件格式那一半：
-- 读 jsonc、注释、schema 提示属于 UI/发行版。core 拿到的是纯 Lua 表。
--
-- 变量缺失一律报错并带上名字（`unresolved_input` 带 detail.input），
-- 而不是静默替换成空串 —— UI 可以据此弹输入框，AI 可以据此提问。

local Err = require("dap-core.error")
local util = require("dap-core.util")

local M = {}

local MAX_DEPTH = 8

-- ── 单个变量 ────────────────────────────────────────────────────────────────

local function basename(p)
	return p and p:match("([^/\\]+)$") or nil
end

local function dirname(p)
	return p and p:match("^(.*)[/\\][^/\\]*$") or nil
end

local function extname(p)
	return p and p:match("(%.[^./\\]+)$") or nil
end

local function relativize(path, root)
	if not path or not root then
		return nil
	end
	local prefix = root:gsub("[/\\]+$", "") .. "/"
	if path:sub(1, #prefix) == prefix then
		return path:sub(#prefix + 1)
	end
	return path
end

--- 解析 `${name}` 与 `${name:arg}`。返回 (value, err)。
local function lookup(ctx, name)
	local key, arg = name, nil
	local colon = name:find(":", 1, true)
	if colon then
		key = name:sub(1, colon - 1)
		arg = name:sub(colon + 1)
	end

	if key == "workspaceFolder" then
		return ctx.workspace_folder
	elseif key == "workspaceFolderBasename" then
		return basename(ctx.workspace_folder)
	elseif key == "file" then
		return ctx.file
	elseif key == "relativeFile" then
		return relativize(ctx.file, ctx.workspace_folder)
	elseif key == "fileBasename" then
		return basename(ctx.file)
	elseif key == "fileBasenameNoExtension" then
		local b = basename(ctx.file)
		return b and b:gsub("%.[^.]*$", "") or nil
	elseif key == "fileDirname" then
		return dirname(ctx.file)
	elseif key == "fileExtname" then
		return extname(ctx.file)
	elseif key == "env" then
		return arg and os.getenv(arg) or nil
	elseif key == "input" then
		local inputs = ctx.inputs or {}
		local v = inputs[arg]
		if type(v) == "table" and v.type then
			-- 定义（launch.json 的 inputs 条目）不算值：取它的 value/default
			v = v.value or v.default
		end
		if type(v) == "function" then
			-- 允许惰性求值（UI 的输入框、AI 的追问都走这里）
			local ok, res = pcall(v, arg)
			v = ok and res or nil
		end
		if v == nil then
			return nil,
				Err.new("unresolved_input", "no value for ${input:" .. tostring(arg) .. "}", {
					input = arg,
				})
		end
		return v
	elseif key == "command" then
		return nil,
			Err.new("unsupported_variable", "${command:...} requires a command provider", {
				variable = name,
			})
	end
	return nil, Err.new("unknown_variable", "unknown variable ${" .. name .. "}", { variable = name })
end

local function substitute_string(s, ctx)
	local failure
	local out = s:gsub("%${([^}]+)}", function(name)
		if failure then
			return ""
		end
		local v, err = lookup(ctx, name)
		if v == nil then
			failure = err or Err.new("unresolved_variable", "cannot resolve ${" .. name .. "}", { variable = name })
			return ""
		end
		return tostring(v)
	end)
	if failure then
		return nil, failure
	end
	return out
end

--- 递归替换表里的字符串（数组/字典都保留结构）。返回 (value, err)。
function M.substitute(value, ctx, depth)
	ctx = ctx or {}
	depth = depth or 0
	if depth > MAX_DEPTH then
		return nil, Err.new("config_too_deep", "configuration nests deeper than " .. MAX_DEPTH)
	end
	local t = type(value)
	if t == "string" then
		return substitute_string(value, ctx)
	elseif t == "function" then
		-- 与 nvim-dap 一致：配置字段可以写函数（如 program = function() return vim.fn.input(...) end）。
		local ok, res = pcall(value, ctx)
		if not ok then
			return nil, Err.new("config_function_failed", tostring(res), {})
		end
		if res == nil then
			return nil
		end
		return M.substitute(res, ctx, depth + 1)
	elseif t ~= "table" then
		return value
	end
	if util.is_array(value) then
		local out = {}
		for i, v in ipairs(value) do
			local rv, err = M.substitute(v, ctx, depth + 1)
			if err then
				return nil, err
			end
			out[i] = rv
		end
		return out
	end
	local out = {}
	for k, v in pairs(value) do
		local rv, err = M.substitute(v, ctx, depth + 1)
		if err then
			return nil, err
		end
		out[k] = rv
	end
	return out
end

-- ── configurations 存储 ─────────────────────────────────────────────────────

local Store = {}
Store.__index = Store

---@param opts { configurations:table[]?, inputs:table? }
function M.store(opts)
	opts = opts or {}
	local self =
		setmetatable({ _list = {}, inputs = {}, defs = {}, compounds = {}, filetypes = {}, filetype_lists = {} }, Store)
	-- inputs 里既可能是"定义"（{type=..., default=...} / launch.json 的条目），
	-- 也可能是"已填的值"。定义进 defs（供 UI 追问），值进 inputs（供 ${input:}）。
	for name, input in pairs(opts.inputs or {}) do
		if type(input) == "table" and (input.type or input.id or input.default ~= nil) then
			self:add_input(input.id or name, input)
		else
			self.inputs[name] = input
		end
	end
	for _, c in ipairs(opts.configurations or {}) do
		self:add(c)
	end
	return self
end

---@param config table 至少要有 name / type（request 缺省 launch）
function Store:add(config)
	if type(config) ~= "table" then
		return nil, Err.new("invalid_configuration", "configuration must be a table")
	end
	if type(config.name) ~= "string" or config.name == "" then
		return nil, Err.new("invalid_configuration", "configuration.name is required")
	end
	if type(config.type) ~= "string" or config.type == "" then
		return nil, Err.new("invalid_configuration", "configuration.type is required", { name = config.name })
	end
	for i, c in ipairs(self._list) do
		if c.name == config.name then
			-- 同名覆盖：文件里的"后一个赢"，与 launch.json 一致
			self._list[i] = util.copy(config)
			return self._list[i]
		end
	end
	local copy = util.copy(config)
	table.insert(self._list, copy)
	return copy
end

---@param target string|integer 名字或下标（1-based）
function Store:get(target)
	if type(target) == "number" then
		return self._list[target]
	end
	for _, c in ipairs(self._list) do
		if c.name == target then
			return c
		end
	end
	return nil
end

function Store:remove(target)
	local c = self:get(target)
	if not c then
		return false
	end
	for i, item in ipairs(self._list) do
		if item == c then
			table.remove(self._list, i)
			return true
		end
	end
	return false
end

function Store:list()
	local out = {}
	for i, c in ipairs(self._list) do
		out[i] = { name = c.name, type = c.type, request = c.request or "launch" }
	end
	return out
end

--- 注册一个 input 定义（不改已填的值）。
---@param name string
---@param def { id:string?, type:string?, description:string?, default:any, options:any[]? }
function Store:add_input(name, def)
	if type(name) ~= "string" or name == "" or type(def) ~= "table" then
		return nil, Err.new("invalid_input", "input needs an id")
	end
	local copy = util.copy(def)
	copy.id = name
	self.defs[name] = copy
	if self.inputs[name] == nil and copy.default ~= nil then
		self.inputs[name] = copy.default
	end
	return copy
end

function Store:set_input(name, value)
	if type(name) ~= "string" or name == "" then
		return nil, Err.new("invalid_input", "input name is required")
	end
	self.inputs[name] = value
	return true
end

--- 所有 input 定义（带当前值 / 缺失标记），UI 用它决定问谁。
function Store:input_list()
	local out = {}
	for name, def in pairs(self.defs) do
		table.insert(out, {
			id = name,
			type = def.type,
			description = def.description,
			default = def.default,
			options = def.options,
			value = self.inputs[name],
			missing = self.inputs[name] == nil,
		})
	end
	table.sort(out, function(a, b)
		return a.id < b.id
	end)
	return out
end

--- 登记 compound（launch.json 的"同时启动多个配置"）。
---@param def { name:string, configurations:string[], stop_all:boolean?, stopAll:boolean? }
function Store:add_compound(def)
	if type(def) ~= "table" or type(def.name) ~= "string" or def.name == "" then
		return nil, Err.new("invalid_compound", "compound needs a name")
	end
	local names = {}
	for _, name in ipairs(def.configurations or {}) do
		if type(name) == "string" and name ~= "" then
			table.insert(names, name)
		end
	end
	if #names == 0 then
		return nil,
			Err.new("invalid_compound", "compound " .. def.name .. " needs at least one configuration", {
				name = def.name,
			})
	end
	local copy = {
		name = def.name,
		configurations = names,
		stop_all = def.stop_all == true or def.stopAll == true,
	}
	self.compounds[copy.name] = copy
	return copy
end

---@return { name:string, configurations:string[], stop_all:boolean }[]
function Store:compound_list()
	local out = {}
	for _, compound in pairs(self.compounds) do
		table.insert(out, util.copy(compound))
	end
	table.sort(out, function(a, b)
		return a.name < b.name
	end)
	return out
end

--- 文件类型 → 配置名（"这个后缀默认用哪条配置"）。
function Store:set_filetype(filetype, name)
	if type(filetype) ~= "string" or filetype == "" then
		return nil, Err.new("invalid_filetype", "filetype is required")
	end
	if name == nil or name == "" then
		self.filetypes[filetype] = nil
		self.filetype_lists[filetype] = nil
		return true
	end
	return self:set_filetype_list(filetype, { name })
end

--- 文件类型 → 配置名列表（同一个 filetype 可以有多条配置，启动时给用户选）。
function Store:set_filetype_list(filetype, names)
	if type(filetype) ~= "string" or filetype == "" then
		return nil, Err.new("invalid_filetype", "filetype is required")
	end
	local list = {}
	for _, name in ipairs(names or {}) do
		if type(name) == "string" and name ~= "" then
			if not self:get(name) then
				return nil,
					Err.new("unknown_configuration", "no configuration named " .. tostring(name), {
						name = name,
						known = self:names(),
					})
			end
			table.insert(list, name)
		end
	end
	if #list == 0 then
		self.filetypes[filetype] = nil
		self.filetype_lists[filetype] = nil
		return true
	end
	self.filetypes[filetype] = list[1]
	self.filetype_lists[filetype] = list
	return true
end

---@return table[] configurations
function Store:configurations_for(filetype)
	local names = filetype and self.filetype_lists[filetype]
	if not names then
		local name = filetype and self.filetypes[filetype]
		names = name and { name } or {}
	end
	local out = {}
	for _, name in ipairs(names) do
		local c = self:get(name)
		if c then
			table.insert(out, c)
		end
	end
	return out
end

---@return table|nil configuration
function Store:configuration_for(filetype)
	return self:configurations_for(filetype)[1]
end

function Store:names()
	local out = {}
	for i, c in ipairs(self._list) do
		out[i] = c.name
	end
	return out
end

function Store:clear()
	self._list = {}
	self.compounds = {}
end

--- 覆盖合并（浅合并，后写赢）。返回新表，不改原配置。
function Store:merge(config, overrides)
	local out = util.copy(config)
	for k, v in pairs(overrides or {}) do
		out[k] = v
	end
	return out
end

function Store:context(opts)
	opts = opts or {}
	return {
		workspace_folder = opts.workspace_folder,
		file = opts.file,
		inputs = self.inputs,
	}
end

return M
