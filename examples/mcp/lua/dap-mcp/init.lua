-- examples/mcp/lua/dap-mcp/init.lua
-- 把 dap-ai 的工具表翻译成 MCP（Model Context Protocol）server。
--
-- 这一层故意很小：MCP 的消息处理是纯函数（M.handle），IO 只有 M.serve 里的
-- 一个 while 循环。所以它能在测试里跑，不需要真的连模型。
--
-- 启动（在 MCP 客户端里配置）：
--   nvim --headless -u NONE --cmd 'set rtp+=~/path/to/dap-core.nvim' \
--        -l examples/mcp/server.lua
--
-- 设计边界：这里只暴露"读快照 + 调意图"。不暴露任意 Lua、不暴露文件读写。

local M = {}

M.PROTOCOL_VERSION = "2024-11-05"
M.SERVER_INFO = { name = "dap-core", version = "0.1.0" }

local function ok(id, result)
	return { jsonrpc = "2.0", id = id, result = result }
end

local function fail(id, code, message)
	return { jsonrpc = "2.0", id = id, error = { code = code, message = message } }
end

--- MCP 的 tools/list 结果：name + description + inputSchema
---@param tools function dap-ai 的 tools()（注入以便测试）
function M.tool_list(tools)
	local out = {}
	for _, t in ipairs(tools) do
		local props, required = {}, {}
		for _, p in ipairs(t.params or {}) do
			props[p.name] = { type = p.type == "integer" and "number" or (p.type or "string"), description = p.desc }
			if p.required then
				table.insert(required, p.name)
			end
		end
		table.insert(out, {
			name = t.name,
			description = t.desc,
			inputSchema = { type = "object", properties = props, required = required },
		})
	end
	return { tools = out }
end

--- MCP tools/call 的参数是 { name, arguments }；dap-ai 要的是 (name, args)
local function call_result(result, err)
	if err then
		-- MCP 约定：工具失败把 isError 置真，而不是 jsonrpc error（模型能看到原因）
		return {
			content = { { type = "text", text = tostring(err.code or "") .. ": " .. tostring(err.message or err) } },
			isError = true,
		}
	end
	local text
	if type(result) == "string" then
		text = result
	elseif vim and vim.inspect then
		text = vim.inspect(result)
	else
		text = require("dap-core.json").encode(result)
	end
	return { content = { { type = "text", text = text } } }
end

--- 纯函数：一条 JSON-RPC 请求 → 一条响应（通知返回 nil）。
---@param req table
---@param deps { tools:function, call:function, context:function?, log:function? }
---@return table|nil
function M.handle(req, deps)
	if type(req) ~= "table" or req.jsonrpc ~= "2.0" then
		return fail(req and req.id, -32600, "invalid request")
	end
	local method = req.method
	local id = req.id
	if method == nil then
		return nil -- 响应（我们不主动发请求）
	end
	if id == nil then
		-- 通知：初始化完成、取消等，都不回
		return nil
	end
	if method == "initialize" then
		return ok(id, {
			protocolVersion = M.PROTOCOL_VERSION,
			capabilities = { tools = {} },
			serverInfo = M.SERVER_INFO,
		})
	end
	if method == "ping" then
		return ok(id, {})
	end
	if method == "tools/list" then
		return ok(id, M.tool_list(deps.tools()))
	end
	if method == "tools/call" then
		local p = req.params or {}
		if type(p.name) ~= "string" then
			return fail(id, -32602, "params.name is required")
		end
		local result, err = deps.call(p.name, p.arguments or {})
		return ok(id, call_result(result, err))
	end
	if method == "dap/context" then
		-- 非标准扩展：直接要一段"当前现场"文本，跳过一次工具调用
		local text = deps.context and deps.context() or ""
		return ok(id, { content = { { type = "text", text = text } } })
	end
	return fail(id, -32601, "method not found: " .. tostring(method))
end

--- stdio 循环：一行一条 JSON。错误只记日志，绝不退出进程。
---@param opts { read:function?, write:function?, deps:table, log:function? }
function M.serve(opts)
	local read = opts.read or function()
		return io.read("*l")
	end
	local write = opts.write or function(s)
		io.write(s, "\n")
		io.flush()
	end
	local log = opts.log or function(msg)
		io.stderr:write("[dap-mcp] " .. msg .. "\n")
	end
	while true do
		local line = read()
		if not line then
			return
		end
		if line ~= "" then
			local decode = require("dap-core.json").decode
			local parsed, body = pcall(decode, line)
			local resp
			if not parsed then
				resp = fail(nil, -32700, "parse error")
			else
				local ok2, out = pcall(M.handle, body, opts.deps)
				if ok2 then
					resp = out
				else
					log("handler error: " .. tostring(out))
					resp = fail(body and body.id, -32603, "internal error")
				end
			end
			if resp then
				local encode = require("dap-core.json").encode
				write(encode(resp))
			end
		end
	end
end

return M
