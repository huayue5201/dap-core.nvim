-- dap-ui/views/memory.lua
-- 内存 section（替代 dap-memview 的最小形态）：读/写内存、翻页。
--
-- 和 examples/embedded 的演示用同一对 core.query（read_memory / write_memory），
-- 区别是这里直接连着真实会话，地址/长度可以用 prompt 改。

local M = {}

local state = {
	address = nil,
	count = 64,
	bytes = {}, -- { [offset] = byte }
	base = nil,
	hex = "",
	error = nil,
	loading = false,
	registered = false,
	cursor = nil,
}

local opts = { count = 64, bytes_per_row = 16 }

local function schedule(fn)
	if vim.in_fast_event() then
		vim.schedule(fn)
	else
		fn()
	end
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

--- 字节数组 → base64（DAP writeMemory.data 要求 base64）。
local function b64encode(bytes)
	local out = {}
	local i = 1
	while i <= #bytes do
		local a = bytes[i] or 0
		local b = bytes[i + 1] or 0
		local c = bytes[i + 2] or 0
		table.insert(out, B64:sub(math.floor(a / 4) + 1, math.floor(a / 4) + 1))
		table.insert(out, B64:sub((a % 4) * 16 + math.floor(b / 16) + 1, (a % 4) * 16 + math.floor(b / 16) + 1))
		if bytes[i + 1] then
			table.insert(out, B64:sub((b % 16) * 4 + math.floor(c / 64) + 1, (b % 16) * 4 + math.floor(c / 64) + 1))
		else
			table.insert(out, "=")
		end
		if bytes[i + 2] then
			table.insert(out, B64:sub(c % 64 + 1, c % 64 + 1))
		else
			table.insert(out, "=")
		end
		i = i + 3
	end
	return table.concat(out)
end

local function parse_address(text)
	if type(text) == "number" then
		return text
	end
	text = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
	if text:sub(1, 2):lower() == "0x" then
		return tonumber(text:sub(3), 16)
	end
	if text:match("^[0-9]+$") then
		return tonumber(text, 10)
	end
	return tonumber(text, 16)
end

--- 把 address 作为数字/hex 字符串传回 DAP（DAP 要求字符串）。
local function addr_text(addr)
	return type(addr) == "number" and string.format("0x%x", addr) or tostring(addr)
end

--- 读内存并更新 state。opts: { address?, count?, session_id?, on_done? }
function M.refresh(o)
	o = o or {}
	local core = require("dap-core")
	local address = o.address
	if address ~= nil then
		address = parse_address(address)
	end
	address = address or state.address
	if address == nil then
		state.error = "Give an address first (press a)"
		M.notify_changed()
		return false
	end
	state.address = address
	state.count = o.count or state.count or opts.count
	state.loading = true
	state.error = nil
	core.query("read_memory", {
		memory_reference = addr_text(address),
		count = state.count,
		offset = 0,
		session_id = o.session_id,
	}, function(err, body, extra)
		state.loading = false
		if err then
			state.error = tostring(err.message or err.code or err)
			state.bytes = {}
			state.hex = ""
		else
			extra = extra or {}
			state.bytes = {}
			state.base = address
			for i, b in ipairs(extra.bytes or (body and body.bytes) or {}) do
				state.bytes[i - 1] = b
			end
			state.hex = extra.hex or (body and body.hex) or ""
			if (extra.unreadable_bytes or (body and body.unreadable_bytes) or 0) > 0 then
				state.error = tostring(extra.unreadable_bytes or body.unreadable_bytes) .. " bytes unreadable"
			end
		end
		M.notify_changed()
		if o.on_done then
			o.on_done(state)
		end
	end)
	return true
end

--- 写内存：data 是字节数组（number[]）或十六进制串（"de ad be ef" / "deadbeef"）。
---@param address string|number
---@param data string|number[]|{data:string}
---@param opts { session_id?:string, on_done?:function }?
function M.write(address, data, o)
	o = o or {}
	local core = require("dap-core")
	local addr = parse_address(address)
	if not addr then
		return nil, { code = "invalid_address", message = "invalid address: " .. tostring(address) }
	end
	local payload
	if type(data) == "table" and type(data.data) == "string" then
		payload = data
	elseif type(data) == "table" then
		payload = { data = b64encode(data), offset = 0 }
	else
		local hex = tostring(data or ""):gsub("[^0-9a-fA-F]", "")
		if #hex % 2 ~= 0 then
			return nil, { code = "invalid_data", message = "hex string has odd length" }
		end
		local bytes = {}
		for i = 1, #hex, 2 do
			table.insert(bytes, tonumber(hex:sub(i, i + 1), 16))
		end
		payload = { data = b64encode(bytes), offset = 0 }
	end
	return core.query("write_memory", {
		memory_reference = addr_text(addr),
		offset = payload.offset or 0,
		data = payload.data,
		session_id = o.session_id,
	}, function(err, body)
		if o.on_done then
			o.on_done(err, body)
		end
		if not err and state.address == addr then
			M.refresh({ address = addr, session_id = o.session_id })
		end
	end)
