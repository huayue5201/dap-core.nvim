-- tests/spec_ui_boundary.lua
-- UI 只能依赖 core 的公开面。这条测试是"以后能不能分仓"的前提：
-- 只要它一直是绿的，拆分只是移动目录 + 改 require 前缀。
--
-- 白名单：
--   require("dap-core")          —— 公开 API
--   require("dap-core.env")      —— 注入点（schedule/notify），属于契约的一部分
--   require("dap-core.util")     —— 纯函数工具

local here = (arg and arg[0] or ""):match("^(.*)/[^/]+$") or "."
local root = here .. "/.."

local ALLOWED = { env = true, util = true }

local function read(path)
	local f = io.open(path, "r")
	if not f then
		return nil
	end
	local s = f:read("*a")
	f:close()
	return s
end

local function ui_files()
	local list = {}
	local pipe = io.popen("ls " .. root .. "/lua/dap-ui/*.lua 2>/dev/null")
	if pipe then
		for line in pipe:lines() do
			table.insert(list, line)
		end
		pipe:close()
	end
	return list
end

describe("dap-ui 边界", function()
	it("只 require core 的公开模块", function()
		local files = ui_files()
		assert_true(#files > 0, "没找到 lua/dap-ui 下的文件")
		for _, path in ipairs(files) do
			local src = read(path)
			assert_true(src, "读不到 " .. path)
			for inner in src:gmatch('require%("dap%-core%.([%w_]+)"%)') do
				assert_true(
					ALLOWED[inner] == true,
					string.format("%s 依赖了内部模块 dap-core.%s（UI 只能走公开 API）", path, inner)
				)
			end
		end
	end)

	it("UI 里没有直接写 DAP 协议命令", function()
		-- UI 发请求必须走 query/intent；直接 session:request("...") 意味着绕过了 core 的门禁与状态机
		local files = ui_files()
		for _, path in ipairs(files) do
			local src = read(path)
			assert_false(
				src:find(":request%s*%(") ~= nil,
				path .. " 里出现了 :request(，UI 应该用 core.query / core.apply"
			)
		end
	end)
end)
