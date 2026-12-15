-- dap-ui/launch.lua
-- launch 配置的表单：字段来自 adapter 的 configurationAttributes（core.schema），
-- 没有 schema 的 adapter 退化成"配置里已有的标量字段"。
--
-- 和断点表单共用 prompt.lua 的浮窗：一个 buffer、字段就是行。
-- 区别只在"提交之后做什么"：这里 config.add（同名覆盖）+ 可选立即启动。

local util = require("dap-ui.util")
local prompt = require("dap-ui.prompt")

local M = {}

--- 不进表单的键（属于 client 语义，不是 adapter 参数）
local RESERVED = { name = true, type = true, request = true, transport = true, initialize = true }

local function is_scalar(v)
	local t = type(v)
	return t == "string" or t == "number" or t == "boolean"
end
M.is_scalar = is_scalar

--- 没有 schema 时的退化字段：配置里已有的标量键（+ 布尔）+ 数组。
---@param config table
---@return table[] fields
function M.guess_fields(config)
	local out = {}
	for key, value in pairs(config or {}) do
		if
			not RESERVED[key]
			and (is_scalar(value) or (type(value) == "table" and require("dap-core.util").is_array(value)))
		then
			local kind = "text"
			if type(value) == "boolean" then
				kind = "bool"
			elseif type(value) == "table" then
				kind = "list"
			end
			table.insert(out, {
				key = key,
				label = key,
				kind = kind,
				value = kind == "list" and table.concat(value, ",") or value,
			})
		end
	end
	table.sort(out, function(a, b)
		return a.key < b.key
	end)
	return out
end

--- 表单字段：优先 adapter 的 schema，否则退化。
---@param config table
function M.fields(config)
	local core = require("dap-core")
	local fields = core.config_fields(config and config.type, config and (config.request or "launch"), config)
	if fields and #fields > 0 then
		return fields, true
	end
	return M.guess_fields(config), false
end

--- 表单值 → 新配置（浅合并，保留原配置里没进表单的键，比如 env/object 字段）。
---@param config table
---@param values table
---@param fields table[]?
---@return table
function M.merge(config, values, fields)
	local out = require("dap-core.util").copy(config or {})
	fields = fields or M.fields(out)
	for _, field in ipairs(fields) do
		local value = values[field.key]
		if value ~= nil then
			if field.kind == "list" then
				-- 逗号串 → 数组；空串 → 删掉这个键（不要给 adapter 传空数组）
				local items = {}
				for piece in tostring(value):gmatch("[^,]+") do
					local trimmed = piece:gsub("^%s+", ""):gsub("%s+$", "")
					if trimmed ~= "" then
						table.insert(items, trimmed)
					end
				end
				if #items > 0 or type(out[field.key]) == "table" then
					out[field.key] = items
				else
					out[field.key] = nil
				end
			elseif field.kind == "bool" then
				out[field.key] = value == true or value == "on" or value == "true"
			elseif value == "" then
				-- 空串 = 没填：删掉，别把 "" 传给 adapter（和断点表单一致）
				out[field.key] = nil
			else
				out[field.key] = value
			end
		end
	end
	-- 表单没覆盖到的 schema 字段保持原样（object 类型字段就在这一类里）
	return out
end

--- 打开某个配置的表单。
---@param config table 现有配置（会回填）
---@param opts { title:string?, run:boolean?, on_done:function? }?
function M.edit(config, opts)
	opts = opts or {}
	if type(config) ~= "table" or type(config.name) ~= "string" then
		return nil, { code = "invalid_config", message = "configuration needs a name" }
	end
	local fields, from_schema = M.fields(config)
	if #fields == 0 then
		util.schedule(function()
			vim.notify(
				"dap-ui: this adapter has no schema and no editable scalar fields; editing the config table directly is faster",
				vim.log.levels.INFO
			)
		end)
		return nil, { code = "no_fields", message = "nothing to edit" }
	end
	prompt.open({
		title = opts.title or ("Config: " .. config.name),
		fields = fields,
		values = config,
		on_submit = function(values)
			local merged = M.merge(config, values, fields)
			local core = require("dap-core")
			local result, err = core.apply({ type = "config.add", config = merged })
			if opts.on_done then
				opts.on_done(result, err)
			end
			if err then
				util.schedule(function()
					vim.notify("dap-ui: " .. tostring(err.message), vim.log.levels.ERROR)
				end)
				return
			end
			if opts.run then
				M.run(merged.name)
			end
			util.schedule(function()
				vim.notify("dap-ui: saved configuration " .. merged.name, vim.log.levels.INFO)
			end)
		end,
	})
	return true, nil, from_schema
end

--- 选一个配置（vim.ui.select），回调拿到配置表。
function M.pick(cb, opts)
	opts = opts or {}
	local list = require("dap-core").snapshot().configurations or {}
	if #list == 0 then
		util.schedule(function()
			vim.notify(
				"dap-ui: no configurations (call setup{ configurations = ... } or load launch.json)",
				vim.log.levels.WARN
			)
		end)
		return
	end
	local names = {}
	for i, c in ipairs(list) do
		names[i] = c.name
	end
	util.schedule(function()
		vim.ui.select(names, {
			prompt = opts.prompt or "Launch configuration",
			kind = "dap-configuration",
			format_item = function(item)
				for _, c in ipairs(require("dap-core").snapshot().configurations or {}) do
					if c.name == item then
						return item .. "  [" .. tostring(c.type or "?") .. "/" .. tostring(c.request or "launch") .. "]"
					end
				end
				return item
			end,
		}, function(choice)
			if not choice then
				return
			end
			for _, c in ipairs(require("dap-core").snapshot().configurations) do
				if c.name == choice then
					cb(c)
					return
				end
			end
		end)
	end)
