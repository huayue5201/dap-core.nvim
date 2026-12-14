-- dap-ext/launchjson.lua
-- 读 .vscode/launch.json（jsonc）→ 注册进 core 的 Config.store。
--
-- 定位：兼容层，不是新格式。launch.json 里的语义（name/type/request +
-- adapter 自定义字段 + ${} 变量 + inputs + compounds）在 core 里都已经有了，
-- 这里只负责"把别人的文件读进来"。
--
-- 刻意不做的两件事：
--   * 不解析 vars 里 VS Code 专有的 ${command:...}（核心已明确报 unsupported_variable）
--   * 不在 core 里 require 它 —— dap-ext 是可选层，不装也不影响 core

local jsonc = require("dap-ext.jsonc")

local M = {}

---@param data table { configurations?:table[], compounds?:table[], inputs?:table[] }
---@return { configurations:table[], compounds:table[], inputs:table[] }
local function normalize(data)
	local out = { configurations = {}, compounds = {}, inputs = {} }
	if type(data) ~= "table" then
		return out
	end
	for _, c in ipairs(data.configurations or {}) do
		if type(c) == "table" and type(c.name) == "string" then
			table.insert(out.configurations, c)
		end
	end
	for _, c in ipairs(data.compounds or {}) do
		if type(c) == "table" and type(c.name) == "string" then
			table.insert(out.compounds, c)
		end
	end
	for _, input in ipairs(data.inputs or {}) do
		if type(input) == "table" and type(input.id) == "string" then
			table.insert(out.inputs, input)
		end
	end
	return out
end

--- 纯函数：文本 → 归一化后的结构。
---@param text string
---@param opts { decode:fun(s:string):any }?
function M.parse(text, opts)
	opts = opts or {}
	local decode = opts.decode
	if not decode then
		local json = require("dap-core.json")
		decode = function(s)
			local res, err = json.decode(s)
			if err then
				error(err.message)
			end
			return res
		end
	end
	local data, err = jsonc.decode(text, decode)
	if not data then
		return nil, err
	end
	return normalize(data)
end

--- 读文件（io，不经 vim —— 便于纯 Lua 测试；opts.read 可注入）。
---@param path string
function M.read(path, opts)
	opts = opts or {}
	local text
	if opts.read then
		text = opts.read(path)
		if not text then
			return nil, { code = "read_failed", message = "cannot read " .. path }
		end
	else
		local fh, open_err = io.open(path, "r")
		if not fh then
			return nil, { code = "read_failed", message = tostring(open_err) }
		end
		text = fh:read("*a")
		fh:close()
	end
	return M.parse(text, opts)
end

--- 把解析结果注册进 core：配置逐条 config.add，inputs 有 default 的直接 set_input。
--- 返回 { added = n, inputs = n, failed = {...}, compounds = {...} }。
---@param core table require("dap-core")
---@param data table M.read 的结果
function M.register(core, data)
	local report = { added = 0, inputs = 0, failed = {}, compounds = data.compounds or {} }

	for _, config in ipairs(data.configurations or {}) do
		local _, err = core.apply({ type = "config.add", config = config })
		if err then
			table.insert(report.failed, { name = config.name, err = err })
		else
			report.added = report.added + 1
		end
	end

	-- inputs 是"定义"，登记即可（有 default 的 core 会顺带填上值）；
	-- 没 default 的留给 UI/AI 追问，${input:...} 在解析时才会报 unresolved_input。
	for _, input in ipairs(data.inputs or {}) do
		local _, err = core.apply({ type = "config.add_input", input = input })
		if err then
			table.insert(report.failed, { name = input.id, err = err })
		else
			report.inputs = report.inputs + 1
		end
	end

	return report
end

--- 一步到位：读 + 注册。
---@param core table
---@param path string
function M.load(core, path, opts)
	local data, err = M.read(path, opts)
	if not data then
		return nil, err
	end
	local report = M.register(core, data)
	report.path = path
	return report
end

--- 候选路径（相对 workspace）：VS Code 的 .vscode/launch.json 优先，其次项目根。
M.CANDIDATES = { ".vscode/launch.json", "launch.json" }

local function exists(path)
	local fh = io.open(path, "r")
	if fh then
		fh:close()
		return true
	end
	return false
end

local function join(dir, rel)
	if dir == "" or dir == "/" then
		return "/" .. rel
	end
	return dir .. "/" .. rel
end

--- 从 dir 往上找 launch.json（不越过含 .git 的目录，或 opts.stop 说停的地方）。
---@param opts { dir:string?, stop:fun(dir:string):boolean?, exists:fun(path:string):boolean? }?
---@return string|nil path
function M.discover(opts)
	opts = opts or {}
	local is_file = opts.exists or exists
	local dir = opts.dir
	if dir == nil then
		if vim and vim.fn then
			dir = vim.fn.getcwd()
		else
			dir = "."
		end
	end
	dir = (dir:gsub("/+$", ""))
	if dir == "" then
		dir = "/"
	end
	local stop = opts.stop or function(d)
		return is_file(d .. "/.git") or is_file(d .. "/.git/HEAD")
	end
	for _ = 1, 40 do
		for _, rel in ipairs(M.CANDIDATES) do
			local path = join(dir, rel)
			if is_file(path) then
				return path
			end
		end
		if stop(dir) then
			return nil
		end
		local parent = dir:match("^(.*)/[^/]+$")
		if parent == nil or parent == dir then
			return nil
		end
		dir = parent == "" and "/" or parent
	end
	return nil
end

--- 自动发现 + 加载（找不到就返回 nil，不报错——这是"有就用"）。
---@param core table
---@param opts { dir:string?, stop:fun(dir:string):boolean?, exists:fun(path:string):boolean?, read:fun(path:string):string? }?
function M.load_discovered(core, opts)
	opts = opts or {}
	local path = M.discover(opts)
	if not path then
		return nil
	end
	local report, err = M.load(core, path, { read = opts.read })
	if not report then
		return nil, err
	end
	return report, nil, path
end

--- 当前会话里可用的 compound（名字 → 成员列表）。
function M.compounds(data)
	local out = {}
	for _, compound in ipairs(data.compounds or {}) do
		local names = {}
		for _, name in ipairs(compound.configurations or {}) do
			table.insert(names, name)
		end
		table.insert(out, { name = compound.name, configurations = names, stop_all = compound.stopAll })
	end
	return out
end

--- 启动一个 compound（走 core 的 session.launch_compound：逐条 launch，失败不打断）。
--- 返回 { sessions = {...}, failed = {...} }；没有这个 compound 时返回 nil, err。
function M.launch_compound(core, _data, name)
	local res, err = core.apply({ type = "session.launch_compound", name = name })
	if not res then
		return nil, err
	end
	return res
end

return M
