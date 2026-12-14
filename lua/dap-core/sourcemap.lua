-- dap-core/sourcemap.lua
-- 远程调试的路径映射：adapter 说的是远端机器上的路径，用户和 buffer 用的是本地路径。
--
-- 边界规则（很重要）：
--   * store 里永远存**本地**路径（唯一真值，UI/AI 都按它找 buffer）；
--   * 出站（setBreakpoints 等）翻译成远端路径；
--   * 入站（stackTrace / loadedSources / breakpoint 事件）翻译回本地路径。
-- 这样"远程"只在协议边界上存在，不会被漏到状态里。
--
-- 配置形状（与 VS Code 的 sourceFileMap 兼容）：
--   pathMappings = { { remote = "/app", local = "/Users/me/project" } }
--   pathMappings = { ["/app"] = "/Users/me/project" }
--   sourceFileMap = { ["/app"] = "/Users/me/project" }

local M = {}

local Sourcemap = {}
Sourcemap.__index = Sourcemap

local function strip(p)
	if type(p) ~= "string" or p == "" then
		return nil
	end
	return (p:gsub("[/\\]+$", ""))
end

local function is_under(path, prefix)
	if path == prefix then
		return true
	end
	return path:sub(1, #prefix + 1) == prefix .. "/" or path:sub(1, #prefix + 1) == prefix .. "\\"
end

---@param rules table[]|table? 数组形式 {remote,local} 或 map {remote=local}
---@return dap_core.Sourcemap
function M.new(rules)
	local list = {}
	if type(rules) == "table" then
		for k, v in pairs(rules) do
			if type(k) == "number" and type(v) == "table" then
				-- `local` 是 Lua 关键字，只能这样取
				local remote = strip(v.remote or v.from or v.adapter or v.remote_root)
				local local_ = strip(v["local"] or v.to or v.client or v.local_root)
				if remote and local_ then
					table.insert(list, { remote = remote, ["local"] = local_ })
				end
			elseif type(k) == "string" then
				local remote, local_ = strip(k), strip(v)
				if remote and local_ then
					table.insert(list, { remote = remote, ["local"] = local_ })
				end
			end
		end
	end
	-- 最长前缀优先：/app/src 比 /app 更具体
	table.sort(list, function(a, b)
		return #a.remote > #b.remote
	end)
	return setmetatable({ rules = list }, Sourcemap)
end

--- 从 launch 配置里取映射（pathMappings / sourceFileMap），再叠加全局默认。
---@param config table?
---@param extra table?
function M.from_config(config, extra)
	local rules = {}
	local function add(src)
		if type(src) ~= "table" then
			return
		end
		for k, v in pairs(src) do
			rules[k] = v
		end
	end
	add(extra)
	if type(config) == "table" then
		add(config.pathMappings or config.path_mappings)
		add(config.sourceFileMap or config.sourcefilemap)
	end
	return M.new(rules)
end

function Sourcemap:is_empty()
	return #self.rules == 0
end

--- 远端路径 → 本地路径。规则里没有匹配就原样返回（本地调试走这条路）。
function Sourcemap:to_local(path)
	if type(path) ~= "string" then
		return path
	end
	local clean = strip(path)
	for _, r in ipairs(self.rules) do
		if clean and is_under(clean, r.remote) then
			return r["local"] .. clean:sub(#r.remote + 1)
		end
	end
	return path
end

--- 本地路径 → 远端路径。方向相反，规则倒过来用。
function Sourcemap:to_remote(path)
	if type(path) ~= "string" then
		return path
	end
	local clean = strip(path)
	for _, r in ipairs(self.rules) do
		if clean and is_under(clean, r["local"]) then
			return r.remote .. clean:sub(#r["local"] + 1)
		end
	end
	return path
end

--- 就地改写 source.path（DAP 的 Source 对象），返回同一个表。
function Sourcemap:source_to_local(source)
	if type(source) == "table" and type(source.path) == "string" then
		source.path = self:to_local(source.path)
	end
	return source
end

function Sourcemap:source_to_remote(source)
	if type(source) == "table" and type(source.path) == "string" then
		source.path = self:to_remote(source.path)
	end
	return source
end

return M
