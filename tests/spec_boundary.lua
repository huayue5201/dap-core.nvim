-- tests/spec_boundary.lua
-- 边界检查：core 里不许出现具体 adapter 的名字与具体安装路径。
--
-- 规则只有一条：机制进 core，数据（哪个 adapter、哪个可执行文件的绝对路径、
-- 哪个语言的发行版策略）进 dap-ext / examples。名字漏进 core 之后，第三方想接入
-- 自己的 adapter 就得改 core，这才是"硬编码到核心里"的实质伤害。
--
-- 只在"代码"里查：注释里写例子是允许的（也很有用）。

local files = {
	"lua/dap-core/adapters.lua",
	"lua/dap-core/session.lua",
	"lua/dap-core/init.lua",
	"lua/dap-core/transport.lua",
	"lua/dap-core/intent.lua",
	"lua/dap-core/config.lua",
	"lua/dap-core/schema.lua",
	"lua/dap-core/sourcemap.lua",
	"lua/dap-core/capabilities.lua",
}

-- adapter / 运行时专有名词：只应出现在 dap-ext/adapters/*.lua 或 examples 里
local forbidden = {
	"debugpy",
	"delve",
	"codelldb",
	"netcoredbg",
	"jdtls",
	"lldb%-dap",
	"[\"']dlv[\"']",
	"python3",
}

local function read_lines(path)
	local fd = io.open(path, "r")
	if not fd then
		return nil
	end
	local lines = {}
	for line in fd:lines() do
		lines[#lines + 1] = line
	end
	fd:close()
	return lines
end

describe("dap-core 边界：不认识具体 adapter", function()
	it("源码里没有 adapter 专有名词（注释除外）", function()
		local hits = {}
		for _, path in ipairs(files) do
			local lines = read_lines(path)
			if lines then
				for i, line in ipairs(lines) do
					local code = line:gsub("%-%-.*$", "") -- 去掉行尾注释
					code = code:gsub("^%s*%-%-.*$", "")
					for _, pattern in ipairs(forbidden) do
						if code:find(pattern) then
							hits[#hits + 1] = string.format("%s:%d: %s", path, i, vim.trim(line))
						end
					end
				end
			end
		end
		assert_eq(0, #hits, table.concat(hits, "\n"))
	end)

	it("transport 的 kind 是注册表，不是 if 链", function()
		local Transport = require("dap-core.transport")
		local names = Transport.kind_names()
		assert_eq("spawn_tcp,stdio,tcp", table.concat(names, ","))
		local got = nil
		Transport.register_kind("probe", function()
			got = "opened"
			return { start = function() end }
		end)
		local t = Transport.open(
			{ kind = "probe" },
			{ on_data = function() end, on_error = function() end, on_exit = function() end }
		)
		assert_true(t ~= nil)
		assert_eq("opened", got)
	end)

	it("未知 kind 报 invalid_spec 并列出可用的", function()
		local Transport = require("dap-core.transport")
		local t, err = Transport.open({ kind = "nope" }, {})
		assert_true(t == nil)
		assert_eq("invalid_spec", err.code)
		assert_true(err.detail and type(err.detail.kinds) == "table")
		assert_eq("nope", err.detail.kind)
	end)

	it("core 只暴露 register_transport 这一个传输扩展点", function()
		local core = require("dap-core")
		assert_eq("function", type(core.register_transport))
		assert_eq("function", type(core.transports))
		local found = false
		for _, name in ipairs(core.transports()) do
			if name == "stdio" then
				found = true
			end
		end
		assert_true(found, "stdio should be a builtin transport kind")
	end)
end)
