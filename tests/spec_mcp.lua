-- tests/spec_mcp.lua
-- MCP 适配层是纯函数：这里用假 deps，不需要真的启动 server。

package.path = "./examples/mcp/lua/?.lua;./examples/mcp/lua/?/init.lua;" .. package.path
local mcp = require("dap-mcp")

local function deps(over)
	local base = {
		tools = function()
			return {
				{
					name = "breakpoint_add",
					desc = "加断点",
					params = {
						{ name = "path", type = "string", desc = "文件", required = true },
						{ name = "line", type = "integer", desc = "行号" },
					},
				},
			}
		end,
		call = function(name, args)
			if name == "boom" then
				return nil, { code = "unsupported", message = "no" }
			end
			return { echo = name, args = args }
		end,
	}
	for k, v in pairs(over or {}) do
		base[k] = v
	end
	return base
end

describe("dap-mcp", function()
	it("initialize 回报协议版本与 serverInfo", function()
		local resp = mcp.handle({ jsonrpc = "2.0", id = 1, method = "initialize" }, deps())
		assert_eq(1, resp.id)
		assert_eq(mcp.PROTOCOL_VERSION, resp.result.protocolVersion)
		assert_eq("dap-core", resp.result.serverInfo.name)
	end)

	it("通知没有 id 时返回 nil（不能回包）", function()
		assert_eq(nil, mcp.handle({ jsonrpc = "2.0", method = "notifications/initialized" }, deps()))
	end)

	it("tools/list 把参数表翻成 inputSchema", function()
		local resp = mcp.handle({ jsonrpc = "2.0", id = 2, method = "tools/list" }, deps())
		local t = resp.result.tools[1]
		assert_eq("breakpoint_add", t.name)
		assert_eq("string", t.inputSchema.properties.path.type)
		assert_eq("number", t.inputSchema.properties.line.type)
		assert_eq("path", t.inputSchema.required[1])
	end)

	it("tools/call 成功时把结果塞进 content", function()
		local resp = mcp.handle({
			jsonrpc = "2.0",
			id = 3,
			method = "tools/call",
			params = { name = "breakpoint_add", arguments = { path = "a.py", line = 2 } },
		}, deps())
		assert(resp.result.content[1].text:find("breakpoint_add", 1, true) ~= nil)
		assert_eq(nil, resp.result.isError)
	end)

	it("工具失败用 isError 回，而不是 jsonrpc error", function()
		local resp = mcp.handle({
			jsonrpc = "2.0",
			id = 4,
			method = "tools/call",
			params = { name = "boom" },
		}, deps())
		assert_eq(nil, resp.error)
		assert_eq(true, resp.result.isError)
		assert(resp.result.content[1].text:find("unsupported", 1, true) ~= nil)
	end)

	it("未知方法、坏请求、缺 name 都回标准错误码", function()
		assert_eq(-32601, mcp.handle({ jsonrpc = "2.0", id = 5, method = "nope" }, deps()).error.code)
		assert_eq(-32600, mcp.handle({ id = 6 }, deps()).error.code)
		assert_eq(
			-32602,
			mcp.handle({ jsonrpc = "2.0", id = 7, method = "tools/call", params = {} }, deps()).error.code
		)
	end)
end)
