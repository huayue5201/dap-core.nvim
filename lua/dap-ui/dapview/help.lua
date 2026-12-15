-- dap-ui/dapview/help.lua
-- 帮助浮窗的纯函数部分：从当前 buffer 的真实键位映射生成帮助文本，
-- 避免"帮助里写的键位"和实际映射漂移（尼尔森原则 6/10：识别而非回忆、帮助与文档）。

local M = {}

--- 把 nvim_buf_get_keymap 风格的列表整理成帮助行。
---@param maps table[] { lhs:string, desc:string? }
---@param title string?
---@return string[]
function M.format(maps, title)
	local lines = {}
	if title and title ~= "" then
		lines[#lines + 1] = title
	end
	local rows = {}
	for _, m in ipairs(maps or {}) do
		local desc = tostring(m.desc or "")
		if desc ~= "" then
			desc = desc:gsub("^dap%-view: ", "")
			rows[#rows + 1] = { lhs = tostring(m.lhs or ""), desc = desc }
		end
	end
	table.sort(rows, function(a, b)
		if a.desc == b.desc then
			return a.lhs < b.lhs
		end
		return a.desc < b.desc
	end)
	for _, r in ipairs(rows) do
		local pad = math.max(1, 16 - #r.lhs)
		lines[#lines + 1] = "  " .. r.lhs .. string.rep(" ", pad) .. r.desc
	end
	return lines
end

return M
