-- dap-core/watch.lua
-- 监视表达式（watch）。
--
-- 为什么归 core 而不是 UI：求值要"帧上下文"，而帧只在会话停止的瞬间有效；
-- 同时 AI 也要能读写同一份列表（"帮我盯住 retries"）。UI 里存 watch 会立刻
-- 出现两套真值。core 只存表达式与最近一次求值结果，不存任何 UI 状态。
--
-- 与断点的区别：watch 从不发给 adapter 做配置，只在 stopped 时按帧求值。
-- 因此这里没有 registry / sync / 能力校验，只有一份列表 + 一次求值流程。

local Err = require("dap-core.error")

local M = {}

local Watch = {}
Watch.__index = Watch

local MAX_WATCHES = 100

---@param opts table? { bus = Bus }
function M.new(opts)
	opts = opts or {}
	return setmetatable({ bus = opts.bus, items = {}, _seq = 0 }, Watch)
end

function Watch:_emit(event, payload)
	if self.bus then
		self.bus:emit(event, payload)
	end
end

--- 列表（浅拷贝，按添加顺序）。
function Watch:list()
	local out = {}
	for _, w in ipairs(self.items) do
		table.insert(out, w)
	end
	return out
end

function Watch:count()
	return #self.items
end

function Watch:get(id)
	for _, w in ipairs(self.items) do
		if w.id == id then
			return w
		end
	end
	return nil
end

function Watch:find(expression)
	for _, w in ipairs(self.items) do
		if w.expression == expression then
			return w
		end
	end
	return nil
end

--- 添加一条表达式。同表达式默认去重（重复加同一个 watch 只会让列表变脏）。
---@param expression string
---@param opts table? { label = string, force = boolean }
function Watch:add(expression, opts)
	opts = opts or {}
	if type(expression) ~= "string" or expression:match("^%s*$") then
		return nil, Err.new("invalid_expression", "watch expression is required")
	end
	local expr = expression:match("^%s*(.-)%s*$")
	if not opts.force and expr ~= "" then
		local existing = self:find(expr)
		if existing then
			return existing
		end
	end
	if #self.items >= MAX_WATCHES then
		return nil, Err.new("too_many_watches", "too many watches", {
			limit = MAX_WATCHES,
		})
	end
	self._seq = self._seq + 1
	local w = {
		id = "w" .. self._seq,
		expression = expr,
		label = opts.label,
		enabled = true,
	}
	table.insert(self.items, w)
	self:_emit("watch.added", { watch = w })
	return w
end

function Watch:remove(id)
	for i, w in ipairs(self.items) do
		if w.id == id then
			table.remove(self.items, i)
			self:_emit("watch.removed", { watch = w })
			return w
		end
	end
	return nil, Err.new("unknown_watch", "no watch with id " .. tostring(id))
end

--- 启用/停用（停用会清掉上次结果，避免显示过期值）。
function Watch:toggle(id)
	local w = self:get(id)
	if not w then
		return nil, Err.new("unknown_watch", "no watch with id " .. tostring(id))
	end
	w.enabled = not w.enabled
	if not w.enabled then
		w.result, w.error = nil, nil
	end
	self:_emit("watch.updated", { watch = w, reason = "toggled" })
	return w
end

function Watch:clear()
	self.items = {}
	self:_emit("watch.cleared", {})
	return true
end

function Watch:update(id, patch)
	local w = self:get(id)
	if not w then
		return nil
	end
	for k, v in pairs(patch) do
		w[k] = v
	end
	self:_emit("watch.updated", { watch = w, reason = "evaluated" })
	return w
end

--- resume 之后所有结果都过期了：留着就是撒谎。
function Watch:reset_results()
	local changed = false
	for _, w in ipairs(self.items) do
		if w.result ~= nil or w.error ~= nil then
			w.result, w.error = nil, nil
			changed = true
		end
	end
	if changed then
		self:_emit("watch.updated", { reason = "reset" })
	end
end

--- 在当前帧上求值所有启用的 watch（顺序发，避免一堆请求同时打 adapter）。
---@param session table  Session
---@param opts table?   { thread_id = integer, frame_id = integer }
---@param cb function?  cb(err, results)  results: id -> watch
function Watch:refresh(session, opts, cb)
	opts = opts or {}
	self._refresh_gen = (self._refresh_gen or 0) + 1
	local refresh_gen = self._refresh_gen
	if not session or not session.stopped then
		self:reset_results()
		if cb then
			cb(nil, {})
		end
		return
	end

	local function same_value(w, err_msg, result)
		if (w.error or nil) ~= err_msg then
			return false
		end
		if result == nil then
			return w.result == nil
		end
		if type(w.result) ~= "table" then
			return false
		end
		return w.result.value == result.value
			and w.result.type == result.type
			and w.result.variables_reference == result.variables_reference
			and w.result.value_location_reference == result.value_location_reference
			and w.result.declaration_location_reference == result.declaration_location_reference
	end

	local function run(frame_id)
		local results = {}
		local function step(i)
			if refresh_gen ~= self._refresh_gen then
				return
			end
			if i > #self.items then
				if cb then
					cb(nil, results)
				end
				return
			end
			local w = self.items[i]
			if not w.enabled then
				step(i + 1)
				return
			end
			session:evaluate(w.expression, frame_id, "watch", function(lerr, body)
				if refresh_gen ~= self._refresh_gen then
					return
				end
				local err_msg, result
				if lerr then
					err_msg = lerr.message or tostring(lerr)
				else
					local value = body and (body.result ~= nil and body.result or body.value)
					result = {
						value = tostring(value),
						type = body and body.type,
						variables_reference = body and (body.variablesReference or body.variables_reference),
						value_location_reference = body
							and (body.valueLocationReference or body.value_location_reference),
						declaration_location_reference = body
							and (body.declarationLocationReference or body.declaration_location_reference),
					}
				end
				if not same_value(w, err_msg, result) then
					self:update(w.id, { error = err_msg, result = result })
				end
				results[w.id] = self:get(w.id)
				step(i + 1)
			end)
		end
		step(1)
	end

	if opts.frame_id then
		run(opts.frame_id)
		return
	end

	local thread_id = opts.thread_id or session.stopped.thread_id
	if not thread_id then
		self:reset_results()
		if cb then
			cb(nil, {})
		end
		return
	end
	session:stack_trace(thread_id, function(err, frames)
		if refresh_gen ~= self._refresh_gen then
			return
		end
		local frame_id = not err and frames and frames[1] and frames[1].id
		if not frame_id then
			self:reset_results()
			if cb then
				cb(err, {})
			end
			return
		end
		run(frame_id)
	end)
end

--- 落盘/读回（只存表达式，不存结果）。
function M.dump(watches)
	local out = {}
	for _, w in ipairs(watches or {}) do
		table.insert(out, {
			expression = w.expression,
			label = w.label,
			enabled = w.enabled,
		})
	end
	return out
end

function M.load(items)
	local out = {}
	for _, item in ipairs(items or {}) do
		if type(item) == "string" then
			item = { expression = item }
		end
		if type(item) == "table" and type(item.expression) == "string" then
			table.insert(out, {
				expression = item.expression,
				label = item.label,
				enabled = item.enabled ~= false,
			})
		end
	end
	return out
end

M.Watch = Watch
M.MAX_WATCHES = MAX_WATCHES

return M
