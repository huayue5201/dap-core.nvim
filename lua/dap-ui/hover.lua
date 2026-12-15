-- dap-ui/hover.lua
-- 悬停求值：光标下的标识符（或可视选区）交给 adapter 的 evaluate，结果放浮窗。
--
-- 纪律：只在 stopped 时工作；不缓存结果；失败只在浮窗里显示错误，不打扰用户。
-- 纯函数部分（M.expression_from / M.lines）不碰窗口，可直接单测。

local util = require("dap-ui.util")

local M = {}

--- 一行文本里，光标列所在的"词"（用 vim 的 keyword 规则，不依赖 treesitter）。
---@return string?
function M.word_at(line, col)
	if type(line) ~= "string" then
		return nil
	end
	-- col 是 0-based 字节列
	if col < 0 or col > #line then
		return nil
	end
	local function is_kw(c)
		return c ~= "" and c:match("[%w_%.\192-\255]") ~= nil
	end
	local s, e = col, col
	-- col 处的字符属于词才算（光标在词尾也认）
	if not is_kw(line:sub(col + 1, col + 1)) then
		if col > 0 and is_kw(line:sub(col, col)) then
			s = col - 1
			e = col - 1
		else
			return nil
		end
	end
	while s > 0 and is_kw(line:sub(s, s)) do
		s = s - 1
	end
	while e < #line - 1 and is_kw(line:sub(e + 2, e + 2)) do
		e = e + 1
	end
	local text = line:sub(s + 1, e + 1)
	if text == "" or not text:match("[%a_]") then
		return nil
	end
	return text
end

--- 当前缓冲区 + 光标/选区 → 表达式。
--- 可视模式下用选区原文；否则用光标下的词。
---@return string?
function M.expression_from(bufnr, winid)
	winid = winid or vim.api.nvim_get_current_win()
	bufnr = bufnr or vim.api.nvim_win_get_buf(winid)
	local mode = vim.fn.mode()
	if mode == "v" or mode == "V" or mode == "\22" then
		local a = vim.api.nvim_buf_get_mark(bufnr, "<")
		local b = vim.api.nvim_buf_get_mark(bufnr, ">")
		local srow, scol = math.min(a[1], b[1]), math.min(a[2], b[2])
		local erow, ecol = math.max(a[1], b[1]), math.max(a[2], b[2])
		local ok, text = pcall(vim.api.nvim_buf_get_text, bufnr, srow - 1, scol, erow - 1, ecol + 1, {})
		if ok and text then
			local expr = table.concat(text, "\n"):gsub("^%s+", ""):gsub("%s+$", "")
			if expr ~= "" then
				return expr
			end
		end
	end
	local row, col = unpack(vim.api.nvim_win_get_cursor(winid))
	local line = vim.api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1]
	return M.word_at(line, col)
end

