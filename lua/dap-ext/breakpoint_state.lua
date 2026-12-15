-- dap-ext/breakpoint_state.lua
-- 按项目自动持久化断点：重启 Neovim 后仍保留，切换项目（cwd）自动换一套。
--
-- 只存用户意图（core 的 persist 白名单），不存 verified 状态/adapter id/命中次数。
-- 文件默认在 stdpath("state")/dap-core/breakpoints/<项目名-hash>.json。
local M = {}

local state = {
	enabled = false,
	dir = nil,
	root = nil,
	suppress = false,
	timer = nil,
	handles = {},
	augroup = nil,
}

local function default_dir()
	if vim and vim.fn and vim.fn.stdpath then
		local dir = vim.fn.stdpath("state") or vim.fn.stdpath("cache")
		return dir .. "/dap-core/breakpoints"
	end
	return "/tmp/dap-core-breakpoints"
end

local function default_root()
	if vim and vim.fn and vim.fn.getcwd then
		return vim.fn.getcwd()
	end
	return "/"
end

--- 纯函数：项目根 → 断点文件名（便于单测）。
function M.file_for(root, dir)
	root = tostring(root or "/")
	dir = dir or state.dir or default_dir()
	local safe = root:gsub("^/", ""):gsub("[^%w%-_%.]", "_")
	if #safe > 80 then
		safe = safe:sub(-80)
	end
	local hash = ""
	if vim and vim.fn and vim.fn.sha256 then
		hash = vim.fn.sha256(root):sub(1, 12) .. "-"
	end
	return dir .. "/" .. hash .. safe .. ".json"
end

local function cancel_timer()
	if state.timer then
		pcall(state.timer.stop)
		pcall(state.timer.close)
		state.timer = nil
	end
end

local function save_now(opts)
	opts = opts or {}
	if state.suppress and not opts.force then
		return false
	end
	if not state.root then
		return false
	end
	local ok, core = pcall(require, "dap-core")
	if not ok then
		return false
	end
	local path = M.file_for(state.root, state.dir)
	if vim and vim.fn and vim.fn.mkdir then
		pcall(vim.fn.mkdir, vim.fn.fnamemodify(path, ":h"), "p")
	end
	local ok_call, saved, err = pcall(core.save_breakpoints, path)
	if not ok_call or not saved then
		if vim and vim.notify and not opts.quiet then
			local reason = ok_call and err or saved
			vim.schedule(function()
				vim.notify("dap: failed to save breakpoints: " .. tostring(reason), vim.log.levels.WARN)
			end)
		end
		return false
	end
	return true
end

local function schedule_save()
	if state.suppress then
		return
	end
	cancel_timer()
	local uv = vim and (vim.uv or vim.loop)
	if not uv then
		return
	end
	local timer = uv.new_timer()
	if not timer then
		return
	end
	state.timer = timer
	timer:start(300, 0, function()
		vim.schedule(function()
			cancel_timer()
			save_now()
		end)
	end)
end

--- 读取当前项目的断点（追加到 store）。
function M.load(opts)
	opts = opts or {}
	local root = opts.root or state.root or default_root()
	local ok, core = pcall(require, "dap-core")
	if not ok then
		return 0
	end
	local file = M.file_for(root, state.dir)
	if vim and vim.fn and vim.fn.filereadable and vim.fn.filereadable(file) == 0 then
		return 0
	end
	local count = core.load_breakpoints(file)
	return type(count) == "number" and count or 0
end

--- 切换项目：保存旧项目 → 清空 store → 载入新项目。
function M.switch(root, opts)
	opts = opts or {}
	root = root or default_root()
	if root == state.root then
		return 0
	end
	save_now({ force = true })
	state.suppress = true
	local ok, core = pcall(require, "dap-core")
	if ok then
		pcall(core.apply, { type = "breakpoint.clear" })
	end
	state.root = root
	local count = M.load({ root = root })
	state.suppress = false
	return count
end

function M.save()
	return save_now()
end

function M.root()
	return state.root
end

--- 停掉监听并把 enabled 置回 false，但**不保存**当前 store（detach 用于 core.setup 重建 store 前）。
function M.detach()
	cancel_timer()
	for _, h in ipairs(state.handles) do
		pcall(function()
			if type(h) == "table" and h.close then
				h.close()
			elseif type(h) == "function" then
				h()
			end
		end)
	end
	state.handles = {}
	if state.augroup and vim and vim.api then
		pcall(vim.api.nvim_del_augroup_by_id, state.augroup)
		state.augroup = nil
	end
	state.enabled = false
end

--- 启用按项目断点持久化。
---@param opts { dir:string?, root:string?, notify:boolean? }?
function M.setup(opts)
	opts = opts or {}
	if state.enabled then
		-- 不能走 disable()：它会 save_now 当前（可能已被 core.setup 换成新）的 store，
		-- 把磁盘上的旧断点覆盖成空文件。这里只摘监听，随后从磁盘重新读。
		M.detach()
	end
	state.enabled = true
	state.dir = opts.dir or default_dir()
	state.root = opts.root or default_root()
	state.suppress = true
	local count = M.load({ root = state.root })
	state.suppress = false
	state.notified = state.notified or {}
	if
		opts.notify ~= false
		and count > 0
		and not state.notified[state.root]
		and vim
		and vim.schedule
		and vim.notify
	then
		state.notified[state.root] = true
		vim.schedule(function()
			vim.notify("dap: restored " .. tostring(count) .. " breakpoint(s)", vim.log.levels.INFO)
		end)
	end
	local ok, core = pcall(require, "dap-core")
	if ok then
		local events = {
			"breakpoint.added",
			"breakpoint.removed",
			"breakpoint.cleared",
			"breakpoint.patched",
			"breakpoint.updated",
			"breakpoint.restored",
		}
		for _, ev in ipairs(events) do
			local h = core.on(ev, function()
				schedule_save()
			end)
			state.handles[#state.handles + 1] = h
		end
	end
	if vim and vim.api and vim.api.nvim_create_augroup then
		state.augroup = vim.api.nvim_create_augroup("DapCoreBreakpointState", { clear = true })
		vim.api.nvim_create_autocmd("DirChanged", {
			group = state.augroup,
			callback = function()
				M.switch(vim.fn.getcwd())
			end,
		})
		vim.api.nvim_create_autocmd("VimLeavePre", {
			group = state.augroup,
			callback = function()
				cancel_timer()
				save_now({ force = true })
			end,
		})
	end
	return M
end

function M.disable()
	cancel_timer()
	save_now({ force = true })
	for _, h in ipairs(state.handles) do
		pcall(function()
			if type(h) == "table" and h.close then
				h.close()
			elseif type(h) == "function" then
				h()
			end
		end)
	end
	state.handles = {}
	if state.augroup and vim and vim.api then
		pcall(vim.api.nvim_del_augroup_by_id, state.augroup)
		state.augroup = nil
	end
	state.enabled = false
end

function M._state()
	return state
end

return M
