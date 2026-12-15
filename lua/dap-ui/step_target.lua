-- dap-ui/step_target.lua
-- "步进到指定目标"（stepInTargets）：adapter 报告当前行里能步进进去的候选函数，
-- 选一个之后发 stepIn 带 targetId。
--
-- 和其它 UI 动作一样：查询走 core.query，结束走 core.apply(session.step)，
-- 自己不猜帧——没有显式 frame_id 时用栈顶帧（向 core 查 stack_trace 拿）。

local M = {}

local function schedule(fn)
	if vim.in_fast_event() then
		vim.schedule(fn)
	else
		fn()
	end
end

local function label(target)
	local t = target
	if type(t) == "string" then
		return t
	end
	local parts = {}
	if t.name then
		table.insert(parts, t.name)
	end
	if t.line and t.line ~= "" then
		table.insert(parts, "@" .. tostring(t.line))
	end
	if t.column then
		table.insert(parts, ":" .. tostring(t.column))
	end
	return #parts > 0 and table.concat(parts, " ") or tostring(t.id)
end

--- 列出候选（纯数据，供测试/其它 UI 用）。
---@param opts { frame_id?:any, session_id?:string }?
---@param cb function(err, targets)
function M.list(opts, cb)
	opts = opts or {}
	local core = require("dap-core")
	local snap = core.snapshot()
	if not snap.stopped then
		return cb({ code = "not_stopped", message = "session is not stopped" }, {})
	end
	if snap.capabilities_known and (snap.capabilities or {}).supportsStepInTargetsRequest ~= true then
		return cb({ code = "unsupported", message = "adapter does not support stepInTargets" }, {})
	end
	local function fetch(frame_id)
		if not frame_id then
			return cb({ code = "no_frame", message = "no frame for stepInTargets" }, {})
		end
		core.query("step_in_targets", { frame_id = frame_id, session_id = opts.session_id }, function(err, targets)
			cb(err, targets or {})
		end)
	end
	if opts.frame_id then
		return fetch(opts.frame_id)
	end
	local thread_id = snap.stopped and snap.stopped.thread_id
	if not thread_id then
		return cb({ code = "no_thread", message = "no thread for stepInTargets" }, {})
	end
	core.query("stack_trace", { thread_id = thread_id, session_id = opts.session_id }, function(err, resp)
		if err then
			return cb(err, {})
		end
		local frames = resp or {}
		fetch(frames[1] and frames[1].id)
	end)
end

--- 弹出选择器，选中后 stepIn(targetId)。targets 为空时退回普通 stepIn。
---@param opts { frame_id?:any, session_id?:string, thread_id?:any, on_done?:function(result, err) }?
function M.pick(opts)
	opts = opts or {}
	local core = require("dap-core")
	M.list(opts, function(err, targets)
		if err then
			schedule(function()
				vim.notify("dap-ui: " .. tostring(err.message or err.code or err), vim.log.levels.WARN)
			end)
			return
		end
		if #targets == 0 then
			local res, serr = core.apply({
				type = "session.step",
				kind = "stepIn",
				thread_id = opts.thread_id,
				session_id = opts.session_id,
			})
			if opts.on_done then
				opts.on_done(res, serr)
			end
			return
		end
		local labels = {}
		for i, t in ipairs(targets) do
			labels[i] = label(t)
		end
		schedule(function()
			vim.ui.select(labels, { prompt = "Step into", kind = "dap-step-target" }, function(choice, idx)
				if not choice or not idx then
					return
				end
				local target = targets[idx]
				local res, serr = core.apply({
					type = "session.step",
					kind = "stepIn",
					target_id = target.id,
					thread_id = opts.thread_id,
					session_id = opts.session_id,
				})
				if opts.on_done then
					opts.on_done(res, serr)
				end
			end)
		end)
	end)
end

return M
