-- dap-ai/context.lua
-- 把 snapshot（+ 一次按需查询的结果）投影成"模型能读的一段文本"。
--
-- 这个文件是纯函数：不 require dap-core、不碰 nvim、不发请求。
-- 它只回答一个问题：调试现场里，哪些字段是**判断所必需的**，其余全部丢掉。
-- 变量树整棵塞给模型既贵又无信息量，所以每层都有上限（见 opts）。

local M = {}

M.MAX_VALUE = 40
M.MAX_LINES = 200

M.MARK = {
	verified = "✓",
	pending = "◐",
	rejected = "✕",
	error = "!",
	unsupported = "⊘",
	disabled = "○",
}

--- 压成单行并截断（值里常有换行和超长 repr）
function M.compact(value, max)
	local s = type(value) == "string" and value or tostring(value)
	s = s:gsub("%s+", " ")
	max = max or M.MAX_VALUE
	if #s > max then
		return s:sub(1, max - 1) .. "…"
	end
	return s
end

local function basename(path)
	if type(path) ~= "string" then
		return "?"
	end
	return path:match("[^/\\]+$") or path
end

local function location(source, line, column)
	local p = source and (source.name or source.path) or "?"
	return basename(p) .. ":" .. tostring(line or "?") .. (column and (":" .. column) or "")
end

M.location = location