end

local function rows()
	local out = {}
	if state.loading then
		out[1] = { id = "mem:loading", kind = "muted", text = "(reading memory…)", hl = "DapCoreMuted" }
		return out
	end
	if state.error and state.hex == "" then
		out[1] = { id = "mem:error", kind = "muted", text = "✕ " .. state.error, hl = "DapCoreError" }
		return out
	end
	if #state.hex == 0 then
		out[1] = { id = "mem:empty", kind = "muted", text = "(press a to enter an address)", hl = "DapCoreMuted" }
		return out
	end
	local per = opts.bytes_per_row
	local total = 0
	for _ in pairs(state.bytes) do
		total = total + 1
	end
	local i = 0
	while i < total do
		local addr = (state.base or 0) + i
		local hex, ascii = {}, {}
		for j = 0, per - 1 do
			local b = state.bytes[i + j]
			if b ~= nil then
				table.insert(hex, string.format("%02x", b))
				table.insert(ascii, (b >= 32 and b < 127) and string.char(b) or ".")
			else
				table.insert(hex, "  ")
			end
		end
		table.insert(out, {
			id = "mem:" .. string.format("%x", addr),
			kind = "memory",
			text = string.format("%08x  %-*s  %s", addr, per * 3 - 1, table.concat(hex, " "), table.concat(ascii)),
			hl = "DapCoreFrame",
			address = addr,
		})
		i = i + per
	end
	return out
end

local function ask(msg, default, cb)
	local ok, prompt = pcall(require, "dap-ui.prompt")
	if ok then
		prompt.open({
			title = msg,
			fields = { { key = "value", label = msg, kind = "text" } },
			values = { value = default or "" },
			on_submit = function(values)
				cb(values.value)
			end,
		})
		return
	end
	-- 没有 prompt（纯 Lua 测试）就退回 vim.fn.input
	schedule(function()
		cb(vim.fn.input(msg .. ": ", default or ""))
	end)
end

local function on_select(row, ctx)
	if row and row.address then
		state.cursor = row.address
		if ctx.panel and ctx.panel.open_file then
			-- 没有源码位置：把地址放进输出区，方便肉眼对照
			local p = ctx.panel
			if p.repl then
				p.repl(string.format("memory @ 0x%x", row.address))
			end
		end
	end
end

local function keys()
	return {
		r = function()
			M.refresh()
		end,
		a = function()
			local default = state.address and string.format("0x%x", state.address) or "0x0"
			ask("Address", default, function(text)
				if text and text ~= "" then
					M.refresh({ address = text })
				end
			end)
		end,
		w = function(row, ctx)
			local addr = state.cursor or (row and row.address) or state.address
			if not addr then
				return
			end
			ask("Write (hex or comma-separated bytes)", "", function(text)
				if not text or text == "" then
					return
				end
				-- 允许 "de ad"/"de,ad" 或 "dead"
				if text:match(",") then
					local bytes = {}
					for piece in text:gmatch("[^,]+") do
						local n = tonumber(piece:gsub("^%s+", ""):gsub("%s+$", ""), 16)
						if n then
							table.insert(bytes, n)
						end
					end
					M.write(addr, bytes)
				else
					M.write(addr, text)
				end
				if ctx and ctx.panel and ctx.panel.redraw then
					ctx.panel.redraw()
				end
			end)
		end,
	}
end

function M.notify_changed()
	if vim.in_fast_event() then
		vim.schedule(M.notify_changed)
		return
	end
	local ok, panel = pcall(require, "dap-ui.panel")
	if ok and panel and panel.redraw then
		pcall(panel.redraw)
	end
end

function M.register()
	if state.registered then
		return true
	end
	local ok, ui = pcall(require, "dap-ui")
	if not ok then
		return false
	end
	ui.register_section({
		name = "memory",
		title = "Memory",
		group = "right",
		rows = rows,
		on_select = on_select,
		keys = keys(),
	})
	state.registered = true
	return true
end

function M.setup(o)
	o = o or {}
	opts.count = o.count or opts.count
	if o.register ~= false then
		M.register()
	end
	return M
end

function M.hex()
	return state.hex
end

function M._reset()
	state.address, state.bytes, state.hex, state.error = nil, {}, "", nil
end

return M
