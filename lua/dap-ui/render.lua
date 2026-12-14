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
				by_key[key] = row
				table.insert(rows, row)
			end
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
	if phase == "stopped" then
		local st = s.stopped or {}
		return "⏸ " .. (st.reason or "paused")
	end
	if phase == "running" then
		return "▶ running"
	end
	if phase == "initializing" or phase == "configuring" then
		return "… " .. phase
	end
	return ""
end

return M