end

--- 缺值的 ${input:...}：按定义问一次，填回去再重试启动。
local function ask_input(input, retry)
	local fields = {
		{
			key = "value",
			label = (input.description or input.id) .. ": ",
			kind = input.options and "option" or "text",
			options = input.options,
		},
	}
	local values = {}
	if input.default ~= nil then
		values.value = tostring(input.default)
	end
	prompt.open({
		title = "${input:" .. input.id .. "}",
		fields = fields,
		values = values,
		on_submit = function(result)
			require("dap-core").apply({ type = "config.set_input", name = input.id, value = result.value })
			retry()
		end,
	})
end

--- 启动配置；遇到 unresolved_input 自动问一次再重试。
---@param target string|table
---@param overrides table?
---@param depth integer? 递归上限（默认 2：别让用户被无限追问）
function M.run(target, overrides, depth)
	depth = depth or 0
	local core = require("dap-core")
	local session, err = core.launch(target, overrides)
	if session then
		-- 记住这个项目上次成功启动的配置名（按 target 名字或 session 的配置名）
		local name = type(target) == "string" and target
			or (type(target) == "table" and target.name)
			or (session and session.config_name)
		if type(name) == "string" and name ~= "" then
			pcall(function()
				require("dap-ext.projects").remember(name)
			end)
		end
		return session
	end
	if err and err.code == "unresolved_input" and depth < 2 then
		local name = err.detail and err.detail.input
		local definition
		for _, input in ipairs(core.inputs()) do
			if input.id == name then
				definition = input
				break
			end
		end
		ask_input(definition or { id = name }, function()
			M.run(target, overrides, depth + 1)
		end)
		return nil, err
	end
	util.schedule(function()
		vim.notify("dap-ui: " .. tostring(err and err.message or "launch failed"), vim.log.levels.ERROR)
	end)
	return nil, err
end

--- 选配置 → 启动。
function M.pick_and_run(opts)
	M.pick(function(config)
		M.run(config.name)
	end, opts)
end

--- 启动 compound（同时启动多条配置）。失败的报告里带 name/err，不打断其余的。
---@param name string
function M.run_compound(name)
	local core = require("dap-core")
	local res, err = core.apply({ type = "session.launch_compound", name = name })
	if not res then
		util.schedule(function()
			vim.notify("dap-ui: " .. tostring(err and err.message or "compound failed"), vim.log.levels.ERROR)
		end)
		return nil, err
	end
	if #(res.failed or {}) > 0 then
		local names = {}
		for _, item in ipairs(res.failed) do
			table.insert(names, item.name)
		end
		util.schedule(function()
			vim.notify(
				"dap-ui: compound " .. name .. " partially failed: " .. table.concat(names, ", "),
				vim.log.levels.WARN
			)
		end)
	end
	return res
end

--- 选 compound → 启动（没有 compound 时提示）。
function M.pick_compound(opts)
	opts = opts or {}
	local list = require("dap-core").compounds() or {}
	if #list == 0 then
		util.schedule(function()
			vim.notify("dap-ui: no compounds (launch.json compounds are registered when loaded)", vim.log.levels.WARN)
		end)
		return
	end
	local names, by_name = {}, {}
	for _, compound in ipairs(list) do
		table.insert(names, compound.name)
		by_name[compound.name] = compound
	end
	util.schedule(function()
		vim.ui.select(names, { prompt = opts.prompt or "Launch compound", kind = "dap-compound" }, function(choice)
			if choice and by_name[choice] then
				M.run_compound(choice)
			end
		end)
	end)
end

--- 无参启动：优先"文件类型绑定的配置"，没有就让用户选。
function M.launch_default()
	local core = require("dap-core")
	local config = core.default_configuration()
	if not config then
		-- filetype 还没绑过：按语言模板现生成一条（没装对应 adapter 时返回 nil）
		local ok, defaults = pcall(require, "dap-ui.defaults")
		if ok then
			defaults.ensure_config()
			config = core.default_configuration()
		end
	end
	if config then
		return M.run(config.name)
	end
	local remembered = M.last_config_name()
	if remembered then
		return M.run(remembered)
	end
	return M.pick_and_run()
end

--- 每项目记住的上次配置名（没有就 nil）。
function M.last_config_name()
	local ok, projects = pcall(require, "dap-ext.projects")
	if not ok then
		return nil
	end
	local root = nil
	pcall(function()
		local core = require("dap-core")
		local cfg = core.default_configuration()
		root = cfg and cfg._root or nil
	end)
	local name = projects.last(root and { root = root } or nil)
	if name == nil then
		return nil
	end
	-- 配置可能已经被删掉了：只在注册表里还有时才返回
	for _, c in ipairs(require("dap-core").configurations()) do
		if c.name == name then
			return name
		end
	end
	return nil
end

--- 启动"上次的配置"；没有就退回 launch_default。
function M.launch_last()
	local name = M.last_config_name()
	if name then
		return M.run(name)
	end
	return M.launch_default()
end

--- 选配置 → 编辑（可选：保存后立即启动）。
function M.pick_and_edit(opts)
	opts = opts or {}
	M.pick(function(config)
		M.edit(config, opts)
	end, { prompt = "Edit configuration" })
end

return M
