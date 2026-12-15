-- dap-ui/signs.lua
-- view 层：把 render 的行渲染成 extmark sign。
--
-- 设计取舍：
--   * 用 extmark 的 sign_text（0.10+）而不是 vim.fn.sign_place：sign 组是全局的、
--     按 buffer 清理要记账，extmark 用 namespace 一把清掉，且能顺便带 virt_text。
--   * 只往"已经加载过的 buffer"贴（默认），不为断点去 bufload 一堆文件；
--     想贴到所有断点文件可把 load_buffers 打开。
--   * 这个模块允许持有 nvim 状态（buffer 号、extmark id），因为它是投影；
--     但它不缓存断点真值——每次 refresh 都从 snapshot 重算。

local render = require("dap-ui.render")

local M = {}

local NS_NAME = "dap-ui-signs"
local ns = nil
local tracked = {}
local placed = {} -- bufnr -> { { mark = extmark_id, line, ids } }
local opts = {}

local function namespace()
	if not ns then
		ns = vim.api.nvim_create_namespace(NS_NAME)
	end
	return ns
end

local LOGICAL_HL = {
	verified = "DapCoreBreakpointVerified",
	pending = "DapCoreBreakpointPending",
	rejected = "DapCoreBreakpointRejected",
	error = "DapCoreBreakpointError",
	unsupported = "DapCoreBreakpointUnsupported",
	disabled = "DapCoreBreakpointDisabled",
	count = "DapCoreBreakpointCount",
	vtext = "DapCoreBreakpointVText",
	line = "DapCoreBreakpointLine",
	kind_column = "DapCoreBreakpointKindColumn",
	kind_function = "DapCoreBreakpointKindFunction",
	kind_data = "DapCoreBreakpointKindData",
	kind_instruction = "DapCoreBreakpointKindInstruction",
	kind_exception = "DapCoreBreakpointKindException",
}

local DEFAULTS = {
	DapCoreBreakpointVerified = { fg = "#98c379" },
	DapCoreBreakpointPending = { fg = "#e5c07b" },
	DapCoreBreakpointRejected = { fg = "#e06c75" },
	DapCoreBreakpointError = { fg = "#e06c75", bold = true },
	DapCoreBreakpointUnsupported = { fg = "#7f8c8d" },
	DapCoreBreakpointDisabled = { fg = "#5c6370" },
	DapCoreBreakpointCount = { fg = "#7f8c8d" },
	DapCoreBreakpointVText = { link = "Comment" },
	DapCoreBreakpointLine = { link = "Visual" },
	DapCoreBreakpointKindColumn = { fg = "#98c379" },
	DapCoreBreakpointKindFunction = { fg = "#56b6c2" },
	DapCoreBreakpointKindData = { fg = "#c678dd" },
	DapCoreBreakpointKindInstruction = { fg = "#d19a66" },
	DapCoreBreakpointKindException = { fg = "#e5c07b" },
}

local function normalize_hl_def(def)
	if type(def) == "string" then
		-- "#rrggbb" / "NvimGroup" 两种写法都支持
		if def:sub(1, 1) == "#" then
			return { fg = def }
		end
		return { link = def }
	end
	return def
end

local function define_hl(explicit)
	-- 先铺默认（default=true：用户自己 :hi 定义过的组不覆盖）
	for group, def in pairs(DEFAULTS) do
		vim.api.nvim_set_hl(0, group, vim.tbl_extend("force", { default = true }, def))
	end
	-- setup 里显式传的 highlights 强制生效（支持逻辑名或完整组名）
	for key, def in pairs(explicit or {}) do
		local group = LOGICAL_HL[key] or key
		vim.api.nvim_set_hl(0, group, normalize_hl_def(def))
	end
end

local function line_hl_opts()
	local lh = opts.line_highlight
	if lh == nil or lh == false then
		return nil
	end
	if lh == true then
		return { hl = "DapCoreBreakpointLine", priority = nil }
	end
	if type(lh) == "table" then
		if lh.enabled == false then
			return nil
		end
		return { hl = lh.hl or lh.group or "DapCoreBreakpointLine", priority = tonumber(lh.priority) }
	end
	return nil
end

function M.setup(o)
	opts = o or {}
	M._line_hl = nil
	render.configure({
		icons = opts.icons,
		priority = opts.priority,
		kind_hl = opts.kind_hl or (opts.highlights and nil),
		vtext = opts.vtext,
	})
	define_hl(opts.highlights)
	if vim and vim.api then
		M._line_hl = line_hl_opts()
	end
end

local function buf_for(path)
	if type(path) ~= "string" or path == "" then
		return nil
	end
	local bufnr = vim.fn.bufnr(path) -- 已加载/已打开才有意义
	if bufnr == -1 then
		if not opts.load_buffers then
			return nil
		end
		bufnr = vim.fn.bufadd(path)
		vim.fn.bufload(bufnr)
	end
	if not vim.api.nvim_buf_is_valid(bufnr) then
		return nil
	end
	return bufnr
end

--- 清掉所有贴过的 sign。只碰我们自己贴过的 buffer，不扫全世界。
function M.clear()
	if vim.in_fast_event() then
		vim.schedule(M.clear)
		return
	end
	if not ns then
		return
	end
	for bufnr in pairs(tracked) do
		if vim.api.nvim_buf_is_valid(bufnr) then
			vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
		end
	end
	tracked = {}
	placed = {}
end

--- 刚贴上去的 sign 行（行号漂移对账用；mark 是 extmark id，行编辑时 nvim 会带着它移动）。
function M.placed(bufnr)
	return placed[bufnr]
end

--- 当前 extmark 的行（0-based）。
function M.position(bufnr, mark)
	if not ns or not bufnr or not mark then
		return nil
	end
	local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, bufnr, ns, mark, {})
	if not ok or not pos or #pos == 0 then
		return nil
	end
	return pos
end

--- 用 core 的断点列表重绘。
---@param list table[] core.snapshot().breakpoints.list
function M.apply(list)
	M.clear()
	local rows = render.breakpoint_rows(list)
	local hl = {}
	local by_id = {}
	for _, bp in ipairs(list or {}) do
		by_id[bp.id] = bp
	end

	for _, row in ipairs(rows) do
		local bufnr = buf_for(row.path)
		if bufnr then
			local chunks = {}
			local label = render.count_label(row)
			if label then
				chunks[#chunks + 1] = { label, "DapCoreBreakpointCount" }
			end
			for _, id in ipairs(row.ids or {}) do
				local bp = by_id[id]
				local vt = bp and render.breakpoint_vtext(bp)
				if vt then
					chunks[#chunks + 1] = { " " .. vt, "DapCoreBreakpointVText" }
				end
			end
			local virt_text = (#chunks > 0) and chunks or nil
			local line_hl = M._line_hl or line_hl_opts()
			local ok, mark = pcall(vim.api.nvim_buf_set_extmark, bufnr, namespace(), row.line - 1, 0, {
				sign_text = row.text,
				sign_hl_group = row.hl,
				priority = row.priority,
				line_hl_group = line_hl and line_hl.hl or nil,
				virt_text = virt_text,
				virt_text_pos = virt_text and "eol" or nil,
			})
			if ok then
				tracked[bufnr] = true
				placed[bufnr] = placed[bufnr] or {}
				table.insert(placed[bufnr], { mark = mark, line = row.line, ids = row.ids })
				hl[row.hl] = true
				local ok_drift, drift = pcall(require, "dap-ui.drift")
				if ok_drift then
					drift.touch(bufnr)
				end
			end
		end
	end
end
return M
