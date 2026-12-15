-- dap-ui/panel/tree.lua
-- 面板的纯函数层：view-model → 一行行文本。
--
-- 仍然是"没有 vim 的表"：树怎么展开是数据（expanded 集合），怎么画是这里。
-- 这样折叠/展开的行为可以快照测试，而不用真的开窗口。

local M = {}

local function basename(path)
	return (path or ""):match("([^/\\]+)$") or path or ""
end

---@param t table thread
function M.label_thread(t)
	local name = t.name or t.id
	if name == nil then
		return "?"
	end
	if tonumber(name) then
		return "Thread " .. tostring(name)
	end
	return tostring(name)
end

---@param f table stack frame
function M.label_frame(f)
	local where = ""
	local src = f.source or {}
	local path = src.path or src.name
	if path then
		where = basename(path) .. ":" .. tostring(f.line or "?")
	end
	if f.name and f.name ~= "" then
		return f.name .. "  " .. where
	end
	return where ~= "" and where or ("frame " .. tostring(f.id))
end

---@param s table scope
function M.label_scope(s)
	local name = s.name or "scope"
	if s.presentationHint == "arguments" then
		name = name .. " (args)"
	end
	return name
end

---@param v table variable
function M.label_variable(v)
	local name = v.name or "?"
	local val = v.value
	if val == nil then
		return name
	elseif val == "" then
		return name .. " = ''"
	end
	return name .. " = " .. tostring(val)
end

local function frame_of_path(f)
	local src = f.source or {}
	return src.path or src.name or "?"
end

--- 把 view-model 摊平成可见行。
---@param st table {
---   threads: table[], frames: table[]?, scopes: table[]?,
---   vars: table<string, table[]|table>, expanded: table<string, boolean>,
---   selected_thread: integer?, selected_frame: integer?,
---   loading: table<string, boolean>, errors: table<string, string>,
---   breakpoints: table[]? }
---@return table[] rows { id, kind, depth, text, hl, expandable, expanded, selected, ref, node }
--- 模块 / 已加载源码的行（纯函数）。
--- 模块不是树：adapter 给的是扁平列表，按名字排一下就够。
function M.module_rows(st)
	local mod = st.modules
	if mod == nil or mod.loading then
		return { { id = "modules:loading", kind = "loading", depth = 0, text = "…", hl = "DapCoreMuted" } }
	end
	if mod.error then
		return {
			{
				id = "modules:error",
				kind = "error",
				depth = 0,
				text = "✕ " .. tostring(mod.error),
				hl = "DapCoreError",
			},
		}
	end
	local rows = {}
	local list = mod.list or {}
	if #list == 0 then
		return {
			{
				id = "modules:empty",
				kind = "empty",
				depth = 0,
				text = mod.mode == "sources" and "(adapter did not report loaded sources)"
					or "(adapter did not report modules)",
				hl = "DapCoreMuted",
			},
		}
	end
	for i, m in ipairs(list) do
		if mod.mode == "sources" then
			rows[#rows + 1] = {
				id = "source:" .. i,
				kind = "source",
				depth = 0,
				text = m.path or m.name or "?",
				hl = m.path and "DapCoreModule" or "DapCoreMuted",
				path = m.path,
				node = m,
			}
		else
			local text = m.name or m.path or ("module " .. tostring(m.id))
			if m.path and m.path ~= m.name then
				text = text .. "  " .. m.path
			end
			if m.version then
				text = text .. "  (" .. tostring(m.version) .. ")"
			end
			rows[#rows + 1] = {
				id = "module:" .. i,
				kind = "module",
				depth = 0,
				text = text,
				hl = m.path and "DapCoreModule" or "DapCoreMuted",
				path = m.path,
				node = m,
			}
		end
	end
	return rows
end

