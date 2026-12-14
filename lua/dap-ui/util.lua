-- dap-ui/util.lua
-- 一条规矩的落地点：DAP 事件和 core.query 的回调都跑在 socket 回调里（fast event
-- context），那里连 vim.fn.* / nvim_win_is_valid 都不能调，会报
--   E5560: ... must not be called in a fast event context
-- 而且一旦套了 pcall 就会变成"模型变了、屏幕没变"。所以所有 handler 的第一件事
-- 就是过一下这里的 schedule。

local M = {}

--- 把 fn 拉回主循环执行；已经在主循环里就立即执行。
function M.schedule(fn)
	if vim.in_fast_event() then
		vim.schedule(fn)
	else
		fn()
	end
end

--- 总是推迟到主循环（用于合并同一轮事件里的多次重绘）。
function M.defer(fn)
	vim.schedule(fn)
end

return M
