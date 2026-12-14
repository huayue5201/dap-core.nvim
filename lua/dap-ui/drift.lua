-- dap-ui/drift.lua
-- 断点行号对账：buffer 里插/删行后，core 里的行号不会自己变，要跟着走。
--
-- 不解析 diff、也不靠 extmark 存活：on_lines 直接给 (firstline, lastline, new_lastline)，
-- 用和 nvim extmark 相同的规则把"我们记着的行号"平移一下，去抖后 patch 回 store。
-- 这样即使中途 signs.apply 重新贴了一遍 sign，也不会把偏移量冲掉。

local M = {}

local opts = { enabled = true, debounce = 150 }
local timers = {}
local attached = {}
local pending = {} -- bufnr -> { [bp_id] = line }

function M.setup(o)
	opts = o or opts
end

local function apply_shift(line, firstline, lastline, new_lastline)
	local delta = new_lastline - lastline
	if delta == 0 then
		return line -- 行内编辑，行数没变
	end
	if delta > 0 then
		-- 在 firstline 处插入了 delta 行
		if line > firstline then
			return line + delta
		end
		return line
	end
	-- 删除了行 [firstline, lastline)
	if line > lastline then
		return line + delta
	end
	if line > firstline then
		return firstline + 1
	end
	return line
end

local function sync_from_signs(bufnr)
	local ok, signs = pcall(require, "dap-ui.signs")
	if not ok then
		return
	end
	local rows = signs.placed(bufnr)
	if not rows then
		return
	end
	pending[bufnr] = pending[bufnr] or {}
	for _, row in ipairs(rows) do
		for _, id in ipairs(row.ids or {}) do
			pending[bufnr][id] = pending[bufnr][id] or row.line
		end
	end
end

local function flush(bufnr)
	timers[bufnr] = nil
	local map = pending[bufnr]
	if not map then
		return 0
	end
	pending[bufnr] = nil
	if not vim.api.nvim_buf_is_valid(bufnr) then
		return 0
	end
	local core = require("dap-core")
	local live = {}
	for _, bp in ipairs(core.snapshot().breakpoints.list) do
		live[bp.id] = bp.payload and bp.payload.line or nil
	end
	local moved = 0
	for id, line in pairs(map) do
		if live[id] and live[id] ~= line then
			local ok, err = core.apply({ type = "breakpoint.patch", id = id, payload = { line = line } })
			if ok then
				moved = moved + 1
			end
			_ = err
		end
	end
	return moved
end

--- 把一个 buffer 上的断点行号对回 core 断点（按 extmark 当前行做一次全量核对）。
function M.reconcile(bufnr)
	local core = require("dap-core")
	local ok, signs = pcall(require, "dap-ui.signs")
	if not ok then
		return 0
	end
	local rows = signs.placed(bufnr)
	if not rows or #rows == 0 then
		return 0
	end
	local moved = 0
	for _, row in ipairs(rows) do
		local pos = signs.position(bufnr, row.mark)
		if pos then
			local line = pos[1] + 1
			if line ~= row.line then
				moved = moved + 1
				for _, id in ipairs(row.ids or {}) do
					core.apply({ type = "breakpoint.patch", id = id, payload = { line = line } })
				end
			end
		end
	end
	return moved
end

--- 订阅 buffer 的行变更（幂等；buffer 销毁时自动 detach）。
function M.touch(bufnr)
	if not opts.enabled or not bufnr or attached[bufnr] then
		return
	end
	if not (vim and vim.api and vim.api.nvim_buf_is_valid and vim.api.nvim_buf_is_valid(bufnr)) then
		return
	end
	sync_from_signs(bufnr)
	attached[bufnr] = true
	vim.api.nvim_buf_attach(bufnr, false, {
		on_lines = function(_, _, _, firstline, lastline, new_lastline)
			local map = pending[bufnr] or {}
			pending[bufnr] = map
			for id, line in pairs(map) do
				map[id] = apply_shift(line, firstline, lastline, new_lastline)
			end
			if timers[bufnr] then
				return
			end
			timers[bufnr] = vim.defer_fn(function()
				pcall(flush, bufnr)
				if timers[bufnr] == nil then
					-- 刷新后以新的 sign 行为基准（避免重复平移）
					pending[bufnr] = nil
				end
			end, opts.debounce)
		end,
		on_detach = function()
			attached[bufnr] = nil
			pending[bufnr] = nil
			timers[bufnr] = nil
		end,
	})
end

function M._reset()
	for bufnr, timer in pairs(timers) do
		pcall(function()
			vim.fn.timer_stop(timer)
		end)
		timers[bufnr] = nil
	end
	attached = {}
	pending = {}
end

return M
