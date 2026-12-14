-- dap-core/json.lua
-- JSON 的门面：默认用宿主提供的实现（Neovim 的 vim.json），可注入。
-- core 其余部分不直接碰 json —— 需要编解码的地方只有协议层与断点落盘。

local Err = require("dap-core.error")

local M = {}

local impl = {
	encode = nil,
	decode = nil,
}

---@param opts { encode:fun(v:any):string, decode:fun(s:string):any }?
function M.configure(opts)
	opts = opts or {}
	impl.encode = opts.encode
	impl.decode = opts.decode
end

local function default_encode()
	if impl.encode then
		return impl.encode
	end
	if vim and vim.json then
		return vim.json.encode
	end
	return nil
end

local function default_decode()
	if impl.decode then
		return impl.decode
	end
	if vim and vim.json then
		return vim.json.decode
	end
	return nil
end

function M.encode(value)
	local fn = default_encode()
	if not fn then
		return nil, Err.new("no_json", "no JSON encoder available; inject json.configure{ encode }")
	end
	local ok, res = pcall(fn, value)
	if not ok then
		return nil, Err.new("encode_failed", tostring(res))
	end
	return res
end

function M.decode(text)
	local fn = default_decode()
	if not fn then
		return nil, Err.new("no_json", "no JSON decoder available; inject json.configure{ decode }")
	end
	local ok, res = pcall(fn, text)
	if not ok then
		return nil, Err.new("decode_failed", tostring(res))
	end
	return res
end

return M
