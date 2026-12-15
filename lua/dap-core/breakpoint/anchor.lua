-- dap-core/breakpoint/anchor.lua
-- 断点的源码锚点：记住断点所在行的文本与相邻行，文件变化后重新找回原来的行。
--
-- 只存"用户意图"的辅助信息：行内容 + 前后一行，不参与协议 payload。
-- 定位优先精确行文本，其次用前后行上下文；多个候选取离原行最近的。

local M = {}

local function trim(s)
	s = tostring(s or "")
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end
M.trim = trim

--- 捕获某一行的锚点（lines 为 1-based 数组）。
function M.capture(lines, line)
	if type(lines) ~= "table" or type(line) ~= "number" then
		return nil
	end
	if lines[line] == nil then
		return nil
	end
	return {
		text = trim(lines[line]),
		before = line > 1 and trim(lines[line - 1]) or "",
		after = lines[line + 1] ~= nil and trim(lines[line + 1]) or "",
	}
end

local function score_at(lines, i, anchor)
	local text = trim(lines[i])
	local before = i > 1 and trim(lines[i - 1]) or ""
	local after = lines[i + 1] ~= nil and trim(lines[i + 1]) or ""
	local text_ok = anchor.text ~= "" and text == anchor.text
	local before_ok = anchor.before ~= "" and before == anchor.before
	local after_ok = anchor.after ~= "" and after == anchor.after
	if anchor.text ~= "" then
		if not text_ok and not (before_ok and after_ok) then
			return nil
		end
		return (text_ok and 8 or 0) + (before_ok and 2 or 0) + (after_ok and 2 or 0)
	end
	-- 空行本身没有辨识度：必须靠相邻行（至少一边匹配，且另一边为空或也匹配）
	if not (before_ok or after_ok) then
		return nil
	end
	if anchor.before ~= "" and not before_ok then
		return nil
	end
	if anchor.after ~= "" and not after_ok then
		return nil
	end
	return (before_ok and 2 or 0) + (after_ok and 2 or 0)
end

--- 在 lines 中找锚点对应的行号；找不到或无法确定返回 nil。
function M.locate(lines, line, anchor, opts)
	if type(lines) ~= "table" or type(anchor) ~= "table" then
		return nil
	end
	if anchor.text == nil and anchor.before == nil and anchor.after == nil then
		return nil
	end
	local expected = tonumber(line) or 1
	local radius = opts and tonumber(opts.radius) or nil
	local lo, hi = 1, #lines
	if radius then
		lo = math.max(1, expected - radius)
		hi = math.min(#lines, expected + radius)
	end
	local best_line, best_score, best_dist
	for i = lo, hi do
		local score = score_at(lines, i, anchor)
		if score then
			local dist = math.abs(i - expected)
			if not best_score or score > best_score or (score == best_score and dist < best_dist) then
				best_line, best_score, best_dist = i, score, dist
			end
		end
	end
	return best_line
end

--- 读取路径对应的行：已加载的 buffer 优先（包含未保存修改），否则读磁盘。
function M.read_lines(path)
	if type(path) ~= "string" or path == "" then
		return nil
	end
	if vim and vim.fn and vim.fn.bufnr and vim.api then
		local ok, buf = pcall(vim.fn.bufnr, path)
		if ok and type(buf) == "number" and buf ~= -1 then
			local ok_valid, valid = pcall(vim.api.nvim_buf_is_valid, buf)
			local ok_loaded, loaded = pcall(vim.api.nvim_buf_is_loaded, buf)
			if ok_valid and valid and ok_loaded and loaded then
				local ok_lines, lines = pcall(vim.api.nvim_buf_get_lines, buf, 0, -1, false)
				if ok_lines and type(lines) == "table" then
					return lines
				end
			end
		end
	end
	local f = io.open(path, "r")
	if not f then
		return nil
	end
	local lines = {}
	for l in f:lines() do
		lines[#lines + 1] = l
	end
	f:close()
	return lines
end

return M
