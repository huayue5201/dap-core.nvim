-- 当前在 UI 里选中的栈帧（scopes 树/面板点选），hover 等按它求值。
local M = { selected = nil }

function M.set(frame_id)
	M.selected = frame_id
end

function M.get()
	return M.selected
end

function M.clear()
	M.selected = nil
end

return M