function M.rows(st)
	local rows = {}

	local function push(row)
		table.insert(rows, row)
	end

	local function expandable(node_id)
		return st.expanded and st.expanded[node_id] == true
	end

	local function vars_rows(ref, depth, parent_id)
		local vars = st.vars and st.vars[ref]
		if type(vars) == "table" and vars.error then
			push({
				id = parent_id .. ":err",
				kind = "error",
				depth = depth,
				text = "  " .. tostring(vars.error),
				hl = "DapCoreError",
			})
			return
		end
		if not vars then
			push({ id = parent_id .. ":loading", kind = "loading", depth = depth, text = "  …", hl = "DapCoreMuted" })
			return
		end
		for i, v in ipairs(vars) do
			local node_id = "var:" .. tostring(ref) .. ":" .. i .. ":" .. tostring(v.name)
			local is_open = expandable(node_id)
			local can = (v.variablesReference or 0) > 0
			push({
				id = node_id,
				kind = "var",
				depth = depth,
				text = M.label_variable(v),
				hl = can and "DapCoreVariableNamed" or nil,
				expandable = can,
				expanded = is_open,
				ref = v.variablesReference,
				parent_ref = ref, -- 改值要发给"变量所在的容器"，不是它自己的子引用
				node = v,
			})
			if can and is_open then
				vars_rows(v.variablesReference, depth + 1, node_id)
			end
		end
		local page = st.pages and st.pages[ref]
		if page and page.has_more then
			push({
				id = parent_id .. ":more",
				kind = "more",
				depth = depth,
				text = "… load more (has " .. tostring(page.size or #vars) .. ")",
				hl = "DapCoreMuted",
				ref = ref,
			})
		end
	end

	local section = st.section or "stack"

	if section == "watch" then
		local watches = st.watches or {}
		if #watches == 0 then
			push({
				id = "watch:empty",
				kind = "empty",
				depth = 0,
				text = "(no watch expressions; press a to add)",
				hl = "DapCoreMuted",
			})
		end
		for _, w in ipairs(watches) do
			local name = w.label or w.expression
			local text, hl
			if w.enabled == false then
				text, hl = "○ " .. name, "DapCoreMuted"
			elseif w.error then
				text, hl = name .. " ✕ " .. tostring(w.error), "DapCoreError"
			elseif w.result then
				text = name .. " = " .. tostring(w.result.value)
				hl = "DapCoreVariableValue"
			else
				text, hl = name .. " —", "DapCoreMuted"
			end
			push({
				id = "watch:" .. tostring(w.id),
				kind = "watch",
				depth = 0,
				text = text,
				hl = hl,
				watch = w,
			})
		end
	end

	if section == "sessions" then
		local list = st.sessions or {}
		if #list == 0 then
			push({ id = "sessions:empty", kind = "empty", depth = 0, text = "(no sessions)", hl = "DapCoreMuted" })
		end
		for i, sess in ipairs(list) do
			local adapter = sess.adapter and (sess.adapter.name or sess.adapter.type) or "?"
			local label = adapter
				.. "  "
				.. tostring(sess.phase or "?")
				.. (sess.parent_id and "  (child session)" or "")
			local is_active = i == 1
			push({
				id = "session:" .. tostring(sess.id),
				kind = "session",
				depth = 0,
				text = (is_active and "● " or "  ") .. label,
				hl = is_active and "DapCoreSelected" or "DapCoreMuted",
				node = sess,
			})
		end
	end

	if section == "modules" then
		for _, row in ipairs(M.module_rows(st)) do
			push(row)
		end
	end

	local custom = require("dap-ui.panel.sections").get(section)
	if custom then
		for _, r in ipairs(custom.rows(st, st.snap) or {}) do
			r.section = section
			push(r)
		end
	end

	if section == "console" then
		for i, entry in ipairs(st.console or {}) do
			push({
				id = "console:" .. tostring(i),
				kind = "console",
				depth = 0,
				text = entry.text,
				hl = entry.kind == "error" and "DapCoreError"
					or (entry.kind == "echo" and "DapCoreEcho" or "DapCoreConsole"),
			})
		end
	end

	for _, t in ipairs(section == "stack" and (st.threads or {}) or {}) do
		local selected = st.selected_thread == t.id
		push({
			id = "thread:" .. tostring(t.id),
			kind = "thread",
			depth = 0,
			text = M.label_thread(t),
			hl = selected and "DapCoreSelected" or "DapCoreThread",
			selected = selected,
			node = t,
		})
		if selected and st.frames then
			local frames = st.frames
			if frames.error then
				push({
					id = "frames:err",
					kind = "error",
					depth = 1,
					text = tostring(frames.error),
					hl = "DapCoreError",
				})
			elseif #frames == 0 then
				push({ id = "frames:empty", kind = "muted", depth = 1, text = "(no stack frames)", hl = "DapCoreMuted" })
			end
			for _, f in ipairs(frames) do
				local fsel = st.selected_frame == f.id
				push({
					id = "frame:" .. tostring(f.id),
					kind = "frame",
					depth = 1,
					text = M.label_frame(f),
					hl = fsel and "DapCoreSelected" or "DapCoreFrame",
					selected = fsel,
					node = f,
					path = frame_of_path(f),
				})
				if fsel and st.scopes then
					for _, s in ipairs(st.scopes) do
						local ref = s.variablesReference or 0
						local sid = "scope:" .. tostring(f.id) .. ":" .. tostring(s.name)
						local is_open = ref > 0 and expandable(sid)
						push({
							id = sid,
							kind = "scope",
							depth = 2,
							text = M.label_scope(s),
							hl = "DapCoreScope",
							expandable = ref > 0,
							expanded = is_open,
							ref = ref,
							node = s,
						})
						if ref > 0 and is_open then
							vars_rows(ref, 3, sid)
						end
					end
				end
			end
		end
	end

	if section == "breakpoints" then
		local bp_render = function(bp)
			local ok, text = pcall(function()
				local p = bp.payload or {}
				local src = p.source or {}
				local where = src.path and (basename(src.path) .. ":" .. tostring(p.line or "?")) or tostring(bp.kind)
				local flags = {}
				if bp.enabled == false then
					table.insert(flags, "disabled")
				end
				if p.condition and p.condition ~= "" then
					table.insert(flags, "if " .. p.condition)
				end
				if p.hit_condition and p.hit_condition ~= "" then
					table.insert(flags, "hit " .. p.hit_condition)
				end
				if p.log_message and p.log_message ~= "" then
					table.insert(flags, "log")
				end
				if (bp.hit_count or 0) > 0 then
					table.insert(flags, "×" .. tostring(bp.hit_count))
				end
				return where .. (#flags > 0 and ("  [" .. table.concat(flags, ", ") .. "]") or "")
			end)
			return ok and text or tostring(bp.kind)
		end

		-- 按文件分组：断点多了平铺很难找。组顺序沿用 store 的顺序，同文件的本来就相邻。
		local groups, order = {}, {}
		for _, bp in ipairs(st.breakpoints or {}) do
			local path = bp.payload and bp.payload.source and bp.payload.source.path or "(no file)"
			if not groups[path] then
				groups[path] = {}
				order[#order + 1] = path
			end
			table.insert(groups[path], bp)
		end
		for _, path in ipairs(order) do
			local list = groups[path]
			push({
				id = "bpfile:" .. path,
				kind = "file",
				depth = 0,
				text = basename(path) .. "  (" .. tostring(#list) .. ")",
				hl = "DapCoreFile",
				path = path,
			})
			for _, bp in ipairs(list) do
				push({
					id = "bp:" .. tostring(bp.id),
					kind = "breakpoint",
					depth = 1,
					text = bp_render(bp),
					hl = bp.enabled == false and "DapCoreMuted" or "DapCoreBreakpointRow",
					node = bp,
				})
			end
		end
	end

	return rows
end

--- 纯函数：adapter 的一段输出（可能多行）→ console 行。
---@param text string?
---@param kind string? error | echo | console
---@return { text:string, kind:string }[]
function M.console_rows(text, kind)
	local src = tostring(text or "")
	local out = {}
	local start = 1
	while true do
		local nl = src:find("\n", start, true)
		if not nl then
			table.insert(out, { text = src:sub(start), kind = kind or "console" })
			break
		end
		table.insert(out, { text = src:sub(start, nl - 1), kind = kind or "console" })
		start = nl + 1
	end
	-- 单个结尾换行不额外产生空行；整体为空时仍留一行，section 才有东西可画
	if #out > 1 and out[#out].text == "" and src:sub(-1) == "\n" then
		table.remove(out)
	end
	if #out == 0 then
		table.insert(out, { text = "", kind = kind or "console" })
	end
	return out
end

--- 行前缀：折叠符 + 缩进。draw 层只管怎么贴，不管缩进策略。
---@param row table
---@return string
function M.prefix(row)
	local indent = string.rep("  ", row.depth or 0)
	if row.expandable then
		return indent .. (row.expanded and "▾ " or "▸ ")
	end
	if row.kind == "console" then
		return ""
	end
	if
		row.kind == "loading"
		or row.kind == "error"
		or row.kind == "muted"
		or row.kind == "empty"
		or row.kind == "file"
	then
		return indent
	end
	return indent .. "  "
end

--- 渲染成 buffer 行（text + 每行 hl）。
---@param st table
---@return table[] { text:string, hl:string? }
function M.lines(st)
	local out = {}
	for _, row in ipairs(M.rows(st)) do
		table.insert(out, { text = M.prefix(row) .. row.text, hl = row.hl, row = row })
	end
	return out
end

--- 异常断点 picker 的字段/初值（纯函数：filter 列表 + 现有断点 list）。
---@return table fields, table values
function M.exception_fields(filters, list)
	local options = {}
	local current = {}
	for _, f in ipairs(filters or {}) do
		options[#options + 1] = {
			value = f.filter,
			label = (f.label or f.filter) .. (f.supports_condition and " (supports condition)" or ""),
		}
	end
	for _, bp in ipairs(list or {}) do
		if bp.kind == "exception" and bp.payload and bp.payload.filter then
			current[#current + 1] = bp.payload.filter
		end
	end
	return { { key = "filters", kind = "multi", label = "filters", options = options } }, { filters = current }
end

return M
