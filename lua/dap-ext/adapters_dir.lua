-- dap-ext/adapters_dir.lua
-- 可选约定：把适配器配置拆成 `dap/<name>.lua` 文件（类似 nvim 的 lsp/ 目录），
-- 每个文件返回：
--   {
--     adapters = { <adapter_name> = { type = "executable" | "server" | "spawn_tcp", ... } },
--     configurations = { <filetype> = { <config>, ... } },
--     setup = function(dap) ... end,  -- 可选，用于需要注册动态逻辑的适配器
--   }
-- 调用方显式调用 load() 后，再把结果同步给 core（dap.setup()）。
-- core 本身不读文件系统，也不自动加载这个约定。

local M = {}

local function merge_configurations(target, ft, configs)
	if type(ft) ~= "string" or type(configs) ~= "table" then
		return 0
	end
	local list = target.configurations[ft]
	if type(list) ~= "table" then
		list = {}
		target.configurations[ft] = list
	end
	local added = 0
	for _, cfg in ipairs(configs) do
		if type(cfg) == "table" then
			local idx
			if type(cfg.name) == "string" then
				for i, existing in ipairs(list) do
					if type(existing) == "table" and existing.name == cfg.name then
						idx = i
						break
					end
				end
			end
			if idx then
				list[idx] = cfg
			else
				list[#list + 1] = cfg
				added = added + 1
			end
		end
	end
	return added
end

local function collect_files(opts)
	if type(opts.files) == "table" then
		if vim and vim.deepcopy then
			return vim.deepcopy(opts.files)
		end
		return opts.files
	end
	if not (vim and vim.api and vim.api.nvim_get_runtime_file) then
		return {}
	end
	local patterns = opts.patterns or { "dap/*.lua" }
	local out = {}
	local seen = {}
	for _, pat in ipairs(patterns) do
		for _, path in ipairs(vim.api.nvim_get_runtime_file(pat, true)) do
			if not seen[path] then
				seen[path] = true
				out[#out + 1] = path
			end
		end
	end
	table.sort(out)
	return out
end

---@param opts { files:string[]?, patterns:string[]?, target:table? }?
---@return { files:integer, adapters:integer, configurations:integer, errors:string[] }
function M.load(opts)
	opts = opts or {}
	local target = opts.target
	if target == nil then
		target = require("dap-core")
	end
	local errors = {}
	local stats = { files = 0, adapters = 0, configurations = 0, errors = errors }
	local files = collect_files(opts)
	for _, path in ipairs(files) do
		stats.files = stats.files + 1
		local chunk, lerr = loadfile(path)
		if not chunk then
			errors[#errors + 1] = tostring(path) .. ": " .. tostring(lerr)
		else
			local ok, def = pcall(chunk)
			if not ok then
				errors[#errors + 1] = tostring(path) .. ": " .. tostring(def)
			elseif type(def) == "table" then
				if type(def.adapters) == "table" then
					for name, adapter in pairs(def.adapters) do
						target.adapters[name] = adapter
						stats.adapters = stats.adapters + 1
					end
				end
				if type(def.configurations) == "table" then
					for ft, configs in pairs(def.configurations) do
						stats.configurations = stats.configurations + merge_configurations(target, ft, configs)
					end
				end
				if type(def.setup) == "function" then
					local sok, serr = pcall(def.setup, target)
					if not sok then
						errors[#errors + 1] = tostring(path) .. " setup: " .. tostring(serr)
					end
				end
			elseif def ~= nil then
				errors[#errors + 1] = tostring(path) .. ": dap file must return a table"
			end
		end
	end
	if #errors > 0 and not opts.quiet and vim and vim.notify then
		vim.notify("[dap-core] adapters_dir: " .. table.concat(errors, "; "), vim.log.levels.WARN)
	end
	return stats
end

return M
