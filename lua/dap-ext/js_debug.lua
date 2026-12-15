-- js-debug 的私有协议扩展：setExcludedCallers（让调试器忽略来自某些调用者的停住请求）。
-- 不属于标准 DAP，所以放在 dap-ext，不进 core。
local M = {}

local items = {}
local attached = false

local function frame_ref(frame)
	local src = frame and frame.source or {}
	return {
		name = frame and frame.name or nil,
		line = frame and frame.line or nil,
		column = frame and frame.column or nil,
		source = {
			path = src.path,
			sourceReference = src.sourceReference or 0,
		},
	}
end

--- 两个栈帧/Caller 是否指向同一位置。
local function equal(a, b)
	if type(a) ~= "table" or type(b) ~= "table" then
		return false
	end
	local sa = a.source or {}
	local sb = b.source or {}
	return a.line == b.line
		and (a.column or 0) == (b.column or 0)
		and (sa.sourceReference or 0) == (sb.sourceReference or 0)
		and (sa.path or "") == (sb.path or "")
end

M.caller_of = frame_ref
M.equal = equal

--- 会话/适配器是不是 js-debug 系列。
function M.adapter_is_js(adapter)
	local t = type(adapter) == "table" and (adapter.type or adapter.name) or adapter
	t = tostring(t or ""):lower()
	if t == "js" or t == "javascript" or t == "typescript" then
		return true
	end
	return t:find("js%-debug", 1) ~= nil
		or t:find("pwa%-node", 1) ~= nil
		or t:find("pwa%-chrome", 1) ~= nil
		or t:find("chrome", 1) ~= nil
end

function M.list()
	return items
end

function M._reset()
	items = {}
end

function M._set(list)
	items = list or {}
end

--- 该栈帧是否被排除（caller 匹配 caller、顶部帧匹配 target）。
function M.is_excluded(frame, top_frame)
	if not frame or not top_frame then
		return false
	end
	local caller = frame_ref(frame)
	for _, item in ipairs(items) do
		if equal(item.caller, caller) and equal(item.target, top_frame) then
			return true
		end
	end
	return false
end

--- 发给 DAP 的列表结构（洗掉内部字段，只留 js-debug 认的四项 + source）。
function M.dap_callers()
	local out = {}
	local function clean(c)
		local src = c.source or {}
		local s = {}
		if src.path then
			s.path = src.path
		end
		if src.sourceReference and src.sourceReference ~= 0 then
			s.sourceReference = src.sourceReference
		end
		return { name = c.name, line = c.line, column = c.column, source = s }
	end
	for _, item in ipairs(items) do
		out[#out + 1] = { caller = clean(item.caller), target = clean(item.target) }
	end
	return out
end

--- 向所有 js 会话下发 setExcludedCallers（走通用 session.request，不在 core 里特判）。
function M.push(core, sessions)
	local callers = M.dap_callers()
	for _, s in ipairs(sessions or {}) do
		if s.id and M.adapter_is_js(s.adapter or s) then
			core.apply({
				type = "session.request",
				command = "setExcludedCallers",
				arguments = { callers = callers },
				session_id = s.id,
			})
		end
	end
end

--- 切换一个 caller 的排除状态。
---@return string|nil, string|nil  action("added"|"removed") 或错误码（"top_caller"|"not_js"|"no_frame"）
function M.toggle(core, opts)
	local caller = opts and opts.caller
	local target = opts and opts.target
	if not caller or not target then
		return nil, "no_frame"
	end
	local session = opts.session
	if session and not M.adapter_is_js(session.adapter or session) then
		return nil, "not_js"
	end
	local cref, tref = frame_ref(caller), frame_ref(target)
	if equal(cref, tref) then
		return nil, "top_caller"
	end
	local kept = {}
	local duplicate = false
	for _, item in ipairs(items) do
		if equal(item.caller, cref) and equal(item.target, tref) then
			duplicate = true
		else
			kept[#kept + 1] = item
		end
	end
	if duplicate then
		items = kept
	else
		items = kept
		items[#items + 1] = { caller = cref, target = tref }
	end
	M.push(core, opts.sessions or (session and { session }) or {})
	return duplicate and "removed" or "added", nil
end

--- 新会话进入运行态时把已有排除列表补发过去（js-debug 每个 session 各自保存状态）。
function M.attach(core)
	if attached or not core or not core.on then
		return
	end
	attached = true
	core.on("session.running", function(payload)
		if #items == 0 then
			return
		end
		local sid = payload and payload.session_id
		local s = core.snapshot and core.snapshot()
		for _, sess in ipairs(s and s.sessions or {}) do
			if sess.id == sid and M.adapter_is_js(sess.adapter) then
				core.apply({
					type = "session.request",
					command = "setExcludedCallers",
					arguments = { callers = M.dap_callers() },
					session_id = sid,
				})
			end
		end
	end)
end

return M