--- 会话一行：adapter、phase、停住原因、线程数。
function M.session_text(snap)
	local snapshots = snap.sessions or {}
	local s = snapshots[1]
	if not s then
		return "会话: 无"
	end
	local parts = { "会话: " .. tostring(s.adapter and s.adapter.type or "?") .. " · " .. tostring(s.phase) }
	if s.stopped then
		local why = tostring(s.stopped.reason or "stopped")
		if s.stopped.description and s.stopped.description ~= "" then
			why = why .. " (" .. M.compact(s.stopped.description, 60) .. ")"
		end
		table.insert(parts, "停住: " .. why)
		if s.stopped.thread_id then
			table.insert(parts, "线程: " .. tostring(s.stopped.thread_id))
		end
	end
	if s.capabilities_known == false then
		table.insert(parts, "能力: 未协商")
	end
	if #snapshots > 1 then
		table.insert(parts, "其他会话: " .. (#snapshots - 1) .. " 个")
	end
	return table.concat(parts, " · ")
end

--- 栈：只给前 n 帧（判断位置够用了，全栈是给人看的）。
function M.frames_text(frames, opts)
	opts = opts or {}
	if not frames or #frames == 0 then
		return nil
	end
	local max = opts.max or 3
	local offset = opts.offset or 0
	local first = math.min(offset + 1, #frames)
	local last = math.min(offset + max, #frames)
	local lines = {
		"栈 (共 " .. #frames .. " 帧" .. (last < #frames and ("，只列 " .. first .. "-" .. last) or "") .. "):",
	}
	for i = first, last do
		local f = frames[i]
		local args = type(f.args) == "table" and f.args or nil
		local sig = tostring(f.name or "?")
		if args then
			local kv, keys = {}, {}
			for k in pairs(args) do
				table.insert(keys, k)
			end
			table.sort(keys)
			for _, k in ipairs(keys) do
				table.insert(kv, tostring(k) .. "=" .. M.compact(args[k], 20))
			end
			if #kv > 0 then
				sig = sig .. "(" .. table.concat(kv, ", ") .. ")"
			end
		end
		table.insert(lines, "  #" .. (i - 1) .. " " .. sig .. "  " .. location(f.source, f.line, f.column))
	end
	return table.concat(lines, "\n")
end

--- 变量：只给前 n 个，标出还有多少（"再要就分页"这条信息比值本身还重要）。
function M.vars_text(scope_name, vars, opts)
	opts = opts or {}
	if not vars or #vars == 0 then
		return nil
	end
	local max = opts.max or 10
	local offset = opts.offset or 0
	local first = math.min(offset + 1, #vars)
	local last = math.min(offset + max, #vars)
	local lines = {
		(scope_name or "变量")
			.. " ("
			.. #vars
			.. " 个"
			.. (last < #vars and ("，只列 " .. first .. "-" .. last) or "")
			.. "):",
	}
	for i = first, last do
		local v = vars[i]
		local value = M.compact(v.value, opts.max_value or M.MAX_VALUE)
		local ref = v.variables_reference or v.variablesReference
		if ref and ref > 0 then
			value = value .. "  {可展开 #" .. ref .. "}"
		end
		table.insert(lines, "  " .. tostring(v.name) .. " = " .. value)
	end
	return table.concat(lines, "\n")
end

--- 断点：只给"还活着的意图"，adapter 反馈用符号表达。
function M.breakpoints_text(list, opts)
	opts = opts or {}
	list = list or {}
	if #list == 0 then
		return "断点: 无"
	end
	local max = opts.max or 10
	local lines = { "断点: " .. #list .. " 个" }
	for i = 1, math.min(#list, max) do
		local bp = list[i]
		local p = bp.payload or {}
		local where
		if p.source then
			where = location(p.source, p.line, p.column)
		elseif p.filter then
			where = "filter=" .. tostring(p.filter)
		elseif p.name then
			where = "function " .. tostring(p.name)
		elseif p.address then
			where = "address " .. tostring(p.address)
		else
			where = "?"
		end
		local mark = bp.enabled == false and M.MARK.disabled or (M.MARK[bp.status] or "?")
		local extra = {}
		if p.condition then
			table.insert(extra, "condition: " .. M.compact(p.condition, 40))
		end
		if p.hit_condition then
			table.insert(extra, "hit: " .. M.compact(p.hit_condition, 20))
		end
		if p.log_message then
			table.insert(extra, "log: " .. M.compact(p.log_message, 40))
		end
		table.insert(
			lines,
			"  "
				.. mark
				.. " ["
				.. tostring(bp.kind)
				.. "] "
				.. where
				.. (#extra > 0 and ("  " .. table.concat(extra, ", ")) or "")
				.. "  id="
				.. tostring(bp.id)
		)
	end
	if #list > max then
		table.insert(lines, "  …还有 " .. (#list - max) .. " 个")
	end
	return table.concat(lines, "\n")
end

--- 监视表达式：只列"能下判断"的信息（名字 + 最近值/错误）。
function M.watches_text(list, opts)
	opts = opts or {}
	list = list or {}
	if #list == 0 then
		return nil -- 没有就不占行数
	end
	local max = opts.max or 10
	local lines = { "监视: " .. #list .. " 条" }
	for i = 1, math.min(#list, max) do
		local w = list[i]
		local name = w.label or w.expression
		local text
		if w.enabled == false then
			text = name .. " (已停用)"
		elseif w.error then
			text = name .. " = <错误: " .. M.compact(w.error, 60) .. ">"
		elseif w.result then
			text = name .. " = " .. M.compact(tostring(w.result.value), 60)
		else
			text = name .. " = <未求值>"
		end
		table.insert(lines, "  " .. text)
	end
	if #list > max then
		table.insert(lines, "  …还有 " .. (#list - max) .. " 条")
	end
	return table.concat(lines, "\n")
end

--- 拼装：空段丢掉，整体有总行数上限（防止模型上下文中一段输出爆掉）。
function M.join(parts, opts)
	opts = opts or {}
	local out = {}
	for _, p in ipairs(parts) do
		if type(p) == "string" and p ~= "" then
			table.insert(out, p)
		end
	end
	local text = table.concat(out, "\n")
	local max_lines = opts.max_lines or M.MAX_LINES
	local lines, n = {}, 0
	for line in (text .. "\n"):gmatch("(.-)\n") do
		n = n + 1
		if n > max_lines then
			table.insert(lines, "…（上下文已截断，需要更多请分页查询）")
			break
		end
		table.insert(lines, line)
	end
	return table.concat(lines, "\n")
end

--- 给模型的最后一行提示：读可以随便读，写只能走 intent。
--- 提示模板：不是"自动干活"，而是把"该怎么问"写死，避免每次手搓 prompt。
M.PROMPTS = {
	explain_stop = "当前程序停在这里。请只用下面的现场信息回答：为什么停住、当前状态是否异常、下一步该看哪个变量或哪一行。不要猜没给出的值。\n\n",
	summarize = "把下面的调试现场压缩成 5 行以内的结论：在哪里、为什么停、可疑点、建议的下一步。\n\n",
	propose_breakpoints = "根据下面的代码位置与现有断点，给出最多 3 个值得加断点的位置，说明每个位置要回答什么问题。只给行号与理由。\n\n",
	fix_hint = "下面是一次失败（错误消息 + 现场）。请给出最可能的原因和一条可验证的检查动作（例如求值哪个表达式）。\n\n",
}

--- 取一个模板（未知名字返回 nil，不抛错）。
function M.prompt(name)
	return M.PROMPTS[name]
end

--- 模板 + 现场（现场为空时只给模板）。
function M.render_prompt(name, context_text)
	local tpl = M.PROMPTS[name]
	if not tpl then
		return nil
	end
	if not context_text or context_text == "" then
		return tpl
	end
	return tpl .. context_text
end

function M.hint()
	return "（以上是只读投影。任何修改请走 tools 列表里的 intent；不要凭空构造状态。）"
end

return M
