-- dap-ui/dapview.lua
-- nvim-dap-view 风格的单一窗口界面：
--   * 一个底部（可配左/右/上）窗口 + winbar 标签页（[W] Watches [S] Scopes ...）
--   * 标签页带 Nerd Font 图标风格的 section 键位提示，TabLine/TabLineSel/TabLineFill 配色
--   * 每个 section 的渲染与 nvim-dap-view 对齐：树用 󰅀/󰅂、变量按类型着色、
--     断点用 path:lnum + 源码行、线程帧用 name path:lnum
--
-- 只读 core.snapshot()/core.query()/订阅 core 事件；写操作全部走 core.apply。
-- 纪律同 dap-ui/init.lua：不 require dap-core 内部模块（边界测试会检查）。

local unpack = unpack or table.unpack

local core_mod = require("dap-core")
local util = require("dap-ui.util")
local Model = require("dap-ui.panel.model")
local prompt = require("dap-ui.prompt")
local repl = require("dap-ui.repl")
local help_mod = require("dap-ui.dapview.help")

local M = {}

local ns = nil
local function get_ns()
	if not ns then
		ns = vim.api.nvim_create_namespace("dapview")
	end
	return ns
end

local DEFAULT_ICONS = {
	breakpoint = "●",
	pending = "",
	collapsed = "󰅂 ",
	disabled = "",
	disconnect = "",
	enabled = "",
	expanded = "󰅀 ",
	filter = "󰈲",
	negate = " ",
	pause = "",
	play = "",
	run_last = "",
	step_back = "",
	step_into = "",
	step_out = "",
	step_over = "",
	terminate = "",
}

local DEFAULT_SECTIONS = {
	watches = { label = "Watches", keymap = "W" },
	scopes = { label = "Scopes", keymap = "S" },
	exceptions = { label = "Exceptions", keymap = "E" },
	breakpoints = { label = "Breakpoints", keymap = "B" },
	threads = { label = "Threads", keymap = "T" },
	repl = { label = "REPL", keymap = "R" },
	sessions = { label = "Sessions", keymap = "K" },
	console = { label = "Console", keymap = "C" },
}

local DEFAULT_KEYMAPS = {
	threads = { jump_to_frame = { "<CR>", "<2-LeftMouse>" } },
	scopes = {
		toggle = { "<CR>", "<2-LeftMouse>" },
		set_value = "s",
		copy_value = "y",
		add_watch = "w",
	},
	watches = {
		toggle = { "<CR>", "<2-LeftMouse>" },
		copy_value = "c",
		delete_expression = "d",
		append_expression = "a",
		insert_expression = "i",
		edit_expression = "e",
	},
	exceptions = { toggle_filter = { "<CR>", "<2-LeftMouse>" }, set_condition = "s", clear_condition = "x" },
	sessions = { switch_session = { "<CR>", "<2-LeftMouse>" } },
	breakpoints = {
		delete_breakpoint = "d",
		toggle_breakpoint = "i",
		set_condition = "s",
		set_log_message = "m",
		jump_to_breakpoint = { "<CR>", "<2-LeftMouse>" },
	},
	console = { clear = "c", copy_value = "y", filter = "/" },
	base = {
		next_view = "]v",
		prev_view = "[v",
		jump_to_first = "[V",
		jump_to_last = "]V",
		help = "g?",
	},
}

local cfg = {
	winbar = {
		show = true,
		sections = { "watches", "scopes", "exceptions", "breakpoints", "threads", "repl", "sessions", "console" },
		default_section = "watches",
		show_keymap_hints = true,
		separators = nil,
		base_sections = DEFAULT_SECTIONS,
		controls = { enabled = false, position = "right" },
	},
	windows = { size = 0.25, position = "below" },
	icons = DEFAULT_ICONS,
	keymaps = DEFAULT_KEYMAPS,
	auto_open = true,
	highlights = {},
}

local state = {
	win = nil,
	buf = nil,
	model = nil,
	core = nil,
	section = nil,
	open = false,
	anchor = nil,
	rows = {},
	cursor_by_section = {},
	output_queue = {},
	output_scheduled = false,
	status = nil,
	had_stop = false,
	console_filter = nil,
}

M.cfg = cfg

local HL_LINKS = {
	MissingData = { link = "Comment" },
	FileName = { link = "qfFileName", fallbacks = { "Directory", "Title", "String" } },
	LineNumber = { link = "qfLineNr", fallbacks = { "Number", "LineNr" } },
	Separator = { link = "Comment" },
	Thread = { link = "Tag", fallbacks = { "Type", "Function" } },
	ThreadStopped = { link = "Conditional", fallbacks = { "Special", "Type" } },
	ThreadError = { link = "DiagnosticError", fallbacks = { "Error" } },
	FrameCurrent = { link = "DiagnosticVirtualTextWarn", fallbacks = { "Visual" } },
	ExceptionFilterEnabled = { link = "DiagnosticOk", fallbacks = { "String", "Type" } },
	ExceptionFilterDisabled = { link = "DiagnosticError", fallbacks = { "Comment", "Error" } },
	Tab = { link = "TabLine", fallbacks = { "StatusLineNC" } },
	TabSeparator = { link = "Comment" },
	TabSelected = { link = "TabLineSel", fallbacks = { "StatusLine" } },
	TabSelectedSeparator = { link = "TabLineSel", fallbacks = { "StatusLine" } },
	TabFill = { link = "TabLineFill", fallbacks = { "StatusLineNC" } },
	ControlNC = { link = "Comment" },
	ControlPlay = { link = "Keyword", fallbacks = { "Function" } },
	ControlPause = { link = "Boolean", fallbacks = { "Constant" } },
	ControlStepInto = { link = "Function" },
	ControlStepOut = { link = "Function" },
	ControlStepOver = { link = "Function" },
	ControlStepBack = { link = "Function" },
	ControlRunLast = { link = "Keyword", fallbacks = { "Function" } },
	ControlTerminate = { link = "DiagnosticError", fallbacks = { "Error" } },
	ControlDisconnect = { link = "DiagnosticError", fallbacks = { "Error" } },
	WatchExpr = { link = "Identifier", fallbacks = { "Type", "Function" } },
	WatchError = { link = "DiagnosticError", fallbacks = { "Error" } },
	WatchPending = { link = "DiagnosticHint", fallbacks = { "Comment" } },
	WatchUpdated = { link = "DiagnosticVirtualTextWarn", fallbacks = { "WarningMsg" } },
	Boolean = { link = "Boolean", fallbacks = { "Constant" } },
	String = { link = "String" },
	Number = { link = "Number" },
	Float = { link = "Float", fallbacks = { "Number" } },
	Function = { link = "Function" },
	Constant = { link = "Constant", fallbacks = { "Number", "Type" } },
	VirtualText = { link = "NonText", fallbacks = { "Comment" } },
}

