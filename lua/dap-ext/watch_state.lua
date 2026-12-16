-- dap-ext/watch_state.lua
-- 按项目自动持久化 watch：重启 Neovim 后仍保留，切换项目（cwd）自动换一套。
--
-- 只存用户意图（expression/label/enabled 与顺序），不存求值结果/错误/UI 展开状态。
-- 文件默认在 stdpath("state")/dap-core/watches/<项目名-hash>.json。
-- 显式传 file 时为单文件模式（等价于 watch_file），不随项目切换。
local M = {}

local state = {
	enabled = false,
	dir = nil,
	root = nil,
	file = nil,
	suppress = false,
	notify = true,
	timer = nil,
	handles = {},
	augroup = nil,
}

local function default_dir()
	if vim and vim.fn and vim.fn.stdpath then
		local dir = vim.fn.stdpath("state") or vim.fn.stdpath("cache")
		return dir .. "/dap-core/watches"
	end
	return "/tmp/dap-core-watches"
end

local function default_root()
	if vim and vim.fn and vim.fn.getcwd then
		return vim.fn.getcwd()
	end
	return "/"
end

--- 纯函数：项目根 → watch 文件名（便于单测）。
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

local function current_path()
	if state.file then
		return state.file
	end
	if not state.root then
		return nil
	end
	return M.file_for(state.root, state.dir)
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
	local path = current_path()
	if not path then
		return false
	end
	local ok, core = pcall(require, "dap-core")
	if not ok then
		return false
	end
	if vim and vim.fn and vim.fn.mkdir then
		pcall(vim.fn.mkdir, vim.fn.fnamemodify(path, ":h"), "p")
	end
	local ok_call, saved, err = pcall(core.save_watches, path)
	if not ok_call or not saved then
		if vim and vim.notify and state.notify and not opts.quiet then
			local reason = ok_call and err or saved
			vim.schedule(function()
				vim.notify("dap: failed to save watches: " .. tostring(reason), vim.log.levels.WARN)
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

--- 读取 watch（追加/合并到当前列表；同 expression 会更新已有项而不是重复添加）。
function M.load(opts)
	opts = opts or {}
	local path = state.file or opts.file
	if not path then
		local root = opts.root or state.root or default_root()
		path = M.file_for(root, state.dir)
	end
	if vim and vim.fn and vim.fn.filereadable and vim.fn.filereadable(path) == 0 then
		return 0
	end
	local ok, core = pcall(require, "dap-core")
	if not ok then
		return 0
	end
	local count = core.load_watches(path)
	return type(count) == "number" and count or 0
end

--- 切换项目：保存旧项目 → 清空列表 → 载入新项目。
function M.switch(root, opts)
	opts = opts or {}
	if state.file then
		return 0
	end
	root = root or default_root()
	if root == state.root then
		return 0
	end
	save_now({ force = true })
	state.suppress = true
	local ok, core = pcall(require, "dap-core")
	if ok then
		pcall(core.apply, { type = "watch.clear" })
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

function M.path()
	return current_path()
end

--- 停掉监听并把 enabled 置回 false，但**不保存**当前列表（detach 用于 core.setup 重建 ctx 前）。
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

--- 启用 watch 持久化。
---@param opts { dir:string?, root:string?, file:string?, notify:boolean? }?
function M.setup(opts)
	opts = opts or {}
	if state.enabled then
		-- 不能走 disable()：它会 save_now 当前（可能已被 core.setup 换成新）的列表，
		-- 把磁盘上的旧 watch 覆盖成空文件。这里只摘监听，随后从磁盘重新读。
		M.detach()
	end
	state.enabled = true
	state.notify = opts.notify ~= false
	state.file = opts.file
	if state.file then
		state.dir = nil
		state.root = nil
	else
		state.dir = opts.dir or default_dir()
		state.root = opts.root or default_root()
	end
	state.suppress = true
	local count = M.load()
	state.suppress = false
	if count > 0 then
		require("dap-core.log").write("info", "restored %d watch(es) from %s", count, tostring(current_path()))
	end
	local ok, core = pcall(require, "dap-core")
	if ok then
		for _, ev in ipairs({ "watch.added", "watch.removed", "watch.cleared" }) do
			local h = core.on(ev, function()
				schedule_save()
			end)
			state.handles[#state.handles + 1] = h
		end
		-- 只持久化用户意图开关；求值结果/错误和 reset 不触发保存。
		local h = core.on("watch.updated", function(p)
			if p and p.reason == "toggled" then
				schedule_save()
			end
		end)
		state.handles[#state.handles + 1] = h
	end
	if vim and vim.api and vim.api.nvim_create_augroup then
		state.augroup = vim.api.nvim_create_augroup("DapCoreWatchState", { clear = true })
		if not state.file then
			vim.api.nvim_create_autocmd("DirChanged", {
				group = state.augroup,
				callback = function()
					M.switch(vim.fn.getcwd())
				end,
			})
		end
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