--- 纯函数：evaluate 的结果 → 浮窗行。
---@return string[]
function M.lines(expression, err, body)
	local out = {}
	if expression and expression ~= "" then
		out[#out + 1] = expression
	end
	if err then
		local msg = type(err) == "table" and (err.message or err.kind or vim.inspect(err)) or tostring(err)
		out[#out + 1] = "✕ " .. tostring(msg):gsub("\r?\n.*", "…")
		local hint = util.eval_hint(msg)
		if hint then
			out[#out + 1] = hint
		end
		return out
	end
	local value = body and body.result
	if value == nil or value == "" then
		value = "<unavailable>"
	end
	local text = tostring(value):gsub("\r?\n", " ↵ ")
	if #text > 400 then
		text = text:sub(1, 400) .. "…"
	end
	out[#out + 1] = text
	if body and body.type and body.type ~= "" and not text:find(body.type, 1, true) then
		out[#out + 1] = "type: " .. body.type
	end
	return out
end

--- 选帧：优先栈里与当前文件+行对应帧，其次 UI 选中的帧，最后栈顶帧。
local function resolve_frame_id(core, path, line, cb)
	local function norm(p)
		if type(p) ~= "string" or p == "" then
			return p
		end
		if vim and vim.uv and vim.uv.fs_realpath then
			local r = vim.uv.fs_realpath(p)
			if r then
				return r
			end
		end
		return p
	end
	local ok, snap = pcall(core.snapshot)
	if not ok or not snap then
		cb(nil)
		return
	end
	local stopped = snap.stopped
	if not stopped or not stopped.thread_id then
		cb(nil)
		return
	end
	core.query("stack_trace", { thread_id = stopped.thread_id, levels = 50 }, function(err, frames)
		if err or type(frames) ~= "table" then
			cb(nil)
			return
		end
		local best
		local want_path = norm(path)
		if want_path and line then
			for _, f in ipairs(frames) do
				local fp = f.source and norm(f.source.path)
				if fp == want_path and f.line == line then
					best = f
					break
				end
			end
		end
		local selected = require("dap-ui.frame").get()
		if not best and selected then
			for _, f in ipairs(frames) do
				if f.id == selected then
					best = f
					break
				end
			end
		end
		best = best or frames[1]
		cb(best and best.id)
	end)
end

--- 光标下的词是某个结构体字段/局部变量时，从当前帧的作用域里找它的 evaluateName
--- （比如光标在 `company_name` 上，实际表达式应是 `cli.company_name`）。
local function find_evaluate_name(core, frame_id, word, cb)
	local queue = {}
	local seen = {}
	local visited = 0
	local function next_ref()
		return table.remove(queue, 1)
	end
	local function walk()
		local ref = next_ref()
		if not ref or visited > 600 then
			cb(nil)
			return
		end
		core.query("variables", { reference = ref }, function(err, vars)
			if err or type(vars) ~= "table" then
				walk()
				return
			end
			for _, v in ipairs(vars) do
				visited = visited + 1
				local name = tostring(v.name or "")
				local eval_name = v.evaluateName or v.evaluate_name
				if
					eval_name and (name == word or eval_name == word or eval_name:match("%." .. vim.pesc(word) .. "$"))
				then
					cb(eval_name)
					return
				end
				local child = v.variablesReference or v.variables_reference
				if type(child) == "number" and child > 0 and not seen[child] then
					seen[child] = true
					queue[#queue + 1] = child
				end
			end
			walk()
		end)
	end
	core.query("scopes", { frame_id = frame_id }, function(err, scopes)
		if err or type(scopes) ~= "table" then
			cb(nil)
			return
		end
		for _, sc in ipairs(scopes) do
			local r = sc.variablesReference or sc.variables_reference
			if type(r) == "number" and r > 0 and not seen[r] then
				seen[r] = true
				queue[#queue + 1] = r
			end
		end
		walk()
	end)
end

-- 当前悬停浮窗状态：{ win, buf, source_win, source_pos, expr, core }
local state = nil

local function win_valid(w)
	return type(w) == "number" and vim.api.nvim_win_is_valid(w)
end

local function close_float(refocus)
	local st = state
	state = nil
	if not st then
		return
	end
	if st.buf and vim.api.nvim_buf_is_valid(st.buf) then
		pcall(vim.bo[st.buf].modifiable, true)
	end
	if win_valid(st.win) then
		pcall(vim.api.nvim_win_close, st.win, true)
	end
	if refocus and st.source_win and win_valid(st.source_win) then
		pcall(vim.api.nvim_set_current_win, st.source_win)
	end
end

--- 关闭悬停浮窗（程序继续/结束时调用）。
function M.close()
	if vim.in_fast_event() then
		util.schedule(function()
			close_float(false)
		end)
		return
	end
	close_float(false)
end

local function build_float_lines(st)
	local lines, rows = {}, {}
	local function add(text, row)
		lines[#lines + 1] = text
		rows[#rows + 1] = row or { kind = "text" }
	end
	if st.plain then
		for _, l in ipairs(st.plain) do
			add(tostring(l))
		end
		return lines, rows
	end
	add(st.expr)
	local root = st.root
	if not root then
		return lines, rows
	end
	local can = type(root.ref) == "number" and root.ref > 0
	local is_open = can and st.expanded["root"] == true
	local prefix = can and (is_open and "▾ " or "▸ ") or ""
	local value = tostring(root.value or ""):gsub("\r?\n", " ↵ ")
	if #value > 400 then
		value = value:sub(1, 400) .. "…"
	end
	add(prefix .. value, {
		kind = "value",
		node_id = "root",
		ref = can and root.ref or nil,
		expandable = can,
	})
	if root.type and root.type ~= "" and not value:find(root.type, 1, true) then
		add("type: " .. root.type)
	end
	local function walk(ref, depth, parent)
		local vars = st.vars[ref]
		if type(vars) == "table" and vars.error then
			add(string.rep("  ", depth) .. "✕ " .. tostring(vars.error))
			return
		end
		if not vars then
			add(string.rep("  ", depth) .. "…")
			return
		end
		for i, v in ipairs(vars) do
			local nid = parent .. ":" .. i .. ":" .. tostring(v.name)
			local child_ref = v.variablesReference or v.variables_reference
			local can2 = type(child_ref) == "number" and child_ref > 0
			local open2 = can2 and st.expanded[nid] == true
			local p2 = can2 and (open2 and "▾ " or "▸ ") or ""
			local val = tostring(v.value or ""):gsub("\r?\n", " ↵ ")
			if #val > 400 then
				val = val:sub(1, 400) .. "…"
			end
			add(
				string.rep("  ", depth) .. p2 .. tostring(v.name) .. (#val > 0 and " = " .. val or ""),
				{ kind = "var", node_id = nid, ref = can2 and child_ref or nil, expandable = can2 }
			)
			if can2 and open2 then
				walk(child_ref, depth + 1, nid)
			end
		end
	end
	if can and is_open then
		walk(root.ref, 1, "root")
	end
	return lines, rows
end

local function render_float(st)
	if not st or state ~= st then
		return
	end
	if not (win_valid(st.win) and st.buf and vim.api.nvim_buf_is_valid(st.buf)) then
		return
	end
	local lines, rows = build_float_lines(st)
	vim.api.nvim_buf_set_lines(st.buf, 0, -1, false, lines)
	st.rows = rows
	pcall(vim.bo[st.buf].modifiable, false)
	local width = 0
	for _, l in ipairs(lines) do
		width = math.max(width, vim.fn.strdisplaywidth(l))
	end
	pcall(vim.api.nvim_win_set_config, st.win, {
		height = math.min(#lines, 30),
		width = math.max(20, math.min(width + 2, 100)),
	})
end

local function toggle_at_cursor()
	local st = state
	if not st then
		return
	end
	local lnum = vim.api.nvim_win_get_cursor(0)[1]
	local row = st.rows and st.rows[lnum]
	if not row or not row.expandable or not row.ref then
		return
	end
	local id = row.node_id
	if st.expanded[id] then
		st.expanded[id] = nil
		render_float(st)
		return
	end
	st.expanded[id] = true
	if not st.vars[row.ref] then
		st.core.query("variables", { reference = row.ref }, function(err, vars)
			util.schedule(function()
				if state ~= st then
					return
				end
				if err then
					st.vars[row.ref] = { error = tostring(err.message or err) }
				else
					st.vars[row.ref] = vars or {}
				end
				render_float(st)
			end)
		end)
	else
		render_float(st)
	end
end

local function focus_float(st)
	if not (st and win_valid(st.win)) then
		return
	end
	pcall(vim.api.nvim_set_current_win, st.win)
	for i, row in ipairs(st.rows or {}) do
		if row.expandable then
			pcall(vim.api.nvim_win_set_cursor, st.win, { i, 0 })
			break
		end
	end
end

local function attach_float_keys(buf, source_win)
	local function close_back()
		close_float(true)
	end
	vim.keymap.set("n", "q", close_back, { buffer = buf, silent = true, nowait = true, desc = "dap-ui: close hover" })
	vim.keymap.set(
		"n",
		"<Esc>",
		close_back,
		{ buffer = buf, silent = true, nowait = true, desc = "dap-ui: close hover" }
	)
	vim.keymap.set("n", "K", close_back, { buffer = buf, silent = true, nowait = true, desc = "dap-ui: close hover" })
	vim.keymap.set(
		"n",
		"<CR>",
		toggle_at_cursor,
		{ buffer = buf, silent = true, nowait = true, desc = "dap-ui: toggle expand" }
	)
	vim.keymap.set(
		"n",
		"<2-LeftMouse>",
		toggle_at_cursor,
		{ buffer = buf, silent = true, nowait = true, desc = "dap-ui: toggle expand" }
	)
	-- 离开浮窗（例如按 <C-w>w、鼠标点击源码）时清掉状态，避免下次 K 误判
	vim.api.nvim_create_autocmd("WinLeave", {
		buffer = buf,
		callback = function()
			if state and state.win == vim.api.nvim_get_current_win() then
				state = nil
			end
		end,
	})
end

--- 求值光标下的表达式，结果放进浮窗。
--- 第一次 K：求值并显示；同一位置再按 K：把焦点移进浮窗（<CR> 展开变量、q/Esc/K 关闭）。
---@param opts { core:table, expression:string?, enabled:boolean? }
---@return boolean
function M.hover(opts)
	opts = opts or {}
	local core = opts.core
	if not core then
		return false
	end
	if opts.enabled == false then
		return false
	end
	if vim.in_fast_event() then
		util.schedule(function()
			M.hover(opts)
		end)
		return true
	end
	local ok, snap = pcall(core.snapshot)
	if not ok or not snap or not snap.stopped then
		if not (opts and opts.silent) then
			vim.notify("dap-ui: not paused, cannot evaluate (stop at a breakpoint first)", vim.log.levels.INFO)
		end
		return false
	end
	if not opts.expression then
		local ft = vim.bo.filetype
		if ft == "dap-view" or ft == "dap-repl" then
			vim.notify("dap-ui: return to a source window to evaluate", vim.log.levels.INFO)
			return false
		end
	end
	local source_win = vim.api.nvim_get_current_win()
	local cur_pos = vim.api.nvim_win_get_cursor(source_win)
	local expr = opts.expression
	if not expr or expr == "" then
		expr = M.expression_from()
	end
	if not expr then
		vim.notify("dap-ui: no expression under cursor", vim.log.levels.INFO)
		return false
	end

	-- 已有浮窗：同位置再按 K 把焦点移进浮窗（光标落在可展开的那一行）；位置/表达式变了则关掉旧的重新求值
	if state and win_valid(state.win) then
		if
			state.expr == expr
			and state.source_win == source_win
			and state.source_pos
			and state.source_pos[1] == cur_pos[1]
			and state.source_pos[2] == cur_pos[2]
		then
			focus_float(state)
			return true
		end
		close_float(false)
	end

	local request_pos = { cur_pos[1], cur_pos[2] }
	local cur_path = vim.api.nvim_buf_get_name(0)

	local function open_float(st_new)
		vim.schedule(function()
			close_float(false)
			local lines = build_float_lines(st_new)
			local width = 0
			for _, l in ipairs(lines) do
				width = math.max(width, vim.fn.strdisplaywidth(l))
			end
			local buf, win = vim.lsp.util.open_floating_preview(lines, "plaintext", {
				border = "rounded",
				max_width = 100,
			})
			if not win and buf then
				for _, w in ipairs(vim.api.nvim_list_wins()) do
					if vim.api.nvim_win_get_buf(w) == buf then
						win = w
						break
					end
				end
			end
			if buf then
				st_new.win, st_new.buf = win, buf
				state = st_new
				render_float(st_new)
				attach_float_keys(buf, source_win)
			end
		end)
	end

	local function show_lines(lines)
		open_float({
			source_win = source_win,
			source_pos = request_pos,
			expr = expr,
			core = core,
			plain = lines,
			expanded = {},
			vars = {},
			rows = {},
		})
	end

	local function show_result(display_expr, body)
		local ref = body and (body.variablesReference or body.variables_reference)
		open_float({
			source_win = source_win,
			source_pos = request_pos,
			expr = display_expr,
			core = core,
			root = {
				value = body and (body.result ~= nil and body.result or body.value) or "",
				type = body and body.type,
				ref = ref,
			},
			expanded = {},
			vars = {},
			rows = {},
		})
	end

	resolve_frame_id(core, cur_path, cur_pos[1], function(fid)
		core.query("evaluate", { expression = expr, frame_id = fid, context = "hover" }, function(err, body)
			if err and fid then
				local msg = tostring(err.message or err)
				if
					msg:find("undeclared identifier", 1, true)
					or msg:find("not found", 1, true)
					or msg:find("no member", 1, true)
					or msg:find("unknown identifier", 1, true)
				then
					find_evaluate_name(core, fid, expr, function(eval_name)
						if not eval_name or eval_name == expr then
							show_lines(M.lines(expr, err, body))
							return
						end
						core.query(
							"evaluate",
							{ expression = eval_name, frame_id = fid, context = "hover" },
							function(err2, body2)
								if err2 then
									show_lines(M.lines(expr, err, body))
								else
									show_result(eval_name, body2)
								end
							end
						)
					end)
					return
				end
			end
			if err then
				show_lines(M.lines(expr, err, body))
			else
				show_result(expr, body)
			end
		end)
	end)
	return true
end

return M
