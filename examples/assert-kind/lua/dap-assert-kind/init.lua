-- dap-assert-kind
-- 第三方断点类型示例：`assert` 断点。
--
-- 目标不是功能多强，而是验证一件事：不修改 dap-core、不碰它内部模块，
-- 只靠公开 API（core.register_breakpoint_kind）就能新增一种断点类型，
-- 并且这种类型能自己决定：锚点怎么解析、需要哪些 payload 字段、
-- 怎么和 source 断点合组、怎么编码成 DAP 元素、怎么持久化。
--
-- 语义：在 `assert <expr>` 这一行下断点，但只在断言**为假**时停下。
-- 编码时把 `<expr>` 变成 DAP 的 condition `not (<expr>)`，所以不依赖 adapter 懂 assert。

local util = require("dap-core.util")

local M = {}

M.kind = "assert"

--- 纯函数：从一行源码里取出 assert 的表达式。
--- 支持 `assert x > 0` / `assert(x > 0)` / `assert(x > 0, "msg")` / `assert x > 0, "msg"`
---@param text string?
---@return string?
function M.parse(text)
	if type(text) ~= "string" then
		return nil
	end
	local rest
	-- assert(...) 形式：取括号内，再按顶层逗号切掉 message
	local inner = text:match("^%s*assert%s*%((.*)%)%s*$")
	if inner then
		rest = inner
	else
		rest = text:match("^%s*assert%s+(.+)$")
	end
	if not rest then
		return nil
	end
	-- 去掉尾部的 message（只处理同一行里的最后一个逗号，够用且不引入 parser）
	local depth, cut = 0, nil
	for i = 1, #rest do
		local c = rest:sub(i, i)
		if c == "(" or c == "[" or c == "{" then
			depth = depth + 1
		elseif c == ")" or c == "]" or c == "}" then
			depth = depth - 1
		elseif c == "," and depth == 0 then
			cut = cut or i
		end
	end
	if cut then
		rest = rest:sub(1, cut - 1)
	end
	rest = vim and vim.trim and vim.trim(rest) or rest:gsub("^%s+", ""):gsub("%s+$", "")
	if rest == "" then
		return nil
	end
	return rest
end

--- 只在 buffer 已加载时读行；这是个"编辑器相关"的扩展点，
--- core 不替你做这件事（core 不碰 buffer）。
local function line_text(anchor)
	local bufnr = anchor.bufnr
	if not bufnr and type(anchor.path) == "string" then
		local ok, found = pcall(vim.fn.bufnr, anchor.path)
		if ok and found and found > 0 then
			bufnr = found
		end
	end
	if not bufnr or not vim.api.nvim_buf_is_loaded(bufnr) then
		return nil, anchor.path
	end
	local line = anchor.line
	if type(line) ~= "number" then
		return nil, anchor.path
	end
	return vim.api.nvim_buf_get_lines(bufnr, line - 1, line, false)[1], anchor.path
end

--- 描述符：这就是"新增一种断点类型"的全部内容。
M.descriptor = {
	name = M.kind,
	label = "Assert breakpoint",
	position = "source",
	scope = "buffer",
	request = "setBreakpoints",
	-- 与 source 断点同 request + 同 scope，所以自动合组、一次请求发出去
	order = 15,
	persist = { "source", "line", "expression" },
	required = { "source", "line", "expression" },

	validate = function(payload)
		if type(payload.source) ~= "table" or type(payload.source.path) ~= "string" then
			return false, "payload.source.path is required"
		end
		if type(payload.line) ~= "number" or payload.line < 1 then
			return false, "payload.line must be a positive number"
		end
		if type(payload.expression) ~= "string" or payload.expression == "" then
			return false, "payload.expression is required"
		end
		if payload.expression:find("\n") then
			return false, "payload.expression must be single line"
		end
		return true
	end,

	-- 锚点 → payload：这一行没有 assert 语句时返回 nil，
	-- 于是 core.resolve() 不会把 assert 断点列为这一行的候选类型。
	from_anchor = function(anchor)
		if type(anchor) ~= "table" or type(anchor.line) ~= "number" then
			return nil
		end
		local text, path = line_text(anchor)
		if not text or not path then
			return nil
		end
		local expr = M.parse(text)
		if not expr then
			return nil
		end
		return { source = { path = path }, line = anchor.line, expression = expr }
	end,

	matches = function(payload, anchor)
		return type(payload.source) == "table" and payload.source.path == anchor.path and payload.line == anchor.line
	end,

	-- DAP 元素：assert 断点就是"带 condition 的源码断点"
	encode = function(bp)
		local p = bp.payload
		return {
			line = p.line,
			condition = "not (" .. p.expression .. ")",
			hitCondition = util.non_empty(p.hit_condition) and p.hit_condition or nil,
			logMessage = util.non_empty(p.log_message) and p.log_message or nil,
		}
	end,

	-- adapter 回报的行号可能被调整（比如格式化后），这里跟着走
	decode = function(el, bp)
		if el.line then
			bp.payload.line = el.line
		end
		return bp
	end,
}

function M.setup()
	return require("dap-core").register_breakpoint_kind(M.kind, M.descriptor)
end

return M
