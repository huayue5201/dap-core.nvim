-- dap-core/env.lua
-- 环境注入：core 不直接依赖 Neovim 的交互能力（notify / 定时器 / 调度）。
-- 默认实现用 vim，但只有在真正调用时才构造，便于在纯 Lua 测试宿主里 require。

local M = {}

local uv = nil
local function get_uv()
	if uv == nil then
		uv = vim and (vim.uv or vim.loop) or false
	end
	return uv or nil
end

local function default_env()
	return {
		notify = function(msg, level)
			vim.notify(tostring(msg), level or vim.log.levels.INFO, { title = "dap-core" })
		end,
		schedule = function(fn)
			vim.schedule(fn)
		end,
		---@param fn fun()
		---@param ms integer
		---@return fun() cancel
		set_timeout = function(fn, ms)
			local luv = get_uv()
			if not luv then
				return function() end
			end
			local timer = luv.new_timer()
			timer:start(ms, 0, function()
				timer:stop()
				timer:close()
				fn()
			end)
			return function()
				if not timer:is_closing() then
					timer:stop()
					timer:close()
				end
			end
		end,
		now = function()
			local luv = get_uv()
			return luv and luv.now() or os.time() * 1000
		end,
		log = function() end,
	}
end

local current = nil

local function merged(overrides)
	local base = default_env()
	if overrides then
		for k, v in pairs(overrides) do
			base[k] = v
		end
	end
	return base
end

---@param overrides table?
function M.configure(overrides)
	current = merged(overrides)
end

---@return table
function M.get()
	if not current then
		current = merged(nil)
	end
	return current
end

function M.notify(msg, level)
	M.get().notify(msg, level)
end

return M
