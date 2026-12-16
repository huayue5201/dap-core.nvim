-- dap-core/log.lua
-- 线日志（wire log）：协议层收发的**原始 JSON 文本** + core 自己的诊断信息。
--
-- 为什么需要它：adapter 不守规范时，唯一的证据就是线上一来一回的原文。
-- 日志必须能脱离 UI 使用（`:DapShowLog` 是 UI 的事），所以这里是纯模块：
--   * 环形缓冲（`tail(n)`）供 UI/AI 直接读，进程内可控内存；
--   * 可选落文件（`path`），崩溃后还能看；
--   * 关闭时是零成本（每次调用先查 enabled）。
--
-- 契约：日志永不抛异常、永不阻塞用户操作。

local M = {}

local MAX_RING = 500
local LEVELS = { error = 1, warn = 2, info = 3, debug = 4 }

local state = {
	enabled = false,
	level = "info",
	wire = false,
	path = nil,
	sink = nil,
	ring = {},
	ring_pos = 0,
	seq = 0,
}

local function stamp()
	local ms = os.time() % 1000
	return string.format("%s.%03d", os.date("%H:%M:%S"), ms)
end

local function should_write(level)
	if not state.enabled then
		return false
	end
	return (LEVELS[level] or 3) <= (LEVELS[state.level] or 3)
end

local function remember(line)
	state.seq = state.seq + 1
	local ring = state.ring
	local total = #ring
	if total < MAX_RING then
		ring[total + 1] = line
		state.ring_pos = total + 1
	else
		local pos = state.ring_pos % MAX_RING + 1
		ring[pos] = line
		state.ring_pos = pos
	end
	if state.sink then
		pcall(state.sink, line)
	end
	if state.path then
		local f = io.open(state.path, "a")
		if f then
			f:write(line, "\n")
			f:close()
		end
	end
end

---@param opts { enabled:boolean?, level:string?, wire:boolean?, path:string?, sink:fun(line:string)? }
function M.configure(opts)
	if opts == nil then
		state.enabled = false
		state.wire = false
		return
	end
	state.enabled = opts.enabled ~= false
	state.level = opts.level or "info"
	state.wire = opts.wire == true or state.level == "debug"
	state.path = opts.path
	state.sink = opts.sink
end

function M.enabled()
	return state.enabled
end

function M.level()
	return state.level
end

--- 诊断信息（不依赖协议）
---@param level string? "info"|"debug"|"warn"|"error"
function M.write(level, fmt, ...)
	if level == nil or LEVELS[level] == nil then
		fmt, level = level, "info"
	end
	if not should_write(level) then
		return
	end
	local msg = select("#", ...) > 0 and string.format(fmt, ...) or tostring(fmt)
	remember(string.format("[%s] %-5s %s", stamp(), level:upper(), msg))
end

--- 线协议原文。direction: "→" 发出 / "←" 收到
function M.wire(direction, text)
	if not state.enabled or not state.wire then
		return
	end
	remember(string.format("[%s] %s %s", stamp(), direction, text))
end

--- 最近 n 行（默认全部环内内容）
function M.tail(n)
	local ring = state.ring
	local total = #ring
	if total == 0 then
		return {}
	end
	if n == nil or n >= total then
		n = total
	end
	local out = {}
	if total < MAX_RING then
		local start = total - n + 1
		for i = start, total do
			out[#out + 1] = ring[i]
		end
		return out
	end
	local oldest = state.ring_pos % total + 1
	for k = 0, n - 1 do
		local idx = (oldest - 1 + k) % total + 1
		out[#out + 1] = ring[idx]
	end
	return out
end

function M.clear()
	state.ring = {}
	state.ring_pos = 0
end

--- 仅供测试
function M._state()
	return state
end

return M
