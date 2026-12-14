-- dap-ext/projects.lua
-- 每个项目记住"上次用哪个启动配置"：重启 nvim 后 F5 直接起上次那个。
--
-- 只存 project root → 配置名，不存整份配置（配置真值在 launch.json / setup 里）。
-- 文件默认在 stdpath("state")/dap-core/projects.json；测试可传 file/root 走临时文件。
local M = {}

local function json()
	return require("dap-core.json")
end

local function default_file()
	if vim and vim.fn and vim.fn.stdpath then
		local dir = vim.fn.stdpath("state") or vim.fn.stdpath("cache")
		return dir .. "/dap-core/projects.json"
	end
	return "/tmp/dap-core-projects.json"
end

local function default_root()
	if vim and vim.fn and vim.fn.getcwd then
		return vim.fn.getcwd()
	end
	return "/"
end

local function expand_path(path)
	if not (vim and vim.fn and vim.fn.fnamemodify) then
		return
	end
	local dir = vim.fn.fnamemodify(path, ":h")
	if dir ~= "" and vim.fn.isdirectory(dir) == 0 then
		pcall(vim.fn.mkdir, dir, "p")
	end
end

local function read_file(file, decode)
	local f = io.open(file, "r")
	if not f then
		return {}
	end
	local text = f:read("*a")
	f:close()
	if not text or text == "" then
		return {}
	end
	local ok, data = pcall(decode or json().decode, text)
	if ok and type(data) == "table" then
		return data
	end
	return {}
end

local function write_file(file, data, encode)
	expand_path(file)
	local text = (encode or json().encode)(data)
	local f = io.open(file, "w")
	if not f then
		return false
	end
	f:write(text)
	f:close()
	return true
end

--- 记住某个项目上次的配置名。
---@param name string
---@param opts { file:string?, root:string?, decode:fun(s:string):table?, encode:fun(t:table):string? }?
function M.remember(name, opts)
	opts = opts or {}
	if type(name) ~= "string" or name == "" then
		return false
	end
	local file = opts.file or default_file()
	local root = opts.root or default_root()
	local data = read_file(file, opts.decode)
	data[root] = name
	return write_file(file, data, opts.encode)
end

--- 取上次的配置名（没有返回 nil）。
function M.last(opts)
	opts = opts or {}
	local file = opts.file or default_file()
	local root = opts.root or default_root()
	local data = read_file(file, opts.decode)
	return data[root]
end

--- 忘掉某个项目（或清空全部）。
function M.forget(root, opts)
	opts = opts or {}
	local file = opts.file or default_file()
	if root == nil then
		if vim and vim.fn and vim.fn.delete then
			pcall(vim.fn.delete, file)
			return true
		end
		return write_file(file, {}, opts.encode)
	end
	local data = read_file(file, opts.decode)
	data[root] = nil
	return write_file(file, data, opts.encode)
end

return M
