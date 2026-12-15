-- dap-ui/render.lua
-- 纯函数层：core 的纯数据 → 渲染指令表。
--
-- 不变量：
--   * 这个文件里没有 vim、没有 buffer、没有窗口，可以在 luajit 里跑快照测试；
--   * 输出是数据（行/文本/高亮组/优先级），由 view 层决定怎么贴到屏幕上；
--   * 同一行多个断点合成一个 sign，附带数量，而不是叠一堆 sign 抢位置。

local M = {}

-- 状态 → 符号。顺序即"注意力优先级"：越高越需要用户看。
M.SIGN = {
	unsupported = { text = "⊘", hl = "DapCoreBreakpointUnsupported", priority = 50, rank = 5 },
	error = { text = "!", hl = "DapCoreBreakpointError", priority = 40, rank = 4 },
	rejected = { text = "✕", hl = "DapCoreBreakpointRejected", priority = 30, rank = 3 },
	verified = { text = "●", hl = "DapCoreBreakpointVerified", priority = 20, rank = 2 },
	pending = { text = "◐", hl = "DapCoreBreakpointPending", priority = 10, rank = 1 },
	disabled = { text = "○", hl = "DapCoreBreakpointDisabled", priority = 5, rank = 0 },
}

M.DEFAULT_STATUS = "pending"

-- 断点类型 → 颜色（只影响"有位置"的断点共处一行时的区分；符号仍由状态决定，
-- 所以形状看状态、颜色看类型：source 用状态色，其余类型用自己的颜色）。
M.KIND_HL = {
	column = "DapCoreBreakpointKindColumn",
	["function"] = "DapCoreBreakpointKindFunction",
	data = "DapCoreBreakpointKindData",
	instruction = "DapCoreBreakpointKindInstruction",
	exception = "DapCoreBreakpointKindException",
}

--- 断点是否可定位到源码行（只有位置型断点才有 sign）。
---@param bp table
---@return string? path, integer? line, integer? column
function M.bp_location(bp)
	local p = bp.payload or {}
	local source = p.source
	local path = type(source) == "table" and source.path or nil
	if type(path) ~= "string" then
		return nil
	end
	if type(p.line) ~= "number" then
		return nil
	end
	return path, p.line, type(p.column) == "number" and p.column or nil
end

--- 展示用状态：enabled 是用户意图，优先于 adapter 反馈。
---@param bp table
---@return string
function M.bp_status(bp)
	if bp.enabled == false then
		return "disabled"
	end
	return bp.status or M.DEFAULT_STATUS
end

--- 断点列表 → 按 (path, line) 分组的 sign 行。
---@param list table[] store 的 snapshot.breakpoints.list
---@return table[] rows { path, line, column, count, status, text, hl, priority, ids }
function M.breakpoint_rows(list)
	local rows, by_key = {}, {}
	for _, bp in ipairs(list or {}) do
		local path, line, column = M.bp_location(bp)
		if path then
			local key = path .. "\0" .. tostring(line)
			local row = by_key[key]
			local status = M.bp_status(bp)
			local spec = M.SIGN[status] or M.SIGN[M.DEFAULT_STATUS]
			if not row then
				row = {
					path = path,
					line = line,
					column = column,
					count = 0,
					status = status,
					text = spec.text,
					hl = spec.hl,
					priority = spec.priority,
					rank = spec.rank,
					ids = {},
				}
				row.kinds = {}
				row.kind = bp.kind or "source"
				by_key[key] = row
				table.insert(rows, row)
			end
			row.kinds[bp.kind or "source"] = true
			row.count = row.count + 1
			table.insert(row.ids, bp.id)
			if column and (not row.column or column < row.column) then
				row.column = column
			end
			-- 一行多个断点时取最需要注意的那个状态
			if spec.rank > row.rank then
				row.status, row.text, row.hl, row.priority, row.rank =
					status, spec.text, spec.hl, spec.priority, spec.rank
			end
		end
	end

	for _, row in ipairs(rows) do
		local only = nil
		for k in pairs(row.kinds) do
			if only then
				only = nil
				break
			end
			only = k
		end
		-- 同一行只有一种"非 source"类型时用该类型的颜色；混在一起就退回状态色
		if only and M.KIND_HL[only] then
			row.kind = only
			row.hl = M.KIND_HL[only]
			row.status_hl = (M.SIGN[row.status] or M.SIGN[M.DEFAULT_STATUS]).hl
		end
	end

	table.sort(rows, function(a, b)
		if a.path ~= b.path then
			return a.path < b.path
		end
		return a.line < b.line
	end)
	return rows
end

--- 同行多断点的提示（虚拟文本），单断点返回 nil。
---@param row table
---@return string?
function M.count_label(row)
	if row and (row.count or 0) > 1 then
		return "×" .. row.count
	end
	return nil
end

local function short_text(s, max)
	s = tostring(s):gsub("\n", " ")
	if max and #s > max then
		s = s:sub(1, max - 1) .. "…"
	end
	return s
end

--- 断点行尾提示（条件 / 命中条件 / 日志消息 / 命中次数）。
---@param bp table
---@return string?
function M.breakpoint_vtext(bp)
	local p = type(bp) == "table" and (bp.payload or {}) or {}
	local parts = {}
	if bp.enabled ~= false then
		if p.condition ~= nil and tostring(p.condition) ~= "" then
			parts[#parts + 1] = "cond: " .. short_text(p.condition, 32)
		end
		if p.hit_condition ~= nil and tostring(p.hit_condition) ~= "" then
			parts[#parts + 1] = "hit: " .. short_text(p.hit_condition, 16)
		end
		if p.log_message ~= nil and tostring(p.log_message) ~= "" then
			parts[#parts + 1] = "log: " .. short_text(p.log_message, 32)
		end
	end
	if type(bp.hit_count) == "number" and bp.hit_count > 0 then
		parts[#parts + 1] = "×" .. tostring(bp.hit_count)
	end
	if #parts == 0 then
		return nil
	end
	return table.concat(parts, " · ")
end

--- stopped 行的高亮指令。
---@param frame { path:string?, line:integer? }?
---@return table? { path, line, hl }
function M.stopped_row(frame)
	if type(frame) ~= "table" then
		return nil
	end
	local path = frame.path or (type(frame.source) == "table" and frame.source.path) or nil
	local line = frame.line
	if type(path) ~= "string" or type(line) ~= "number" then
		return nil
	end
	return { path = path, line = line, hl = "DapCoreStoppedLine" }
end

--- 状态栏片段：纯文本，UI 只负责放进 statusline。
---@param snap table core.snapshot()
---@return string
function M.status_text(snap)
	local s = snap and snap.sessions and snap.sessions[1]
	if not s then
		return ""
	end
	local phase = s.phase or "idle"
	local base = ""
	if phase == "stopped" then
		local st = s.stopped or {}
		base = "⏸ " .. (st.reason or "paused")
	elseif phase == "running" then
		base = "▶ running"
	elseif phase == "initializing" or phase == "configuring" then
		base = "… " .. phase
	end
	if base == "" then
		return ""
	end
	if type(s.name) == "string" and s.name ~= "" then
		return base .. " · " .. s.name
	end
	return base
end

return M
