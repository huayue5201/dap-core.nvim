-- examples/embedded: 一个只依赖公开 API 的嵌入式插件骨架
--
-- 它演示"core 提供基础设施，第三方插件做内容"：
--   * RTT：订阅 adapter 的自定义事件 probe-rs-rtt-data → 按通道路由到 dap-ui 命名流窗口
--   * 内存：注册一个面板 section（dap-ui.register_section），内容来自 core.query("read_memory")
--   * 写内存：core.query("write_memory")（DAP 的 data 是 base64）
--   * 不 require 任何 dap-core 内部模块，不改 core 一行
local core = require("dap-core")

local M = {}

local state = {
	mem = {}, -- 最近一次读内存结果 [{ address, bytes, hex }]
	streams = {}, -- 通道号 → 流名
}

-- ── base64（只为了拼 writeMemory 的 data 字段）─────────────────────────────
local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local function b64encode(bytes)
	local out = {}
	local i = 1
	while i <= #bytes do
		local b1, b2, b3 = bytes[i], bytes[i + 1], bytes[i + 2]
		local n = (b1 or 0) * 65536 + (b2 or 0) * 256 + (b3 or 0)
		out[#out + 1] = B64:sub(math.floor(n / 262144) % 64 + 1, math.floor(n / 262144) % 64 + 1)
		out[#out + 1] = B64:sub(math.floor(n / 4096) % 64 + 1, math.floor(n / 4096) % 64 + 1)
		out[#out + 1] = b2 and B64:sub(math.floor(n / 64) % 64 + 1, math.floor(n / 64) % 64 + 1) or "="
		out[#out + 1] = b3 and B64:sub(n % 64 + 1, n % 64 + 1) or "="
		i = i + 3
	end
	return table.concat(out)
end

M.b64encode = b64encode

--- patch 文本里的 hex（"0x12 34 ab" / "1234ab"）→ 字节数组
function M.hex_to_bytes(text)
	local hex = tostring(text or ""):gsub("0[xX]", ""):gsub("[^%x]", "")
	if #hex % 2 == 1 then
		hex = hex .. "0"
	end
	local out = {}
	for i = 1, #hex, 2 do
		out[#out + 1] = tonumber(hex:sub(i, i + 1), 16)
	end
	return out
end

--- probe-rs 的 rtt-data 事件体 → { channel, text }
--- data 可能是字符串，也可能是字节数组（不同版本/不同 adapter 都有）
function M.rtt_event(body)
	body = body or {}
	local data = body.data or body.output or ""
	local text
	if type(data) == "table" and data[1] ~= nil then
		local chars = {}
		for _, b in ipairs(data) do
			chars[#chars + 1] = string.char(b % 256)
		end
		text = table.concat(chars)
	else
		text = tostring(data)
	end
	local channel = body.channel or body.channelNumber or body.channel_number or 0
	return tonumber(channel) or 0, text
end

--- RTT 通道 → 命名流（默认 "rtt:<channel>"，可用 opts.channel_names 改名）
function M.stream_for(channel)
	if state.streams[channel] then
		return state.streams[channel]
	end
	local name = "rtt:" .. tostring(channel)
	state.streams[channel] = name
	return name
end

--- 路由一条 RTT 事件（core.on("session.event.probe-rs-rtt-data") 的 body）。
function M.on_rtt(body, opts)
	opts = opts or {}
	local channel, text = M.rtt_event(body)
	if text == "" then
		return false
	end
	local name = M.stream_for(channel)
	local ui = require("dap-ui")
	ui.streams.append(name, text, {
		auto_open = opts.auto_open ~= false,
		title = "RTT " .. tostring(channel),
		height = opts.height,
	})
	return true
end

-- ── 内存 section ────────────────────────────────────────────────────────────
function M.memory_rows(st, _snap)
	local rows = {}
	local mem = st.memory or state.mem
	if #mem == 0 then
		rows[1] = {
			id = "mem:empty",
			kind = "muted",
			depth = 0,
			text = "(no memory read yet; press r to re-read last address)",
			hl = "DapCoreMuted",
		}
		return rows
	end
	for i, m in ipairs(mem) do
		rows[#rows + 1] = {
			id = "mem:" .. tostring(i),
			kind = "memory",
			depth = 0,
			text = string.format("%s  %s", tostring(m.address), tostring(m.hex or "")),
			hl = "DapCoreConsole",
			node = m,
			section = "memory",
		}
	end
	return rows
end

--- 读内存并刷新 section（rows 通过 snapshot 里的 "memory" 字段？不——这里用模块状态，
--- 刷新走 dap-ui 的 redraw，最简单的是把结果挂到 state 上并让 section 的 rows 读它）。
function M.read_memory(address, count, cb)
	count = count or 16
	core.query(
		"read_memory",
		{ memory_reference = tostring(address), offset = 0, count = count },
		function(err, body, extra)
			if err then
				if cb then
					cb(err)
				end
				return
			end
			local entry = { address = tostring(address), bytes = extra and extra.bytes, hex = extra and extra.hex }
			-- 同一地址重读就替换，否则追加
			local replaced = false
			for i, m in ipairs(state.mem) do
				if m.address == entry.address then
					state.mem[i] = entry
					replaced = true
					break
				end
			end
			if not replaced then
				table.insert(state.mem, entry)
			end
			if cb then
				cb(nil, entry)
			end
		end
	)
end

--- 写内存（data 是 hex 字符串或字节数组）。
function M.write_memory(address, data, cb)
	local bytes = type(data) == "table" and data or M.hex_to_bytes(data)
	core.query("write_memory", {
		memory_reference = tostring(address),
		offset = 0,
		data = b64encode(bytes),
	}, function(err, body)
		if cb then
			cb(err, body)
		end
	end)
end

--- 装好：RTT 事件订阅 + 内存 section。
---@param opts { auto_open_stream:boolean?, height:integer?, section_group:string? }?
function M.setup(opts)
	opts = opts or {}
	core.on("session.event.probe-rs-rtt-data", function(body)
		M.on_rtt(body, { auto_open = opts.auto_open_stream ~= false, height = opts.height })
	end)
	local ui = require("dap-ui")
	ui.register_section({
		name = "memory",
		title = "Memory",
		group = opts.section_group or "right",
		rows = M.memory_rows,
		keys = {
			r = function()
				local last = state.mem[#state.mem]
				if last then
					M.read_memory(last.address, last.bytes and #last.bytes or 16)
				end
			end,
			w = function(row)
				if row and row.node then
					require("dap-ui.prompt").open({
						title = "Write memory " .. tostring(row.node.address),
						fields = { { key = "data", label = "hex" } },
						values = { data = "" },
						on_submit = function(values)
							if values.data and values.data ~= "" then
								M.write_memory(row.node.address, values.data)
							end
						end,
					})
				end
			end,
		},
	})
	return M
end

return M
