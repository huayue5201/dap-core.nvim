-- dap-ext/jsonc.lua
-- jsonc（带注释、尾逗号的 JSON）→ 标准 JSON 文本。
-- 只做"去掉 VS Code 允许而 JSON 不允许的东西"，不重新实现解析器：
-- 结果仍然交给宿主/注入的 decoder。
--
-- 手写而不是找库：这里只有两个状态（在字符串里 / 不在），
-- 而且必须能在纯 Lua（无 nvim）下测试。

local M = {}

---@param text string
---@return string
function M.strip(text)
	if type(text) ~= "string" then
		return text
	end
	-- BOM
	text = text:gsub("^\239\187\191", "")

	local out = {}
	local i, n = 1, #text
	local in_string = false

	while i <= n do
		local c = text:sub(i, i)
		if in_string then
			if c == "\\" then
				-- 转义：连下一个字符一起原样输出（\" 不能当成字符串结束）
				out[#out + 1] = text:sub(i, i + 1)
				i = i + 2
			elseif c == '"' then
				in_string = false
				out[#out + 1] = c
				i = i + 1
			else
				out[#out + 1] = c
				i = i + 1
			end
		elseif c == '"' then
			in_string = true
			out[#out + 1] = c
			i = i + 1
		elseif c == "/" and text:sub(i + 1, i + 1) == "/" then
			-- 行注释：吃到行尾（保留换行，行号信息还看得见）
			local nl = text:find("\n", i, true)
			i = nl or (n + 1)
		elseif c == "/" and text:sub(i + 1, i + 1) == "*" then
			local close = text:find("*/", i + 2, true)
			i = close and (close + 2) or (n + 1)
		else
			out[#out + 1] = c
			i = i + 1
		end
	end

	return M.strip_trailing_commas(table.concat(out))
end

--- 去尾逗号：`,` 之后只剩空白就到 ] 或 }。同样只在字符串外生效
--- （用 gsub 做不到这点：字符串值里出现 `,\n]` 会被误伤，测试有覆盖）。
---@param text string
---@return string
function M.strip_trailing_commas(text)
	if type(text) ~= "string" then
		return text
	end
	local out = {}
	local i, n = 1, #text
	local in_string = false
	while i <= n do
		local c = text:sub(i, i)
		if in_string then
			if c == "\\" then
				out[#out + 1] = text:sub(i, i + 1)
				i = i + 2
			else
				if c == '"' then
					in_string = false
				end
				out[#out + 1] = c
				i = i + 1
			end
		elseif c == '"' then
			in_string = true
			out[#out + 1] = c
			i = i + 1
		elseif c == "," then
			local j = i + 1
			while j <= n and text:sub(j, j):match("%s") do
				j = j + 1
			end
			local nxt = text:sub(j, j)
			if nxt == "]" or nxt == "}" then
				i = i + 1 -- 丢掉这个逗号
			else
				out[#out + 1] = c
				i = i + 1
			end
		else
			out[#out + 1] = c
			i = i + 1
		end
	end
	return table.concat(out)
end

--- strip + 解码。decoder 必填（由调用方注入，避免 dap-ext 依赖 core 的全局状态）。
---@param text string
---@param decode fun(s:string):any
function M.decode(text, decode)
	if type(decode) ~= "function" then
		return nil, { code = "no_decoder", message = "jsonc.decode needs a decoder function" }
	end
	local ok, res = pcall(decode, M.strip(text))
	if not ok then
		return nil, { code = "decode_failed", message = tostring(res) }
	end
	return res
end

return M
