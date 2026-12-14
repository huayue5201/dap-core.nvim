-- tests/json_lite.lua
-- 测试用的最小 JSON 编解码器：luajit 下没有 vim.json，
-- 而 core 的落盘路径必须能在纯 Lua 下验证（注入 json.configure 即此用途）。

local M = {}

local ESC = {
	['"'] = '\\"',
	["\\"] = "\\\\",
	["\n"] = "\\n",
	["\r"] = "\\r",
	["\t"] = "\\t",
}

local function is_array(t)
	local n = 0
	for k in pairs(t) do
		if type(k) ~= "number" then
			return false
		end
		n = n + 1
	end
	return n == #t
end

local function enc(v, out)
	local tv = type(v)
	if tv == "nil" then
		table.insert(out, "null")
	elseif tv == "boolean" then
		table.insert(out, v and "true" or "false")
	elseif tv == "number" then
		table.insert(out, string.format("%.14g", v))
	elseif tv == "string" then
		table.insert(out, '"' .. v:gsub('[%c"\\]', function(c)
			return ESC[c] or string.format("\\u%04x", c:byte())
		end) .. '"')
	elseif tv == "table" then
		if is_array(v) then
			table.insert(out, "[")
			for i, item in ipairs(v) do
				if i > 1 then
					table.insert(out, ",")
				end
				enc(item, out)
			end
			table.insert(out, "]")
		else
			table.insert(out, "{")
			local first = true
			for k, item in pairs(v) do
				if not first then
					table.insert(out, ",")
				end
				first = false
				enc(tostring(k), out)
				table.insert(out, ":")
				enc(item, out)
			end
			table.insert(out, "}")
		end
	else
		error("cannot encode " .. tv)
	end
end

function M.encode(v)
	local out = {}
	enc(v, out)
	return table.concat(out)
end

function M.decode(s)
	local i = 1
	local function skip()
		while i <= #s and s:sub(i, i):match("%s") do
			i = i + 1
		end
	end
	local parse_value
	local function parse_string()
		i = i + 1 -- opening quote
		local buf = {}
		while i <= #s do
			local c = s:sub(i, i)
			if c == '"' then
				i = i + 1
				return table.concat(buf)
			elseif c == "\\" then
				local n = s:sub(i + 1, i + 1)
				if n == "u" then
					local code = tonumber(s:sub(i + 2, i + 5), 16)
					table.insert(buf, code and utf8 and utf8.char(code) or "?")
					i = i + 6
				else
					local map = { n = "\n", t = "\t", r = "\r", b = "\b", f = "\f" }
					table.insert(buf, map[n] or n)
					i = i + 2
				end
			else
				table.insert(buf, c)
				i = i + 1
			end
		end
		error("unterminated string")
	end
	local function parse_number()
		local start = i
		while i <= #s and s:sub(i, i):match("[%-%+%d%.eE]") do
			i = i + 1
		end
		return tonumber(s:sub(start, i - 1))
	end
	function parse_value()
		skip()
		local c = s:sub(i, i)
		if c == "{" then
			i = i + 1
			local obj = {}
			skip()
			if s:sub(i, i) == "}" then
				i = i + 1
				return obj
			end
			while true do
				skip()
				local key = parse_string()
				skip()
				i = i + 1 -- colon
				obj[key] = parse_value()
				skip()
				local d = s:sub(i, i)
				i = i + 1
				if d == "}" then
					return obj
				end
			end
		elseif c == "[" then
			i = i + 1
			local arr = {}
			skip()
			if s:sub(i, i) == "]" then
				i = i + 1
				return arr
			end
			while true do
				table.insert(arr, parse_value())
				skip()
				local d = s:sub(i, i)
				i = i + 1
				if d == "]" then
					return arr
				end
			end
		elseif c == '"' then
			return parse_string()
		elseif s:sub(i, i + 3) == "true" then
			i = i + 4
			return true
		elseif s:sub(i, i + 4) == "false" then
			i = i + 5
			return false
		elseif s:sub(i, i + 3) == "null" then
			i = i + 4
			return nil
		else
			return parse_number()
		end
	end
	local v = parse_value()
	return v
end

return M
