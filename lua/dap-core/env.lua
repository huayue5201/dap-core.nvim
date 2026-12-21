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
			-- 事件可能来自 socket 回调（fast event context），此时 vim.notify 会报 E5560
			local function show()
				vim.notify(tostring(msg), level or vim.log.levels.INFO, { title = "dap-core" })
			end
			if vim.in_fast_event() then
				vim.schedule(show)
			else
				show()
			end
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
		-- ${workspaceFolder} / ${file} 的默认来源（纯 Lua 宿主返回 nil，由调用方显式传入）
		cwd = function()
			return vim and vim.fn and vim.fn.getcwd() or nil
		end,
		schedule = function(fn)
			if _G.vim and vim.schedule then
				vim.schedule(fn)
			else
				fn()
			end
		end,
		filetype = function()
			if vim and vim.bo then
				return vim.bo.filetype
			end
			return nil
		end,
		current_file = function()
			if not (vim and vim.fn) then
				return nil
			end
			local f = vim.fn.expand("%:p")
			return f ~= "" and f or nil
		end,
		now = function()
			local luv = get_uv()
			return luv and luv.now() or os.time() * 1000
		end,
		-- runInTerminal 的降级实现：把命令 spawn 出去，但不开终端窗口
		-- （debuggee 会跑，输出看不见）。UI 层应当用 env.configure{ run_in_terminal = ... }
		-- 换成真正的终端窗口；core 只要求它能启动进程并回报 pid。
		---@param spec { kind:string?, cwd:string?, args:string[], env:table?, title:string? }
		---@param cb fun(body:table)
		---@return boolean ok
		run_in_terminal = function(spec, cb)
			local luv = get_uv()
			if not luv or type(spec.args) ~= "table" or #spec.args == 0 then
				return false
			end
			local cmd = spec.args[1]
			local args = {}
			for i = 2, #spec.args do
				args[#args + 1] = spec.args[i]
			end
			local env_list = nil
			if spec.env and vim and vim.fn then
				local base = vim.fn.environ()
				for k, v in pairs(spec.env) do
					base[k] = v
				end
				env_list = {}
				for k, v in pairs(base) do
					env_list[#env_list + 1] = k .. "=" .. tostring(v)
				end
			end
			local cwd = spec.cwd
			if cwd == "" then
				cwd = nil
			end
			local handle, pid
			local ok = pcall(function()
				handle, pid = luv.spawn(cmd, {
					args = args,
					cwd = cwd,
					env = env_list,
					stdio = { nil, nil, nil },
				}, function()
					if handle and not handle:is_closing() then
						handle:close()
					end
				end)
			end)
			if not ok or not handle then
				return false
			end
			-- 保留 handle 引用，进程退出时由回调关闭（否则子进程无人回收）
			cb({ processId = pid, shellProcessId = pid })
			return true
		end,
		log = function() end,
	}
end

local current = nil
local all_overrides = {}

local function merged(overrides)
	local base = default_env()
	if overrides then
		for k, v in pairs(overrides) do
			base[k] = v
		end
	end
	return base
end

--- 注入/覆盖环境能力。
---
--- 关键：**原地更新**，不是换一张新表。会话在创建时就把 env 表存了自己身上，
--- 换表会让"后装的能力"（典型：dap-ui 在 core.setup 之后才装 runInTerminal）
--- 对已存在的会话不可见，adapter 那边就会收到 supportsRunInTerminalRequest=false。
---@param overrides table?
function M.configure(overrides)
	for k, v in pairs(overrides or {}) do
		all_overrides[k] = v
	end
	local base = merged(all_overrides)
	if current == nil then
		current = base
		return
	end
	for k in pairs(current) do
		current[k] = nil
	end
	for k, v in pairs(base) do
		current[k] = v
	end
end

---@return table
function M.get()
	if not current then
		current = merged(all_overrides)
	end
	return current
end

function M.notify(msg, level)
	M.get().notify(msg, level)
end

return M
