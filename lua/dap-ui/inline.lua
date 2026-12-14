-- dap-ui/inline.lua
-- 行内值：停住时在当前帧所在文件里，给"能看到名字的行"补上 `name = value`。
--
-- 纪律：值是从 adapter 现查的（不缓存）；resume/terminate 立刻清掉；
-- 只在stopped 时工作，且只碰当前帧的 source buffer。
--
-- 纯函数部分（M.format_var / M.placements）不碰 vim，可在 luajit 里单测。

local util = require("dap-ui.util")

local M = {}

local NS_NAME = "dap-ui-inline"
local ns = nil
local touched = {} -- bufnr -> true

local MAX_LEN = 60

local function namespace()
	if not ns then
		ns = vim.api.nvim_create_namespace(NS_NAME)
	end
	return ns
end

--- 一个变量的一行描述（多行值折叠、超长截断）。
function M.format_var(v, max_len)
	max_len = max_len or MAX_LEN
	if type(v) ~= "table" or v.name == nil then
		return nil
	end
	local value = v.value
	if value == nil or value == "" then
		value = "<unavailable>"
	end
	value = tostring(value):gsub("\r?\n.*", "…")
	if #value > max_len then
		value = value:sub(1, max_len - 1) .. "…"
	end
	return tostring(v.name) .. " = " .. value
end

--- 在 line 里找 name 作为完整标识符出现的位置（跳过 a.name、name_x、xname）。
---@return integer?
function M.find_word(line, name)
	if type(line) ~= "string" or type(name) ~= "string" or name == "" then
		return nil
	end
	local init = 1
	while true do
		local s, e = line:find(name, init, true)
		if not s then
			return nil
		end
		local before = s > 1 and line:sub(s - 1, s - 1) or ""
		local after = e < #line and line:sub(e + 1, e + 1) or ""
		if not before:match("[%w_]") and not after:match("[%w_]") then
			return s
		end
		init = e + 1
	end
end

--- 纯函数：把变量摊到行上。
--- 每个变量贴到它第一次出现的行（优先 from..to 范围，找不到就贴停住行）。
---@param lines string[] buffer 的行
---@param vars table[] DAP Variable[]
---@param opts { from:integer?, to:integer?, fallback:integer?, max:integer?, max_len:integer? }
---@return { lnum:integer, text:string }[]
function M.placements(lines, vars, opts)
	opts = opts or {}
	local from = math.max(1, opts.from or 1)
	local to = math.min(#lines, opts.to or #lines)
	local max = opts.max or 20
	local by_line = {}
	local order = {}
	local seen_line = {}
	local seen = {}
	local count = 0

	for _, v in ipairs(vars or {}) do
		local text = M.format_var(v, opts.max_len)
		local name = v and v.name
		if text and not seen[name] and count < max then
			seen[name] = true
			count = count + 1
			local lnum
			for i = from, to do
				if M.find_word(lines[i], name) then
					lnum = i
					break
				end
			end
			lnum = lnum or opts.fallback
			if lnum then
				by_line[lnum] = by_line[lnum] or {}
				table.insert(by_line[lnum], text)
				-- 注意：order 是纯数组，不能再用 order[lnum] 当"是否已登记"的标记
				-- （table.sort 之后数字键就没了，会重复插入同一行 → 同一行贴两遍）
				if not seen_line[lnum] then
					seen_line[lnum] = true
					table.insert(order, lnum)
				end
			end
		end
	end

	table.sort(order)
	local out = {}
	for _, lnum in ipairs(order) do
		out[#out + 1] = { lnum = lnum, text = " " .. table.concat(by_line[lnum], "  ") }
	end
	return out
end

function M.clear()
	if vim.in_fast_event() then
		util.schedule(M.clear)
		return
	end
	if not ns then
		touched = {}
		return
	end
	for bufnr in pairs(touched) do
		if vim.api.nvim_buf_is_valid(bufnr) then
			vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
		end
	end
	touched = {}
end

--- 从 buffer 行里挑出"当前可见窗口"的范围，默认放宽到帧所在行上下各 40 行。
local function range_for(bufnr, frame_line, winid)
	local last = vim.api.nvim_buf_line_count(bufnr)
	if winid and vim.api.nvim_win_is_valid(winid) and vim.api.nvim_win_get_buf(winid) == bufnr then
		local top = vim.fn.line("w0", winid)
		local bottom = vim.fn.line("w$", winid)
		return math.max(1, top), math.min(last, bottom)
	end
	local line = frame_line or 1
	return math.max(1, line - 40), math.min(last, line + 40)
end

local function apply(core, frame, opts)
	-- 回调从 socket 来（fast event context），vim.fn.* / buffer 操作都要回主循环
	if vim.in_fast_event() then
		util.schedule(function()
			apply(core, frame, opts)
		end)
		return
	end
	if not frame or frame.line == nil then
		return
	end
	local path = frame.path or (frame.source and frame.source.path)
	local bufnr = path and vim.fn.bufnr(path) or nil
	if not bufnr or bufnr == -1 or not vim.api.nvim_buf_is_loaded(bufnr) then
		return
	end

	core.query("scopes", { frame_id = frame.id }, function(err, scopes)
		if err or type(scopes) ~= "table" then
			return
		end
		local wanted = opts.scope or "loc"
		local scope
		for _, s in ipairs(scopes) do
			if type(s.name) == "string" and s.name:lower():find(wanted, 1, true) then
				scope = s
				break
			end
		end
		scope = scope or scopes[1]
		if not scope or not scope.variablesReference or scope.variablesReference == 0 then
			return
		end

		core.query(
			"variables",
			{ reference = scope.variablesReference, count = opts.count or 100 },
			function(verr, vars)
				if verr or type(vars) ~= "table" then
					return
				end
				vim.schedule(function()
					if not vim.api.nvim_buf_is_valid(bufnr) then
						return
					end
					M.clear()
					local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
					local from, to = range_for(bufnr, frame.line, opts.winid)
					local places = M.placements(lines, vars, {
						from = from,
						to = to,
						fallback = math.max(1, math.min(frame.line, #lines)),
						max = opts.max or 20,
					})
					for _, p in ipairs(places) do
						local text = lines[p.lnum] or ""
						pcall(vim.api.nvim_buf_set_extmark, bufnr, namespace(), p.lnum - 1, #text, {
							virt_text = { { p.text, "DapCoreUIInline" } },
							virt_text_pos = "eol",
							hl_mode = "combine",
						})
						touched[bufnr] = true
					end
				end)
			end
		)
	end)
end

--- stopped 事件入口。
---@param core table dap-core 模块
---@param payload table session.stopped 的 payload
---@param opts { enabled:boolean?, scope:string?, max:integer?, count:integer?, winid:integer? }
function M.on_stopped(core, payload, opts)
	opts = opts or {}
	if opts.enabled == false then
		return
	end
	local thread_id = payload and payload.thread_id
	if not thread_id then
		return
	end
	core.query("stack_trace", { thread_id = thread_id, levels = 1 }, function(err, frames)
		if err or type(frames) ~= "table" or not frames[1] then
			return
		end
		apply(core, frames[1], opts)
	end)
end

return M
