-- dap-core/state.lua
-- 显式状态机。这是与 nvim-dap 最大的结构性差异：
-- 状态不是散落的布尔字段，而是有限集合 + 转移表 + 守卫。
--
--   detached → starting → initializing → configuring → running ⇄ stopped
--                                    ↘ terminating → terminated → detached
--   任意状态都可能 → detached（adapter 断开 / 用户终止）

local Err = require("dap-core.error")

local M = {}

M.STATES = {
	"detached",
	"starting",
	"initializing",
	"configuring",
	"running",
	"stopped",
	"terminating",
	"terminated",
}

local TRANSITIONS = {
	detached = { starting = true },
	starting = { initializing = true, detached = true },
	initializing = { configuring = true, detached = true },
	configuring = { running = true, detached = true },
	running = { stopped = true, terminating = true, detached = true },
	stopped = { running = true, terminating = true, detached = true },
	terminating = { terminated = true, detached = true },
	terminated = { detached = true },
}

M.TRANSITIONS = TRANSITIONS

local Machine = {}
Machine.__index = Machine

---@param opts table? { on_transition = fun(from:string, to:string, meta:table?) }
function M.new(opts)
	return setmetatable({
		_state = "detached",
		_meta = nil,
		_on_transition = opts and opts.on_transition or nil,
	}, Machine)
end

function Machine:get()
	return self._state
end

function Machine:is(s)
	if type(s) == "table" then
		for _, v in ipairs(s) do
			if self._state == v then
				return true
			end
		end
		return false
	end
	return self._state == s
end

function Machine:can(to)
	local allowed = TRANSITIONS[self._state]
	return allowed ~= nil and allowed[to] == true
end

---@return boolean ok, table? err
function Machine:to(to, meta)
	if not TRANSITIONS[to] then
		return false, Err.new("unknown_state", "unknown state: " .. tostring(to), { from = self._state })
	end
	if self._state == to then
		return true -- 幂等：重复进入同一状态不报错
	end
	if not self:can(to) then
		return false,
			Err.new("illegal_transition", string.format("illegal transition %s → %s", self._state, to), {
				from = self._state,
				to = to,
			})
	end
	local from = self._state
	self._state = to
	self._meta = meta
	if self._on_transition then
		self._on_transition(from, to, meta)
	end
	return true
end

--- 非法转移直接抛错（用于内部不变量）
function Machine:assert(to, meta)
	local ok, err = self:to(to, meta)
	if not ok then
		error(err, 2)
	end
	return ok
end

function Machine:meta()
	return self._meta
end

return M
