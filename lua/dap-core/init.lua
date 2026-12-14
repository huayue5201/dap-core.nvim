-- dap-core/init.lua
-- 唯一公开门面。对外只暴露四件事：
--   apply(intent) / snapshot() / on(event) / register_breakpoint_kind
-- 以及一组异步 query（只读，走 adapter 往返）。
--
-- 没有任何 UI 依赖：这里不 require dap-core.ui（不存在），不调用 nvim_win_*，
-- 不打开输入框。因此可以在 headless / 测试 / 未来的 AI 宿主里直接使用。

local Bus = require("dap-core.bus")
local Err = require("dap-core.error")
local env_mod = require("dap-core.env")
local intent_mod = require("dap-core.intent")
local breakpoint_mod = require("dap-core.breakpoint")
local Session = require("dap-core.session")

local M = {}

local ctx = nil

---@param opts { env:table?, caps:table? }
---@return table ctx
function M.setup(opts)
	opts = opts or {}
	env_mod.configure(opts.env)
	local bus = Bus.new()
	local bps = breakpoint_mod.new({ bus = bus, env = env_mod.get() })
	local session = Session.new({ bus = bus, env = env_mod.get(), caps = opts.caps })
	bps.sync:attach(session)

	ctx = {
		bus = bus,
		breakpoints = bps,
		session = session,
		opts = opts,
	}

	-- 断点变更 → 标脏。只订阅"意图变化"事件，不订阅 breakpoint.status，
	-- 否则 sync 写回状态会形成回环。
	for _, ev in ipairs({
		"breakpoint.added",
		"breakpoint.updated",
		"breakpoint.removed",
		"breakpoint.cleared",
	}) do
		bus:on(ev, function(payload)
			if payload and payload.kind then
				bps.sync:mark_dirty(payload.kind)
			else
				bps.sync:invalidate()
			end
		end)
	end

	-- 配置阶段：断点必须先于 configurationDone 完成同步（P4 的时序边界）
	session:on_configure(function(done)
		bps.sync:flush_now(done)
	end, 10)

	return ctx
end

function M._ensure()
	if not ctx then
		M.setup()
	end
	return ctx
end

--- 写操作唯一入口。返回 result 或 nil + 结构化错误。
--- 契约：**永不抛异常**。任何内部错误都被规约成 table，便于脚本/AI 直接判断。
function M.apply(intent)
	local c = M._ensure()
	local ok, res, err = pcall(intent_mod.apply, c, intent)
	if not ok then
		return nil, Err.new("internal_error", tostring(res), { intent = intent })
	end
	return res, err
end

--- 读操作唯一入口。返回纯数据（可 JSON 序列化，可直接喂给 AI）。
function M.snapshot()
	local c = M._ensure()
	local snap = {
		phase = c.session:phase(),
		adapter = c.session.adapter and {
			type = c.session.adapter.type,
			request = c.session.adapter.request,
		} or nil,
		capabilities = c.session.caps:raw(),
		capabilities_known = c.session.caps:known(),
		threads = c.session.threads,
		breakpoints = c.breakpoints.store:snapshot(),
		kinds = (function()
			local out = {}
			for _, d in ipairs(c.breakpoints.registry:kinds()) do
				table.insert(out, {
					name = d.name,
					label = d.label,
					position = d.position,
					scope = d.scope,
					request = d.request,
					capability = d.capability,
					available = c.breakpoints.registry:enabled_for(d.name, c.session.caps),
				})
			end
			return out
		end)(),
	}
	return snap
end

--- 订阅。事件名见 DESIGN.md 第 4 节；返回可 off 的句柄。
function M.on(event, fn, opts)
	return M._ensure().bus:on(event, fn, opts)
end

function M.off(handle)
	if handle and handle.off then
		handle.off()
	end
end

function M.intents()
	return intent_mod.TYPES
end

--- 扩展点：注册一种新的断点类型（不改 core 任何文件）
function M.register_breakpoint_kind(name, descriptor)
	local c = M._ensure()
	return c.breakpoints.registry:register(name, descriptor)
end

--- 异步只读查询。core 只做协议层封装，不做语义（不回跳转、不弹窗）。
--- name ∈ threads | stack_trace | scopes | variables | evaluate | request
function M.query(name, args, cb)
	local s = M._ensure().session
	if name == "threads" then
		return s:threads(cb)
	elseif name == "stack_trace" then
		return s:stack_trace(args.thread_id, cb)
	elseif name == "scopes" then
		return s:scopes(args.frame_id, cb)
	elseif name == "variables" then
		return s:variables(args.reference, cb)
	elseif name == "evaluate" then
		return s:evaluate(args.expression, args.frame_id, args.context, cb)
	elseif name == "request" then
		return s:request(args.command, args.arguments, cb)
	end
	return nil, Err.new("unknown_query", "unknown query: " .. tostring(name))
end

-- ── 便捷访问（只读；写操作一律走 apply）────────────────────────────────────

function M.session()
	return M._ensure().session
end

function M.breakpoints()
	return M._ensure().breakpoints
end

--- 直接启动会话（等价于 apply({type="session.start", spec=...})）
function M.start(spec)
	return M.apply({ type = "session.start", spec = spec })
end

function M.stop(reason)
	return M.apply({ type = "session.stop", reason = reason })
end

return M
