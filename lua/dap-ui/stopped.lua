-- dap-ui/stopped.lua
-- 停住的那一行：高亮 +（可选）跳过去。
--
-- core 的 stopped 事件只给 thread_id，没有"停在哪一行"——位置必须问 adapter。
-- 所以这里做一件事：stopped → query stack_trace → 取 0 号帧 → 贴高亮。
-- 失败就静默降级（adapter 可能不支持 stackTrace 或者线程已经没了）。

local render = require("dap-ui.render")
local util = require("dap-ui.util")

local M = {}

local NS_NAME = "dap-ui-stopped"
local ns = nil
local current -- { bufnr, path, line }
local opts = {}

function M.setup(o)
	opts = o or {}
	local group = opts.hl_group or "DapCoreStoppedLine"
	local hl = opts.highlight
	if type(hl) == "string" then
		hl = { link = hl }
	end
	if hl == false then
		hl = nil
	end
	if hl ~= nil then
		vim.api.nvim_set_hl(0, group, hl)
	else
		-- 未显式配置颜色时保留用户自己 :hi 的定义
		vim.api.nvim_set_hl(0, group, { bg = "#3a3f4b", default = true })
	end
end

local function namespace()
	if not ns then
		ns = vim.api.nvim_create_namespace(NS_NAME)
	end
	return ns
end

function M.clear()
	-- buffer 操作不允许在 fast event context 里做（事件来自 socket 回调）
	if vim.in_fast_event() then
		util.schedule(M.clear)
		return
	end
	if not ns or not current then
		current = nil
		return
	end
	if current.bufnr and vim.api.nvim_buf_is_valid(current.bufnr) then
		vim.api.nvim_buf_clear_namespace(current.bufnr, ns, 0, -1)
	end
	current = nil
end

local function buf_for(path)
	local bufnr = vim.fn.bufnr(path)
	if bufnr == -1 then
		return nil
	end
	if not vim.api.nvim_buf_is_valid(bufnr) then
		return nil
	end
	return bufnr
end

---@param frame { path:string?, line:integer?, source:table? }
---@param opts { jump:boolean? }
function M.show(frame, opts)
	-- 事件是从 socket 回调里来的（fast event context），里面不能调 vim.fn.*
	if vim.in_fast_event() then
		util.schedule(function()
			M.show(frame, opts)
		end)
		return
	end
	M.clear()
	local row = render.stopped_row(frame)
	if not row then
		return
	end
	local bufnr = buf_for(row.path)
	if not bufnr then
		return
	end
	local last = vim.api.nvim_buf_line_count(bufnr)
	local lnum = math.max(1, math.min(row.line, last))
	local group = opts.hl_group or row.hl
	pcall(vim.api.nvim_buf_set_extmark, bufnr, namespace(), lnum - 1, 0, {
		line_hl_group = group,
		priority = tonumber(opts.priority) or 200,
	})
	current = { bufnr = bufnr, path = row.path, line = lnum }

	if opts and opts.jump then
		local win = vim.api.nvim_get_current_win()
		vim.api.nvim_win_set_buf(win, bufnr)
		pcall(vim.api.nvim_win_set_cursor, win, { lnum, 0 })
	end
end

--- stopped 事件入口：自己去问 adapter 停在哪。
---@param core table dap-core 模块
---@param payload table session.stopped 的 payload
---@param opts { jump:boolean? }
function M.on_stopped(core, payload, opts)
	local thread_id = payload and (payload.thread_id or (payload.session and payload.session.thread_id))
	if not thread_id then
		return
	end
	core.query("stack_trace", { thread_id = thread_id, levels = 1 }, function(err, frames)
		if err or type(frames) ~= "table" or not frames[1] then
			return
		end
		M.show(frames[1], opts)
	end)
end

return M