local TYPE_HL = {
	boolean = "Boolean",
	bool = "Boolean",
	str = "String",
	string = "String",
	int = "Number",
	long = "Number",
	number = "Number",
	u8 = "Number",
	u32 = "Number",
	u64 = "Number",
	i32 = "Number",
	i64 = "Number",
	usize = "Number",
	isize = "Number",
	double = "Float",
	float = "Float",
	f32 = "Float",
	f64 = "Float",
	nonetype = "Constant",
	undefined = "Constant",
	["nil"] = "Constant",
	["function"] = "Function",
	asyncfunction = "Function",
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

--- 某个高亮组解析后是否"看得见"（有颜色/样式，且不与 Normal 前景同色导致隐没）。
local function hl_is_visible(name)
	local ok, h = pcall(vim.api.nvim_get_hl, 0, { name = name })
	if not ok or type(h) ~= "table" then
		return false
	end
	local has_color = h.fg
		or h.bg
		or h.sp
		or h.bold
		or h.italic
		or h.underline
		or h.undercurl
		or h.reverse
		or h.strikethrough
	if not has_color and h.cterm then
		has_color = h.cterm.fg or h.cterm.bg or h.cterm.bold or h.cterm.italic or h.cterm.underline
	end
	if not has_color then
		return false
	end
	-- 前景与 Normal 完全相同、又没有任何其它属性（例如 colorscheme 把 Identifier 设成 Normal 色）时视为不可见
	if h.fg and not (h.bg or h.bold or h.italic or h.underline or h.undercurl or h.reverse or h.strikethrough) then
		local okn, normal = pcall(vim.api.nvim_get_hl, 0, { name = "Normal" })
		if okn and type(normal) == "table" and normal.fg == h.fg then
			return false
		end
	end
	return true
end

--- 为一个逻辑高亮挑一个当前 colorscheme 下真正有颜色的目标组（首选 link，其次 fallback 链）。
local function pick_hl_target(name, spec)
	local candidates = { spec.link }
	for _, fb in ipairs(spec.fallbacks or {}) do
		candidates[#candidates + 1] = fb
	end
	for _, c in ipairs(candidates) do
		if type(c) == "string" and c ~= "" and hl_is_visible(c) then
			return c
		end
	end
	return spec.link
end

--- 定义 DapView* 高亮组；explicit 可覆盖任意逻辑名（HL_LINKS 的 key）或完整组名。
local function define_hl(explicit, force)
	for name, spec in pairs(HL_LINKS) do
		local target = pick_hl_target(name, spec)
		if force then
			vim.api.nvim_set_hl(0, "DapView" .. name, { link = target })
		else
			vim.api.nvim_set_hl(0, "DapView" .. name, { default = true, link = target })
		end
	end
	for key, def in pairs(explicit or {}) do
		local group = HL_LINKS[key] and ("DapView" .. key) or key
		vim.api.nvim_set_hl(0, group, normalize_hl_def(def))
	end
end

local function safe_call(fn, ...)
	local args = { ... }
	local n = select("#", ...)
	if vim.in_fast_event() then
		vim.schedule(function()
			pcall(fn, unpack(args, 1, n))
		end)
		return
	end
	pcall(fn, unpack(args, 1, n))
end

local function hl_from_variable(v)
	if type(v) ~= "table" or type(v.type) ~= "string" then
		return nil
	end
	return TYPE_HL[v.type:lower()]
end

local function winbar_hl(text, group)
	return "%#" .. "DapView" .. group .. "#" .. text .. "%*"
end

local function clickable(text, module, handler, idx)
	return "%" .. idx .. "@v:lua.require'" .. module .. "'." .. handler .. "@" .. text .. "%T"
end

local function rel_path(path)
	if not path or path == "" then
		return ""
	end
	local ok, p = pcall(vim.fn.fnamemodify, path, ":.")
	return ok and p or path
end

local function width_or_height(size, total, vertical)
	if type(size) == "function" then
		size = size(vertical and cfg.windows.position or cfg.windows.position)
	end
	size = tonumber(size) or 0.25
	if size > 1 then
		return math.floor(size)
	end
	return math.max(4, math.floor(total * size))
end

--- 取得当前会话快照。
local function snap()
	local ok, s = pcall(core_mod.snapshot)
	if ok and type(s) == "table" then
		return s
	end
	return {}
end

local function current_session(s)
	s = s or snap()
	return s.sessions and s.sessions[1] or nil
end

local attached_maps = {}

local function clear_attached_maps()
	for _, m in ipairs(attached_maps) do
		if vim.api.nvim_buf_is_valid(m.buf) then
			pcall(vim.keymap.del, m.mode, m.lhs, { buffer = m.buf })
		end
	end
	attached_maps = {}
end

local function map(buf, mode, lhs, fn, desc)
	if type(lhs) == "table" then
		for _, l in ipairs(lhs) do
			map(buf, mode, l, fn, desc)
		end
		return
	end
	vim.keymap.set(mode, lhs, fn, { buffer = buf, silent = true, nowait = true, desc = desc or "dap-view" })
	attached_maps[#attached_maps + 1] = { buf = buf, mode = mode, lhs = lhs }
end

------------------------------------------------------------------
-- 渲染
------------------------------------------------------------------

local function set_lines(buf, lines, hls)
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.api.nvim_buf_clear_namespace(buf, get_ns(), 0, -1)
	for _, h in ipairs(hls or {}) do
		local l, c1, c2, g = h[1], h[2], h[3], h[4]
		if c2 == nil and c1 == nil then
			-- { line, group } 整行
			vim.api.nvim_buf_add_highlight(buf, get_ns(), g, h[1], 0, -1)
		else
			vim.api.nvim_buf_add_highlight(buf, get_ns(), g, l, c1 or 0, c2 == nil and -1 or c2)
		end
	end
end

local function empty_view(message)
	-- 与 nvim-dap-view 一致：空状态首行写提示，用 MissingData 弱化
	set_lines(state.buf, { message }, { { 0, 0, #message, "DapViewMissingData" } })
	state.rows = {}
end

local function render_vars_at(lines, hls, rows, ref, depth, parent_id)
	local model = state.model
	local vars = model.vars and model.vars[ref]
	if type(vars) == "table" and vars.error then
		local text = string.rep("\t", depth + 1) .. tostring(vars.error)
		local idx = #lines
		lines[#lines + 1] = text
		hls[#hls + 1] = { idx, 0, #text, "DapViewWatchError" }
		rows[idx + 1] = { kind = "error" }
		return
	end
	if not vars then
		local idx = #lines
		local text = string.rep("\t", depth) .. "…"
		lines[#lines + 1] = text
		rows[idx + 1] = { kind = "loading" }
		return
	end
	local page = model.pages and model.pages[ref]
	for i, v in ipairs(vars) do
		local node_id = parent_id .. ":" .. i .. ":" .. tostring(v.name)
		local is_open = model.expanded[node_id] == true
		local can = (v.variablesReference or 0) > 0
		local prefix = can and (is_open and cfg.icons.expanded or cfg.icons.collapsed) or ""
		local value = tostring(v.value or ""):gsub("\n+", " ")
		local trimmed = tostring(v.name) .. (#value > 0 and " = " or "") .. value
		local text = string.rep("\t", depth) .. prefix .. trimmed
		local idx = #lines
		lines[#lines + 1] = text
		local hstart = depth + #prefix
		hls[#hls + 1] = { idx, hstart, hstart + #tostring(v.name), "DapViewWatchExpr" }
		local vh = hl_from_variable(v)
		if vh then
			local vstart = hstart + #tostring(v.name) + 3
			if vstart < #text then
				hls[#hls + 1] = { idx, vstart, #text, "DapView" .. vh }
			end
		end
		rows[idx + 1] = {
			kind = "var",
			node_id = node_id,
			ref = v.variablesReference,
			parent_ref = ref,
			expandable = can,
			variable = v,
		}
		if can and is_open then
			render_vars_at(lines, hls, rows, v.variablesReference, depth + 1, node_id)
		end
	end
	if page and page.has_more then
		local text = string.rep("\t", depth) .. "…"
		local idx = #lines
		lines[#lines + 1] = text
		rows[idx + 1] = { kind = "more", ref = ref }
	end
end

local function render_watches()
	state.rows = {}
	local list = (snap().watches or {}).list or {}
	if #list == 0 then
		empty_view("No expressions")
		return
	end
	local model = state.model
	local lines, hls = {}, {}
	for _, w in ipairs(list) do
		local name = w.label or w.expression or "?"
		local value_hl
		local result = w.result
		local value = result and result.value
		local value_ref = result and result.variables_reference
		local node_id = "watch:" .. tostring(w.id)
		local can = type(value_ref) == "number" and value_ref > 0
		local is_open = can and model.expanded[node_id] == true
		local prefix = can and (is_open and cfg.icons.expanded or cfg.icons.collapsed) or ""
		local text
		if w.enabled == false then
			text = prefix .. name .. " = " .. tostring(value or "")
			value_hl = "VirtualText"
		elseif w.error then
			text = prefix .. name .. " = " .. tostring(w.error)
			value_hl = "WatchError"
		elseif w.pending or value == nil then
			text = prefix .. name .. " " .. cfg.icons.pending
			value_hl = "WatchPending"
		else
			local trimmed = tostring(value):gsub("\n+", " ")
			text = prefix .. name .. (#trimmed > 0 and " = " or "") .. trimmed
			value_hl = hl_from_variable(result)
		end
		local idx = #lines
		lines[#lines + 1] = text
		local name_start = #prefix
		hls[#hls + 1] = { idx, name_start, name_start + #name, "DapViewWatchExpr" }
		if value_hl and #text > #prefix + #name then
			local vstart = #prefix + #name + 3
			if vstart < #text then
				hls[#hls + 1] = { idx, vstart, #text, "DapView" .. value_hl }
			end
		end
		state.rows[idx + 1] = {
			kind = "watch",
			watch = w,
			expression = w.expression,
			node_id = node_id,
			ref = can and value_ref or nil,
			expandable = can,
		}
		if can and is_open then
			render_vars_at(lines, hls, state.rows, value_ref, 1, node_id)
		end
	end
	set_lines(state.buf, lines, hls)
end

local function render_variables_tree(lines, hls, rows)
	local model = state.model
	for _, s in ipairs(model.scopes or {}) do
		local node_id = "scope:" .. tostring(s.variablesReference)
		local is_open = model.expanded[node_id] == true
		local can = (s.variablesReference or 0) > 0
		local prefix = can and (is_open and cfg.icons.expanded or cfg.icons.collapsed) or ""
		local name = s.name or "scope"
		local idx = #lines
		local text = prefix .. name
		lines[#lines + 1] = text
		hls[#hls + 1] = { idx, #prefix, #text, "DapViewWatchExpr" }
		rows[idx + 1] = {
			kind = "scope",
			node_id = node_id,
			ref = s.variablesReference,
			expandable = can,
			scope = s,
		}
		if can and is_open then
			render_vars_at(lines, hls, rows, s.variablesReference, 1, node_id)
		end
	end
end

local function render_scopes()
	state.rows = {}
	local model = state.model
	local s = snap()
	local session = current_session(s)
	if not session or session.phase ~= "stopped" then
		empty_view("No active session")
		return
	end
	if not model.frames then
		set_lines(state.buf, {}, {})
		return
	end
	if model.frames.error then
		empty_view(tostring(model.frames.error))
		return
	end
	if not model.scopes then
		set_lines(state.buf, {}, {})
		return
	end
	local lines, hls = {}, {}
	render_variables_tree(lines, hls, state.rows)
	if #lines == 0 then
		set_lines(state.buf, {}, {})
		return
	end
	set_lines(state.buf, lines, hls)
end

local function render_exceptions()
	state.rows = {}
	local s = snap()
	local session = current_session(s)
	if not session then
		empty_view("No active session")
		return
	end
	local filters = s.exception_filters or {}
	if #filters == 0 then
		empty_view("Not supported by the debug adapter")
		return
	end
	local enabled = {}
	for _, bp in ipairs((s.breakpoints or {}).list or {}) do
		if bp.kind == "exception" and bp.enabled ~= false and bp.payload and bp.payload.filter then
			enabled[bp.payload.filter] = bp
		end
	end
	local lines, hls = {}, {}
	for i, f in ipairs(filters) do
		local name = f.filter
		local on = enabled[name] ~= nil
		local icon = on and cfg.icons.enabled or cfg.icons.disabled
		local text = " " .. icon .. "  " .. tostring(f.label or name)
		if f.description then
			text = text .. " (" .. tostring(f.description) .. ")"
		end
		local idx = #lines
		lines[#lines + 1] = text
		hls[#hls + 1] = {
			idx,
			0,
			4,
			on and "DapViewExceptionFilterEnabled" or "DapViewExceptionFilterDisabled",
		}
		state.rows[idx + 1] = { kind = "exception", filter = f, bp = enabled[name] }
	end
	set_lines(state.buf, lines, hls)
end

local function buffer_line(buf, lnum)
	if not buf or not vim.api.nvim_buf_is_valid(buf) then
		return nil
	end
	local ok, lines = pcall(vim.api.nvim_buf_get_lines, buf, lnum - 1, lnum, false)
	if not ok then
		return nil
	end
	return (lines and lines[1]) or ""
end

local function render_breakpoints()
	state.rows = {}
	local s = snap()
	local list = (s.breakpoints or {}).list or {}
	if #list == 0 then
		empty_view("No breakpoints")
		return
	end
	local bps = {}
	for _, bp in ipairs(list) do
		if bp.payload and bp.payload.source and bp.payload.line then
			bps[#bps + 1] = bp
		end
	end
	table.sort(bps, function(a, b)
		local pa, pb = tostring(a.payload.source.path or ""), tostring(b.payload.source.path or "")
		if pa == pb then
			return (a.payload.line or 0) < (b.payload.line or 0)
		end
		return pa < pb
	end)
	if #bps == 0 then
		empty_view("No breakpoints")
		return
	end
	local lines, hls = {}, {}
	for _, bp in ipairs(bps) do
		local path = bp.payload.source.path or ""
		local rpath = rel_path(path)
		local lnum = bp.payload.line
		local src = buffer_line(vim.fn.bufnr(path), lnum) or ""
		local status_icon = bp.enabled == false and cfg.icons.disabled
			or (bp.status == "verified" and cfg.icons.breakpoint or cfg.icons.pending)
		local text = rpath .. ":" .. tostring(lnum) .. "\t" .. src
		local idx = #lines
		lines[#lines + 1] = text
		local p_end = #rpath
		hls[#hls + 1] = { idx, 0, p_end, "DapViewFileName" }
		hls[#hls + 1] = { idx, p_end, p_end + 1 + #tostring(lnum), "DapViewLineNumber" }
		if bp.enabled == false then
			hls[#hls + 1] = { idx, 0, #text, "DapViewVirtualText" }
		end
		local meta = {}
		if bp.payload.condition then
			meta[#meta + 1] = "condition: " .. tostring(bp.payload.condition)
		end
		if bp.payload.hit_condition then
			meta[#meta + 1] = "hit: " .. tostring(bp.payload.hit_condition)
		end
		if bp.payload.log_message then
			meta[#meta + 1] = "log: " .. tostring(bp.payload.log_message)
		end
		if #meta > 0 then
			vim.api.nvim_buf_set_extmark(state.buf, get_ns(), idx, 0, {
				virt_text = { { table.concat(meta, "  "), "DapViewVirtualText" } },
				virt_text_pos = "eol",
			})
		end
		state.rows[idx + 1] = { kind = "breakpoint", bp = bp, path = path, line = lnum }
	end
	set_lines(state.buf, lines, hls)
end

local function render_threads()
	state.rows = {}
	local model = state.model
	local s = snap()
	local session = current_session(s)
	if not session then
		empty_view("No active session")
		return
	end
	if #(model.threads or {}) == 0 then
		empty_view("Debug adapter returned no threads")
		return
	end
	local stopped_id = (s.stopped or {}).thread_id or model.selected_thread
	if session.phase ~= "stopped" and not s.stopped then
		empty_view("No stopped thread")
		return
	end
	local lines, hls = {}, {}
	local frames = model.frames
	for _, t in ipairs(model.threads or {}) do
		local is_stopped = t.id == stopped_id
		local name = tostring(t.name or t.id or "?")
		if is_stopped then
			name = name .. " " .. cfg.icons.pause
		end
		local idx = #lines
		lines[#lines + 1] = name
		hls[#hls + 1] = { idx, 0, -1, is_stopped and "DapViewThreadStopped" or "DapViewThread" }
		state.rows[idx + 1] = { kind = "thread", thread = t }
		if t.id == model.selected_thread then
			if frames and frames.error then
				local eidx = #lines
				lines[#lines + 1] = tostring(frames.error)
				hls[#hls + 1] = { eidx, 0, -1, "DapViewThreadError" }
			else
				for _, f in ipairs(frames or {}) do
					if f.presentationHint ~= "subtle" then
						local src = f.source or {}
						local path = src.path
						local rpath = path and rel_path(path) or ""
						local name_part = tostring(f.name or "")
						local lnum = tostring(f.line or "")
						local text = "\t" .. name_part .. "\t" .. rpath .. ":" .. lnum
						local fidx = #lines
						lines[#lines + 1] = text
						local nstart = 1
						local nend = nstart + #name_part
						local pstart = nend + 1
						local pend = pstart + #rpath
						hls[#hls + 1] = { fidx, nstart, nend, "DapViewThread" }
						if #rpath > 0 then
							hls[#hls + 1] = { fidx, pstart, pend, "DapViewFileName" }
						end
						hls[#hls + 1] = { fidx, pend, pend + 1 + #lnum, "DapViewLineNumber" }
						if f.id == model.selected_frame then
							vim.api.nvim_buf_set_extmark(state.buf, get_ns(), fidx, 0, {
								line_hl_group = "DapViewFrameCurrent",
							})
						end
						state.rows[fidx + 1] = { kind = "frame", frame = f, thread_id = t.id }
					end
				end
			end
		end
	end
	set_lines(state.buf, lines, hls)
end

local function render_sessions()
	state.rows = {}
	local s = snap()
	local sessions = s.sessions or {}
	if #sessions == 0 then
		empty_view("No active session")
		return
	end
	local active = sessions[1]
	local lines, hls = {}, {}
	for i, sess in ipairs(sessions) do
		local current = active and sess.id == active.id
		local adapter = sess.adapter
		local label
		if type(adapter) == "table" then
			label = tostring(adapter.name or adapter.type or "?")
		else
			label = tostring(adapter or "?")
		end
		if type(sess.name) == "string" and sess.name ~= "" then
			label = sess.name .. " (" .. label .. ")"
		end
		local text = (current and "● " or "  ") .. label .. "  " .. tostring(sess.phase or "?")
		if sess.id then
			text = text .. "  [" .. tostring(sess.id):gsub("^session%-", "") .. "]"
		end
		local idx = #lines
		lines[#lines + 1] = text
		if current then
			hls[#hls + 1] = { idx, 0, -1, "DapViewThreadStopped" }
		else
			hls[#hls + 1] = { idx, 0, -1, "DapViewVirtualText" }
		end
		state.rows[idx + 1] = { kind = "session", session = sess }
	end
	set_lines(state.buf, lines, hls)
end

local function render_console()
	state.rows = {}
	local console = state.model.console or {}
	if #console == 0 then
		empty_view("No output")
		return
	end
	local lines, hls = {}, {}
	local needle = state.console_filter and state.console_filter:lower() or nil
	for _, row in ipairs(console) do
		local text = row.text or ""
		if not needle or text:lower():find(needle, 1, true) then
			local idx = #lines
			lines[#lines + 1] = text
			if row.kind == "error" then
				hls[#hls + 1] = { idx, 0, -1, "DapViewWatchError" }
			elseif row.kind == "muted" then
				hls[#hls + 1] = { idx, 0, -1, "DapViewVirtualText" }
			end
			state.rows[idx + 1] = { kind = "console" }
		end
	end
	if #lines == 0 then
		empty_view(needle and ('No output matching "' .. needle .. '"') or "No output")
		return
	end
	set_lines(state.buf, lines, hls)
end

local renderers = {
	watches = render_watches,
	breakpoints = render_breakpoints,
	threads = render_threads,
	scopes = render_scopes,
	exceptions = render_exceptions,
	sessions = render_sessions,
	console = render_console,
}

--- 根据当前 section 刷新内容。
function M.render()
	if not state.open then
		return
	end
	if vim.in_fast_event() then
		vim.schedule(function()
			pcall(M.render)
		end)
		return
	end
	if
		not (state.win and vim.api.nvim_win_is_valid(state.win) and state.buf and vim.api.nvim_buf_is_valid(state.buf))
	then
		state.open = false
		return
	end
	-- 当前 section 在另一个窗口用了别的 buffer（REPL）时，先把主 buffer 放回来
	if state.section ~= "repl" then
		if vim.api.nvim_win_get_buf(state.win) ~= state.buf then
			vim.api.nvim_win_set_buf(state.win, state.buf)
		end
		local key = state.section or cfg.winbar.default_section
		local r = renderers[key]
		if r then
			r()
		else
			-- 未注册的 section：保留空缓冲
			set_lines(state.buf, {}, {})
			state.rows = {}
		end
	end
	M.refresh_winbar()
end

------------------------------------------------------------------
-- winbar
------------------------------------------------------------------

local function section_config(name)
	local base = cfg.winbar.base_sections and cfg.winbar.base_sections[name]
	if base then
		return base
	end
	return DEFAULT_SECTIONS[name]
end

local function section_list()
	local list = {}
	for _, name in ipairs(cfg.winbar.sections or {}) do
		local s = section_config(name)
		if s then
			list[#list + 1] = { name = name, label = s.label or name, keymap = s.keymap }
		end
	end
	return list
end

local function control_items()
	local items = {
		{ name = "play", icon = cfg.icons.play, hl = "ControlPlay" },
		{ name = "step_into", icon = cfg.icons.step_into, hl = "ControlStepInto" },
		{ name = "step_over", icon = cfg.icons.step_over, hl = "ControlStepOver" },
		{ name = "step_out", icon = cfg.icons.step_out, hl = "ControlStepOut" },
		{ name = "step_back", icon = cfg.icons.step_back, hl = "ControlStepBack" },
		{ name = "run_last", icon = cfg.icons.run_last, hl = "ControlRunLast" },
		{ name = "terminate", icon = cfg.icons.terminate, hl = "ControlTerminate" },
		{ name = "disconnect", icon = cfg.icons.disconnect, hl = "ControlDisconnect" },
	}
	return items
end

--- 当前启用的 section 列表（纯数据，便于单测）。
function M.section_list()
	return section_list()
end

--- 纯函数：生成 winbar 字符串（便于单测）。
function M.winbar_string(current, status)
	local parts = {}
	parts[#parts + 1] = winbar_hl("", "TabFill")
	local controls = cfg.winbar.controls or {}
	local controls_left = controls.enabled and controls.position == "left"
	local function controls_str()
		local out = {}
		for i, item in ipairs(control_items()) do
			out[#out + 1] = clickable(winbar_hl(item.icon, item.hl), "dap-ui.dapview", "_on_control", i)
		end
		return table.concat(out, " ")
	end
	if controls_left then
		parts[#parts + 1] = controls_str() .. "%="
	end
	local sections = section_list()
	local sep = cfg.winbar.separators
	for i, s in ipairs(sections) do
		local selected = s.name == current
		local hl_sep = selected and "TabSelectedSeparator" or "TabSeparator"
		local prefix = (sep and sep[1]) and winbar_hl(sep[1], hl_sep) or ""
		local label = s.label
		if type(label) == "function" then
			label = label()
		end
		local desc = " " .. label .. " "
		if cfg.winbar.show_keymap_hints and s.keymap then
			desc = desc .. "[" .. s.keymap .. "] "
		end
		desc = clickable(desc, "dap-ui.dapview", "_on_click", i)
		desc = winbar_hl(desc, selected and "TabSelected" or "Tab")
		local suffix = (sep and sep[2]) and winbar_hl(sep[2], hl_sep) or ""
		parts[#parts + 1] = prefix .. desc .. suffix
	end
	parts[#parts + 1] = winbar_hl("", "TabFill")
	local status_str = ""
	if type(status) == "string" and status ~= "" then
		status_str = winbar_hl(" " .. status .. " ", "FrameCurrent")
	end
	if controls.enabled and controls.position ~= "left" then
		local right = {}
		if status_str ~= "" then
			right[#right + 1] = status_str
		end
		right[#right + 1] = controls_str()
		parts[#parts + 1] = "%=" .. table.concat(right, " ")
	elseif status_str ~= "" then
		parts[#parts + 1] = status_str
	end
	return table.concat(parts, "")
end

--- 纯函数：状态栏状态文字 + 进度（progress 是 snapshot.progress 的数组）。
function M.format_status(status, progress)
	local out = status or ""
	if type(progress) == "table" and #progress > 0 then
		local p = progress[1]
		local pct = tonumber(p.percentage)
		local text = tostring(p.title or "Progress")
		if pct then
			text = text .. " " .. tostring(math.floor(pct)) .. "%"
		end
		out = out ~= "" and (out .. " · " .. text) or text
	end
	return out
end

function M.refresh_winbar()
	if not (state.win and vim.api.nvim_win_is_valid(state.win)) then
		return
	end
	local st = state.status
	local ok, s0 = pcall(snap)
	if ok and s0 and s0.progress then
		st = M.format_status(st, s0.progress)
	end
	if cfg.winbar.show then
		vim.wo[state.win].winbar = M.winbar_string(state.section, st)
	else
		vim.wo[state.win].winbar = ""
	end
end

--- winbar 点击处理（由 click 区域调用）。
function M._on_click(idx)
	local sections = section_list()
	local s = sections[idx]
	if s then
		M.switch_section(s.name)
	end
end

function M._on_control(idx)
	local items = control_items()
	local item = items[idx]
	if not item then
		return
	end
	local name = item.name
	if name == "play" then
		local s = snap()
		if s.stopped then
			apply_intent({ type = "session.resume" })
		else
			require("dap-ui").launch()
		end
	elseif name == "step_into" then
		apply_intent({ type = "session.step", kind = "stepIn" })
	elseif name == "step_over" then
		apply_intent({ type = "session.step", kind = "next" })
	elseif name == "step_out" then
		apply_intent({ type = "session.step", kind = "stepOut" })
	elseif name == "step_back" then
		apply_intent({ type = "session.step", kind = "stepBack" })
	elseif name == "run_last" then
		require("dap-ui.launch").launch_last()
	elseif name == "terminate" or name == "disconnect" then
		apply_intent({ type = "session.stop", reason = name == "terminate" and "terminate" or "stop" })
	end
end

------------------------------------------------------------------
-- 事件与动作
------------------------------------------------------------------

-- 统一走 dap-ui.apply：失败会 notify 错误 + 下一步提示（原则 9：帮用户识别/诊断/恢复）。
local function apply_intent(intent)
	return require("dap-ui").apply(intent)
end

local function save_cursor()
	if not (state.open and state.win and vim.api.nvim_win_is_valid(state.win)) then
		return
	end
	if vim.api.nvim_win_get_buf(state.win) ~= state.buf then
		return
	end
	local cur = vim.api.nvim_win_get_cursor(state.win)
	state.cursor_by_section[state.section or ""] = { cur[1], cur[2] }
end

local function restore_cursor()
	if not (state.open and state.win and vim.api.nvim_win_is_valid(state.win)) then
		return
	end
	local key = state.section or ""
	local saved = state.cursor_by_section[key]
	local count = math.max(1, vim.api.nvim_buf_line_count(state.buf))
	local line = math.min(saved and saved[1] or 1, count)
	local col = saved and saved[2] or 0
	pcall(vim.api.nvim_win_set_cursor, state.win, { line, col })
end

local function current_row()
	if not (state.open and state.win and vim.api.nvim_win_is_valid(state.win)) then
		return nil
	end
	local line = vim.api.nvim_win_get_cursor(state.win)[1]
	return state.rows[line]
end

local function at_line(idx)
	return state.rows[idx + 1]
end

local function open_file(path, line)
	if not path or path == "" then
		return false
	end
	if vim.in_fast_event() then
		vim.schedule(function()
			open_file(path, line)
		end)
		return true
	end
	for _, w in ipairs(vim.api.nvim_list_wins()) do
		if w ~= state.win and vim.api.nvim_win_is_valid(w) then
			local ok = pcall(vim.api.nvim_win_call, w, function()
				vim.cmd("edit " .. vim.fn.fnameescape(path))
				if line then
					pcall(vim.api.nvim_win_set_cursor, 0, { line, 0 })
				end
			end)
			if ok then
				return true
			end
		end
	end
	local ok = pcall(vim.cmd, "edit " .. vim.fn.fnameescape(path))
	if ok and line then
		pcall(vim.api.nvim_win_set_cursor, 0, { line, 0 })
	end
	return ok
end

local function is_float_win(w)
	return vim.api.nvim_win_get_config(w).relative ~= ""
end

local function jump_to_source_window()
	for _, w in ipairs(vim.api.nvim_list_wins()) do
		if w ~= state.win and not is_float_win(w) and vim.api.nvim_win_is_valid(w) then
			return w
		end
	end
	return nil
end

local function jump_to_frame(row)
	if not row or not row.frame then
		return
	end
	state.model:select_frame(row.frame)
	state.model:select_thread(row.thread_id)
	local src = row.frame.source or {}
	if src.path then
		local win = jump_to_source_window()
		if win then
			pcall(vim.api.nvim_win_call, win, function()
				vim.cmd("edit " .. vim.fn.fnameescape(src.path))
				if row.frame.line then
					pcall(vim.api.nvim_win_set_cursor, 0, { row.frame.line, 0 })
				end
			end)
		end
	end
	M.render()
end

local function eval_watch(expr)
	if type(expr) ~= "string" or expr == "" then
		return
	end
	local s = snap()
	local frame_id = nil
	for _, f in ipairs(state.model.frames or {}) do
		if f.id == state.model.selected_frame then
			frame_id = f.id
		end
	end
	core_mod.query("evaluate", { expression = expr, frame_id = frame_id, context = "watch" }, function(err, body)
		local lines = {}
		if err then
			lines[#lines + 1] = "✕ " .. tostring(err.message or err)
		else
			lines[#lines + 1] = tostring(body and body.result or "")
		end
		state.model:console_append(table.concat(lines, "\n"), err and "error" or "console")
	end)
end

local function edit_watch(expression, opts)
	opts = opts or {}
	local value = expression or ""
	prompt.open({
		title = opts.title or "Watch expression",
		fields = {
			{ key = "expression", label = "Expression", kind = "text", default = "" },
		},
		values = { expression = value },
		on_submit = function(values)
			local expr = values.expression or ""
			if opts.on_submit then
				opts.on_submit(expr)
			end
		end,
	})
end

local function toggle_watch()
	local row = current_row()
	if not row or not row.watch then
		return
	end
	if row.expandable and row.ref and row.ref > 0 and not row.watch.error and row.watch.enabled ~= false then
		state.model:toggle(row.node_id, row.ref)
		M.render()
		return
	end
	apply_intent({ type = "watch.toggle", id = row.watch.id })
	M.render()
end

local function delete_watch()
	local row = current_row()
	if row and row.watch then
		apply_intent({ type = "watch.remove", id = row.watch.id })
		M.render()
	end
end

local function copy_value()
	local row = current_row()
	if not row or not row.watch then
		return
	end
	local w = row.watch
	local value = w.result and tostring(w.result.value or "") or (w.error and tostring(w.error)) or ""
	pcall(vim.fn.setreg, "+", value)
	vim.notify("dap-view: copied " .. value, vim.log.levels.INFO)
end

local function add_watch()
	edit_watch("", {
		title = "Add watch expression",
		on_submit = function(expr)
			if expr ~= "" then
				apply_intent({ type = "watch.add", expression = expr })
				M.render()
			end
		end,
	})
end

local function edit_watch_expression()
	local row = current_row()
	if not row or not row.watch then
		return
	end
	edit_watch(row.watch.expression, {
		title = "Edit watch expression",
		on_submit = function(expr)
			if expr ~= "" and expr ~= row.watch.expression then
				apply_intent({ type = "watch.remove", id = row.watch.id })
				apply_intent({ type = "watch.add", expression = expr })
				M.render()
			end
		end,
	})
end

local function toggle_variable_or_scope()
	local row = current_row()
	if not row then
		return
	end
	if row.kind == "scope" or row.kind == "var" then
		if row.expandable then
			state.model:toggle(row.node_id, row.ref)
			M.render()
		end
	elseif row.kind == "more" and row.ref then
		state.model:load_more(row.ref)
		M.render()
	end
end

local function set_variable_value()
	local row = current_row()
	if not row or row.kind ~= "var" or not row.variable then
		return
	end
	local v = row.variable
	prompt.open({
		title = "Set variable " .. tostring(v.name),
		fields = { { key = "value", label = "Value", kind = "text", default = "" } },
		values = { value = tostring(v.value or "") },
		on_submit = function(values)
			apply_intent({
				type = "variable.set",
				variables_reference = row.parent_ref,
				name = v.name,
				value = values.value,
			})
			state.model:refresh_values()
			M.render()
		end,
	})
end

local function copy_scope_value()
	local row = current_row()
	if not row then
		return
	end
	local value
	if row.kind == "var" and row.variable then
		value = row.variable.value
	elseif row.kind == "scope" and row.scope then
		value = row.scope.name
	end
	if value == nil then
		return
	end
	local text = tostring(value)
	pcall(vim.fn.setreg, "+", text)
	vim.notify("dap-view: copied " .. text, vim.log.levels.INFO)
end

local function add_variable_watch()
	local row = current_row()
	if not row or row.kind ~= "var" or not row.variable then
		return
	end
	local v = row.variable
	local expr = v.evaluateName or v.name
	if type(expr) ~= "string" or expr == "" then
		return
	end
	apply_intent({ type = "watch.add", expression = expr })
	M.render()
end

local function clear_console()
	state.model:console_clear()
	M.render()
end

local function copy_console_line()
	local lnum = vim.api.nvim_win_get_cursor(state.win)[1]
	local text = vim.api.nvim_buf_get_lines(state.buf, lnum - 1, lnum, false)[1] or ""
	pcall(vim.fn.setreg, "+", text)
	vim.notify("dap-view: copied", vim.log.levels.INFO)
end

local function filter_console()
	local current = state.console_filter or ""
	vim.ui.input({ prompt = "Filter console (empty = clear): ", default = current }, function(input)
		if input == nil then
			return
		end
		state.console_filter = input ~= "" and input or nil
		M.render()
	end)
end

local function toggle_exception()
	local row = current_row()
	if not row or row.kind ~= "exception" then
		return
	end
	if row.bp then
		apply_intent({ type = "breakpoint.remove", id = row.bp.id })
	else
		apply_intent({
			type = "breakpoint.add_at",
			anchor = { filter = row.filter.filter },
			kind = "exception",
		})
	end
	M.render()
end

local function set_exception_condition()
	local row = current_row()
	if not row or row.kind ~= "exception" or not row.bp then
		return
	end
	prompt.open({
		title = "Exception breakpoint condition " .. tostring(row.filter.label or row.filter.filter),
		fields = { { key = "condition", label = "Condition", kind = "text", default = "" } },
		values = { condition = tostring((row.bp.payload or {}).condition or "") },
		on_submit = function(values)
			apply_intent({
				type = "breakpoint.patch",
				id = row.bp.id,
				payload = { condition = values.condition ~= "" and values.condition or nil },
				unset = values.condition == "" and { "condition" } or nil,
			})
			M.render()
		end,
	})
end

local function clear_exception_condition()
	local row = current_row()
	if not row or row.kind ~= "exception" or not row.bp then
		return
	end
	apply_intent({
		type = "breakpoint.patch",
		id = row.bp.id,
		payload = {},
		unset = { "condition" },
	})
	M.render()
end

local function breakpoint_jump()
	local row = current_row()
	if row and row.kind == "breakpoint" and row.path then
		open_file(row.path, row.line)
		M.render()
	end
end

local function breakpoint_delete()
	local row = current_row()
	if row and row.kind == "breakpoint" and row.bp then
		apply_intent({ type = "breakpoint.remove", id = row.bp.id })
		M.render()
	end
end

local function breakpoint_toggle()
	local row = current_row()
	if row and row.kind == "breakpoint" and row.bp then
		apply_intent({ type = "breakpoint.toggle", id = row.bp.id })
		M.render()
	end
end

local function breakpoint_patch(field, title)
	local row = current_row()
	if not row or row.kind ~= "breakpoint" or not row.bp then
		return
	end
	local existing = (row.bp.payload or {})[field] or ""
	prompt.open({
		title = title,
		fields = { { key = "value", label = field, kind = "text", default = "" } },
		values = { value = tostring(existing) },
		on_submit = function(values)
			local value = values.value or ""
			apply_intent({
				type = "breakpoint.patch",
				id = row.bp.id,
				payload = { [field] = value ~= "" and value or nil },
				unset = value == "" and { field } or nil,
			})
			M.render()
		end,
	})
end

local function switch_session()
	local row = current_row()
	if row and row.kind == "session" and row.session then
		apply_intent({ type = "session.focus", session_id = row.session.id })
		state.model:reset()
		state.model:sync_threads(snap())
		state.model:load_threads()
		M.render()
	end
end

--- 帮助行（当前 buffer 的真实映射 → 文本）。
function M.help_lines()
	local maps = {}
	if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
		maps = vim.api.nvim_buf_get_keymap(state.buf, "n")
	end
	local label = state.section or cfg.winbar.default_section or ""
	local sc = section_config(label)
	if sc and type(sc.label) == "string" then
		label = sc.label
	end
	local lines = help_mod.format(maps, "Current view: " .. label)
	lines[#lines + 1] = ""
	lines[#lines + 1] = "  q close / g? help; see above for other keys (from this buffer's actual mappings)"
	return lines
end

local function show_help()
	if vim.in_fast_event() then
		vim.schedule(show_help)
		return
	end
	local lines = M.help_lines()
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	local width = 60
	for _, l in ipairs(lines) do
		width = math.max(width, vim.fn.strdisplaywidth(l) + 4)
	end
	width = math.min(width, math.max(40, vim.o.columns - 4))
	local height = math.min(#lines + 2, math.max(5, vim.o.lines - 4))
	local w = vim.api.nvim_get_current_win()
	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		anchor = "NW",
		row = math.max(1, math.floor((vim.o.lines - height) / 2)),
		col = math.max(1, math.floor((vim.o.columns - width) / 2)),
		width = width,
		height = height,
		style = "minimal",
		border = "rounded",
		title = " dap-view help ",
		title_pos = "center",
	})
	local function close()
		pcall(vim.api.nvim_win_close, win, true)
	end
	vim.keymap.set("n", "q", close, { buffer = buf, desc = "Close help" })
	vim.keymap.set("n", "<Esc>", close, { buffer = buf, desc = "Close help" })
	vim.keymap.set("n", "g?", close, { buffer = buf, desc = "Close help" })
	pcall(vim.api.nvim_set_current_win, w)
end

function M.help()
	show_help()
end

------------------------------------------------------------------
-- section 切换与键位
------------------------------------------------------------------

local function attach_switch_keys(buf)
	for _, s in ipairs(section_list()) do
		if s.keymap then
			map(buf, "n", s.keymap, function()
				M.switch_section(s.name)
			end, "dap-view: " .. s.label)
		end
	end
	map(buf, "n", cfg.keymaps.base.next_view, function()
		M.cycle_section(1)
	end, "dap-view: next view")
	map(buf, "n", cfg.keymaps.base.prev_view, function()
		M.cycle_section(-1)
	end, "dap-view: previous view")
	map(buf, "n", cfg.keymaps.base.jump_to_first, function()
		local list = section_list()
		if list[1] then
			M.switch_section(list[1].name)
		end
	end, "dap-view: first view")
	map(buf, "n", cfg.keymaps.base.jump_to_last, function()
		local list = section_list()
		if list[#list] then
			M.switch_section(list[#list].name)
		end
	end, "dap-view: last view")
	map(buf, "n", cfg.keymaps.base.help, show_help, "dap-view: help")
	map(buf, "n", "q", function()
		M.close()
	end, "dap-view: close")
end

local function attach_section_keys(buf)
	attach_switch_keys(buf)
	if state.section == "threads" then
		map(buf, "n", cfg.keymaps.threads.jump_to_frame, function()
			local row = current_row()
			if row and row.kind == "frame" then
				jump_to_frame(row)
			end
		end, "dap-view: jump to frame")
	elseif state.section == "scopes" then
		map(buf, "n", cfg.keymaps.scopes.toggle, toggle_variable_or_scope, "dap-view: expand/collapse")
		map(buf, "n", cfg.keymaps.scopes.set_value, set_variable_value, "dap-view: set variable value")
		map(buf, "n", cfg.keymaps.scopes.copy_value, copy_scope_value, "dap-view: copy value")
		map(buf, "n", cfg.keymaps.scopes.add_watch, add_variable_watch, "dap-view: add to watches")
	elseif state.section == "watches" then
		map(buf, "n", cfg.keymaps.watches.toggle, toggle_watch, "dap-view: refresh/expand")
		map(buf, "n", cfg.keymaps.watches.copy_value, copy_value, "dap-view: copy value")
		map(buf, "n", cfg.keymaps.watches.delete_expression, delete_watch, "dap-view: delete")
		map(buf, "n", cfg.keymaps.watches.append_expression, add_watch, "dap-view: add")
		map(buf, "n", cfg.keymaps.watches.insert_expression, add_watch, "dap-view: insert")
		map(buf, "n", cfg.keymaps.watches.edit_expression, edit_watch_expression, "dap-view: edit")
	elseif state.section == "breakpoints" then
		map(buf, "n", cfg.keymaps.breakpoints.jump_to_breakpoint, breakpoint_jump, "dap-view: jump to breakpoint")
		map(buf, "n", cfg.keymaps.breakpoints.toggle_breakpoint, breakpoint_toggle, "dap-view: toggle breakpoint")
		map(buf, "n", cfg.keymaps.breakpoints.delete_breakpoint, breakpoint_delete, "dap-view: delete breakpoint")
		map(buf, "n", cfg.keymaps.breakpoints.set_condition, function()
			breakpoint_patch("condition", "Breakpoint condition")
		end, "dap-view: conditional breakpoint")
		map(buf, "n", cfg.keymaps.breakpoints.set_log_message, function()
			breakpoint_patch("log_message", "Log message")
		end, "dap-view: logpoint")
	elseif state.section == "exceptions" then
		map(buf, "n", cfg.keymaps.exceptions.toggle_filter, toggle_exception, "dap-view: toggle exception breakpoint")
		map(buf, "n", cfg.keymaps.exceptions.set_condition, set_exception_condition, "dap-view: exception condition")
		map(
			buf,
			"n",
			cfg.keymaps.exceptions.clear_condition,
			clear_exception_condition,
			"dap-view: clear exception condition"
		)
	elseif state.section == "sessions" then
		map(buf, "n", cfg.keymaps.sessions.switch_session, switch_session, "dap-view: switch session")
	elseif state.section == "console" then
		local ck = cfg.keymaps.console or {}
		if ck.clear then
			map(buf, "n", ck.clear, clear_console, "dap-view: clear console")
		end
		if ck.copy_value then
			map(buf, "n", ck.copy_value, copy_console_line, "dap-view: copy current line")
		end
		if ck.filter then
			map(buf, "n", ck.filter, filter_console, "dap-view: filter console")
		end
	end
end

local function switch_buffer(buf)
	if not (state.win and vim.api.nvim_win_is_valid(state.win)) then
		return
	end
	if vim.api.nvim_win_get_buf(state.win) ~= buf then
		vim.api.nvim_win_set_buf(state.win, buf)
	end
	-- 清掉旧 buffer-local keymap（同一个 buffer 会被多个 section 复用）
	-- 直接用 buffer-local map 覆盖/删除：这里每次重新 attach 前先移除 dap-view 自己的映射
	-- 通过重新创建映射表即可；旧映射（比如 breakpoints 的 d/e）如果残留会误触发，
	-- 所以先按 section 对应的 buffer 清掉 dap-view 映射。
end

local function attach_and_switch(name)
	save_cursor()
	state.section = name
	state.model:set_section(name)
	clear_attached_maps()
	if name == "repl" then
		local _, rbuf = repl.open({ win = state.win, no_winbar = true })
		if rbuf and vim.api.nvim_buf_is_valid(rbuf) then
			switch_buffer(rbuf)
			-- REPL buffer 的提示符键位保留，只叠加 section 切换键
			attach_switch_keys(rbuf)
		end
		M.refresh_winbar()
		return
	end
	switch_buffer(state.buf)
	if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
		attach_section_keys(state.buf)
	end
	M.render()
	restore_cursor()
end

function M.switch_section(name)
	if vim.in_fast_event() then
		vim.schedule(function()
			M.switch_section(name)
		end)
		return
	end
	if not M.is_open() then
		M.open()
	end
	-- 光标位置按 section 记住
	save_cursor()
	state.cursor_by_section = state.cursor_by_section or {}
	attach_and_switch(name)
end

function M.cycle_section(delta)
	local list = section_list()
	if #list == 0 then
		return
	end
	local idx = 1
	for i, s in ipairs(list) do
		if s.name == state.section then
			idx = i
			break
		end
	end
	idx = ((idx - 1 + delta) % #list) + 1
	M.switch_section(list[idx].name)
end

------------------------------------------------------------------
-- 窗口生命周期
------------------------------------------------------------------

function M.is_open()
	return state.open
		and state.win ~= nil
		and vim.api.nvim_win_is_valid(state.win)
		and state.buf ~= nil
		and vim.api.nvim_buf_is_valid(state.buf)
end

local function create_buffer()
	local buf = state.buf
	if buf and vim.api.nvim_buf_is_valid(buf) then
		return buf
	end
	buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].buftype = "nofile"
	vim.bo[buf].bufhidden = "hide"
	vim.bo[buf].swapfile = false
	vim.bo[buf].filetype = "dap-view"
	pcall(vim.api.nvim_buf_set_name, buf, "dap-view://main")
	state.buf = buf
	return buf
end

local function setup_win(win)
	vim.wo[win].number = false
	vim.wo[win].relativenumber = false
	vim.wo[win].signcolumn = "no"
	vim.wo[win].foldcolumn = "0"
	vim.wo[win].wrap = false
	vim.wo[win].cursorline = true
	vim.wo[win].cursorlineopt = "both"
	vim.wo[win].list = false

	local pos = cfg.windows.position or "below"
	if pos == "left" or pos == "right" then
		vim.wo[win].winfixwidth = true
		vim.wo[win].winfixheight = false
	else
		vim.wo[win].winfixheight = true
		vim.wo[win].winfixwidth = false
	end
end

--- 打开窗口（不抢焦点；显式聚焦请调 M.focus()）。
function M.open(opts)
	if vim.in_fast_event() then
		vim.schedule(function()
			pcall(M.open, opts)
		end)
		return
	end
	opts = opts or {}
	if M.is_open() then
		return state.win
	end
	if not state.model then
		M.setup(opts.cfg or opts)
	end
	local buf = create_buffer()
	local anchor = vim.api.nvim_get_current_win()
	state.anchor = anchor
	local pos = cfg.windows.position or "below"
	local size = opts.size
	local cmd
	if pos == "left" or pos == "right" then
		local width = width_or_height(size or cfg.windows.size, vim.o.columns, true)
		cmd = (pos == "left" and "topleft vertical " or "botright vertical ") .. width .. "new"
	else
		local height = width_or_height(size or cfg.windows.size, vim.o.lines, false)
		cmd = (pos == "above" and "topleft " or "botright ") .. height .. "new"
	end
	vim.cmd(cmd)
	local win = vim.api.nvim_get_current_win()
	vim.api.nvim_win_set_buf(win, buf)
	setup_win(win)
	state.win = win
	state.open = true
	if vim.api.nvim_win_is_valid(anchor) then
		vim.api.nvim_set_current_win(anchor)
	end
	state.section = state.section or cfg.winbar.default_section or "watches"
	M.refresh_winbar()
	-- 首次进入时按默认 section 初始化键位和内容
	attach_and_switch(state.section)
	return win
end

function M.focus()
	if not M.is_open() then
		M.open()
	end
	if M.is_open() then
		vim.api.nvim_set_current_win(state.win)
	end
end

function M.close()
	if not state.open then
		return
	end
	local win = state.win
	state.open = false
	if win and vim.api.nvim_win_is_valid(win) then
		pcall(vim.api.nvim_win_close, win, true)
	end
	state.win = nil
end

function M.toggle()
	if M.is_open() then
		M.close()
	else
		M.open()
	end
end

------------------------------------------------------------------
-- core 事件 → 模型 / 重绘
------------------------------------------------------------------

local function console_flush()
	state.output_scheduled = false
	if #state.output_queue == 0 then
		return
	end
	local items = state.output_queue
	state.output_queue = {}
	state.model:console_append_batch(items)
end

function M.on_event(event, payload)
	if vim.in_fast_event() then
		vim.schedule(function()
			pcall(M.on_event, event, payload)
		end)
		return
	end
	if not state.model then
		return
	end
	if event == "session.stopped" then
		state.had_stop = true
		state.status = "Paused"
		state.model:on_stopped(payload)
		state.model:sync_threads(snap())
		if cfg.auto_open and not M.is_open() then
			M.open()
		end
		M.render()
	elseif event == "session.continued" then
		state.status = "Running"
		state.model:reset({ keep_thread = true })
		M.render()
	elseif event == "session.exited" then
		local code = payload and payload.exit_code
		local suffix = code ~= nil and ("（exit code " .. tostring(code) .. "）") or ""
		state.status = "Exited" .. suffix
		state.model:console_append("── debuggee exited" .. suffix .. " ──", "console")
		state.model:reset({ keep_thread = true })
		M.render()
	elseif event == "session.launching" then
		-- 按 <leader>dr 立刻给反馈：面板先打开，等 attach/initialize 的那几秒不是"没反应"
		state.had_stop = false
		state.status = "Starting…"
		if cfg.auto_open and not M.is_open() then
			M.open()
		end
		M.render()
	elseif event == "session.started" then
		state.status = "Running"
		state.model:reset()
		local s0 = snap()
		local sess = s0 and s0.sessions and s0.sessions[1]
		local at = sess and sess.adapter and (sess.adapter.type or sess.adapter.name) or ""
		if (tostring(at):find("lldb", 1, true) or at == "codelldb") and tostring(at):find("debugpy") == nil then
			local seen = false
			for _, row in ipairs(state.model.console or {}) do
				if tostring(row.text or ""):find("lldb-dap console", 1, true) then
					seen = true
					break
				end
			end
			if not seen then
				state.model:console_append(
					"Hint: lldb-dap console uses command mode: prefix expressions with ?expr, or type commands directly (e.g. bt / frame variable)",
					"muted"
				)
			end
		end
		-- 启动后立刻把面板打开（即使还没停到断点），否则进程秒退时用户什么也看不到
		if cfg.auto_open and not M.is_open() then
			M.open()
		end
		M.render()
	elseif event == "session.error" then
		local err = payload and payload.err
		local msg = type(err) == "table" and (err.message or err.code) or tostring(err or "unknown error")
		local stage = payload and payload.stage or "debug"
		state.status = "Failed to start (" .. tostring(stage) .. "）"
		local line = "✕ Failed to start debugging (" .. tostring(stage) .. "）: " .. tostring(msg)
		if payload and payload.hint then
			line = line .. "\n  " .. tostring(payload.hint)
		end
		state.model:console_append(line, "error")
		if cfg.auto_open and not M.is_open() then
			M.open()
		end
		M.switch_section("console")
		M.render()
	elseif event == "session.terminated" or event == "session.closed" then
		state.model:reset()
		if event == "session.terminated" then
			if not state.status or state.status == "Running" or state.status == "Paused" then
				state.status = "Ended"
			end
		elseif payload and payload.reason ~= "restart" then
			if not state.status or state.status == "Running" or state.status == "Paused" then
				state.status = "Ended"
			end
		end
		-- 不自动关面板：否则无断点/秒退时用户看不到任何反馈；保留输出 section 方便查看
		if M.is_open() then
			if not state.had_stop and state.section ~= "console" then
				state.section = "console"
				state.model:set_section("console")
			end
			M.render()
		end
	elseif event == "session.thread" or event == "session.state" then
		M.render()
	elseif event == "session.output" then
		state.output_queue[#state.output_queue + 1] = {
			text = payload and payload.output,
			kind = payload and payload.category == "stderr" and "error" or "console",
		}
		if not state.output_scheduled then
			state.output_scheduled = true
			vim.schedule(console_flush)
		end
	elseif event == "breakpoint.*" or event == "watch.*" then
		if M.is_open() then
			M.render()
		end
	end
end

------------------------------------------------------------------
-- 对外接口（dap-ui/init.lua 用它替换 panel）
------------------------------------------------------------------

function M.model()
	return state.model
end

function M.rows()
	return state.rows
end

function M.winid()
	return M.is_open() and state.win or nil
end

function M.bufnr()
	return M.is_open() and state.buf or nil
end

function M.section()
	return state.section
end

--- 切换到指定 section（命令/脚本用）。
function M.show(name)
	M.switch_section(name)
end

function M.show_console()
	M.switch_section("console")
end

function M.open_console_window()
	M.switch_section("console")
	return M.winid()
end

function M.close_console_window()
	if state.section == "console" then
		M.close()
	end
end

function M.refresh()
	M.render()
end

local function append_console(text, kind)
	if not state.model then
		return
	end
	state.model:console_append(text, kind)
end

function M.dump(label, text, is_err)
	local line = label and label ~= "" and (label .. ": " .. tostring(text)) or tostring(text)
	append_console(line, is_err and "error" or "console")
end

function M.data_breakpoint(row)
	local ref = row and (row.parent_ref or row.ref)
	local name = row and row.node and row.node.name
	if not ref or not name then
		return nil
	end
	local s = snap()
	local caps = s.capabilities or {}
	if type(caps) == "table" and next(caps) ~= nil and caps.supportsDataBreakpoints ~= true then
		M.dump("dataBreakpointInfo", "✗ adapter does not support dataBreakpoints", true)
		return nil
	end
	core_mod.query("data_breakpoint_info", { variables_reference = ref, name = name }, function(err, body)
		if err then
			M.dump("dataBreakpointInfo", "✕ " .. tostring(err.message or err), true)
			return
		end
		if not (body and body.dataId) then
			M.dump("dataBreakpointInfo", "adapter provided no dataId for this variable", true)
			return
		end
		local r = apply_intent({
			type = "breakpoint.add",
			kind = "data",
			payload = { data_id = body.dataId, access_type = "write", label = tostring(name) },
		})
		if r then
			M.dump("dataBreakpointInfo", "Data breakpoint added " .. tostring(name))
		end
	end)
	return true
end

function M.exception_info()
	if not state.model or not state.model.selected_frame then
		return nil
	end
	core_mod.query("exception_info", { frame_id = state.model.selected_frame }, function(err, body)
		if err then
			M.dump("exceptionInfo", "✕ " .. tostring(err.message or err), true)
		else
			M.dump("exceptionInfo", vim.inspect and vim.inspect(body) or tostring(body))
		end
	end)
	return true
end

function M.goto_targets(line)
	local s = snap()
	local caps = s.capabilities
	if type(caps) == "table" and next(caps) ~= nil and caps.supportsGotoTargetsRequest ~= true then
		M.dump("gotoTargets", "✗ adapter does not support gotoTargets", true)
		return nil
	end
	core_mod.query("goto_targets", {
		line = line or vim.api.nvim_win_get_cursor(0)[1],
		path = vim.api.nvim_buf_get_name(0),
	}, function(err, body)
		if err then
			M.dump("gotoTargets", "✕ " .. tostring(err.message or err), true)
		else
			M.dump("gotoTargets", vim.inspect and vim.inspect(body) or tostring(body))
		end
	end)
	return true
end

function M.completions(text)
	local caps = snap().capabilities
	if type(caps) == "table" and next(caps) ~= nil and caps.supportsCompletionsRequest ~= true then
		M.dump("completions", "✗ adapter does not support completions", true)
		return nil
	end
	core_mod.query(
		"completions",
		{ text = text or "", frame_id = state.model and state.model.selected_frame },
		function(err, body)
			if err then
				M.dump("completions", "✕ " .. tostring(err.message or err), true)
			else
				M.dump("completions", vim.inspect and vim.inspect(body) or tostring(body))
			end
		end
	)
	return true
end

function M.disassemble()
	local caps = snap().capabilities
	if type(caps) == "table" and next(caps) ~= nil and caps.supportsDisassembleRequest ~= true then
		M.dump("disassemble", "✗ adapter does not support disassemble", true)
		return nil
	end
	local frame = state.model and state.model:selected_frame_node()
	local ref = frame and frame.instructionPointerReference
	if not ref then
		M.dump("disassemble", "current frame has no instructionPointerReference", true)
		return nil
	end
	core_mod.query("disassemble", {
		memory_reference = ref,
		instruction_offset = 0,
		instruction_count = 40,
		resolve_symbols = true,
	}, function(err, body)
		if err then
			M.dump("disassemble", "✕ " .. tostring(err.message or err), true)
		else
			local lines = {}
			for _, ins in ipairs((body and body.instructions) or {}) do
				lines[#lines + 1] =
					string.format("%-10s %s", tostring(ins.address or ""), tostring(ins.instruction or ""))
			end
			M.dump("disassemble", table.concat(lines, "\n"))
		end
	end)
	return true
end

function M.read_memory(reference, offset, count)
	local caps = snap().capabilities
	if type(caps) == "table" and next(caps) ~= nil and caps.supportsReadMemoryRequest ~= true then
		M.dump("readMemory", "✗ adapter does not support readMemory", true)
		return nil
	end
	core_mod.query("read_memory", {
		memory_reference = reference,
		offset = offset or 0,
		count = count or 64,
	}, function(err, body, extra)
		if err then
			M.dump("readMemory", "✕ " .. tostring(err.message or err), true)
		else
			local hex = (extra and extra.hex) or (body and body.hex) or ""
			M.dump("readMemory", hex)
		end
	end)
	return true
end

function M.repl(expr)
	if type(expr) ~= "string" or expr == "" then
		return false
	end
	local frame_id = state.model and state.model.selected_frame
	core_mod.query("evaluate", { expression = expr, frame_id = frame_id, context = "repl" }, function(err, body)
		if err then
			M.dump("> " .. expr, "✕ " .. tostring(err.message or err), true)
		else
			M.dump("> " .. expr, tostring(body and body.result or ""))
		end
	end)
	return true
end

function M.prompt_repl()
	prompt.open({
		title = "dap REPL",
		fields = { { key = "expression", label = "Expression", kind = "text", default = "" } },
		on_submit = function(values)
			M.repl(values.expression)
		end,
	})
end

function M.exceptions()
	local s = snap()
	local filters = s.exception_filters or {}
	if #filters == 0 then
		vim.notify("dap-ui: this adapter has no exception breakpoint filters", vim.log.levels.WARN)
		return false
	end
	M.switch_section("exceptions")
	return true
end

function M.edit_breakpoint(bp)
	if not bp then
		local row = current_row()
		if row and row.kind == "breakpoint" then
			bp = row.bp
		end
	end
	if not bp then
		return false
	end
	local payload = bp.payload or {}
	prompt.open({
		title = "Edit breakpoint " .. tostring(payload.line or ""),
		fields = {
			{ key = "condition", label = "Condition", kind = "text", default = "" },
			{ key = "hit_condition", label = "Hit condition", kind = "text", default = "" },
			{ key = "log_message", label = "Log message", kind = "text", default = "" },
		},
		values = {
			condition = tostring(payload.condition or ""),
			hit_condition = tostring(payload.hit_condition or ""),
			log_message = tostring(payload.log_message or ""),
		},
		on_submit = function(values)
			local patch, unset = {}, {}
			for _, key in ipairs({ "condition", "hit_condition", "log_message" }) do
				local v = values[key]
				if v and v ~= "" then
					patch[key] = v
				else
					unset[#unset + 1] = key
				end
			end
			apply_intent({ type = "breakpoint.patch", id = bp.id, payload = patch, unset = unset })
			M.render()
		end,
	})
	return true
end

function M.show_modules()
	vim.notify("dap-ui: dap-view layout has no Modules section; switch to layout = 'panel'", vim.log.levels.INFO)
	return false
end

function M.show_watch()
	M.switch_section("watches")
	return true
end

------------------------------------------------------------------
-- setup
------------------------------------------------------------------

local function deep_merge(dst, src)
	if type(src) ~= "table" then
		return dst
	end
	for k, v in pairs(src) do
		if type(v) == "table" and type(dst[k]) == "table" then
			deep_merge(dst[k], v)
		else
			dst[k] = v
		end
	end
	return dst
end

--- 初始化：cfg 与 dap-ui/init.lua 的配置结构对齐，额外支持 `dapview` 子表。
function M.setup(opts, core)
	opts = opts or {}
	state.status = nil
	state.had_stop = false
	state.console_filter = nil
	state.core = core or core_mod
	state.model = Model.new(state.core)
	state.model:on_change(function()
		-- 兼容旧代码/第三方直接 `model:set_section(...)`：同步到 dapview 的 section
		local ms = state.model.section
		if ms and ms ~= state.section and (ms == "repl" or renderers[ms]) then
			if state.open then
				M.switch_section(ms)
				return
			end
			state.section = ms
		end
		safe_call(M.render)
	end)
	if type(opts.dapview) == "table" then
		deep_merge(cfg, opts.dapview)
	end
	if type(opts.layout_opts) == "table" then
		deep_merge(cfg, opts.layout_opts)
	end
	if opts.winbar then
		deep_merge(cfg.winbar, opts.winbar)
	end
	if opts.windows then
		deep_merge(cfg.windows, opts.windows)
	end
	if type(opts.highlights) == "table" then
		deep_merge(cfg.highlights, opts.highlights)
	end
	if type(opts.dapview) == "table" and type(opts.dapview.highlights) == "table" then
		deep_merge(cfg.highlights, opts.dapview.highlights)
	end
	if vim and vim.api then
		define_hl(cfg.highlights)
		local ok, augroup = pcall(vim.api.nvim_create_augroup, "dap-ui-dapview-highlights", { clear = true })
		if ok then
			vim.api.nvim_create_autocmd("ColorScheme", {
				group = augroup,
				callback = function()
					define_hl(cfg.highlights, true)
				end,
				desc = "dap-view: recompute highlight fallbacks on ColorScheme",
			})
		end
	end
	if opts.icons then
		deep_merge(cfg.icons, opts.icons)
	end
	if opts.keymaps then
		deep_merge(cfg.keymaps, opts.keymaps)
	end
	if cfg.winbar.separators == nil then
		cfg.winbar.separators = nil
	end
	return M
end

-- winbar 点击回调要求模块可 require；dapview/init.lua 文件路径是 dap-ui.dapview
return M
