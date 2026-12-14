-- tests/integration_example_kind.lua
-- 第三方断点类型端到端（不需要 adapter）：注册 → 锚点解析 → 建断点 → 编码成 DAP 元素 → 落盘读回。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_example_kind.lua

vim.opt.rtp:append(vim.fn.getcwd())
vim.opt.rtp:append(vim.fn.getcwd() .. "/examples/assert-kind")

local core = require("dap-core")
local assert_kind = require("dap-assert-kind")

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what .. (detail and (" — " .. tostring(detail)) or ""))
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

core.setup({})
assert_kind.setup()

vim.cmd("edit " .. vim.fn.fnameescape(vim.fn.tempname() .. ".py"))
vim.api.nvim_buf_set_lines(0, 0, -1, false, {
	"def f(x):",
	'    assert x > 0, "x must be positive"',
	"    return x",
})
local path = vim.api.nvim_buf_get_name(0)

-- 1. 候选：assert 行上既有 source 也有 assert，且 source 仍是默认（order 更小）
local resolved = core.resolve({ path = path, line = 2 })
local kinds = {}
for _, c in ipairs(resolved.candidates) do
	kinds[c.kind] = c
end
check(kinds.source ~= nil, "assert 行仍然是 source 断点的候选")
check(kinds.assert ~= nil, "assert 行上多了 assert 候选")
check(resolved.candidates[1].kind == "source", "默认类型没变（order 决定）", resolved.candidates[1].kind)
check(kinds.assert and kinds.assert.payload.expression == "x > 0", "候选 payload 带表达式")

-- 2. 非 assert 行没有 assert 候选
local r2 = core.resolve({ path = path, line = 3 })
local has_assert = false
for _, c in ipairs(r2.candidates) do
	if c.kind == "assert" then
		has_assert = true
	end
end
check(not has_assert, "非 assert 行不提供 assert 候选")

-- 3. 建断点 + 编码
local res = core.apply({ type = "breakpoint.add_at", anchor = { path = path, line = 2 }, kind = "assert" })
check(res and res.breakpoint and res.breakpoint.kind == "assert", "建出了 assert 断点")
local bp = res and res.breakpoint
check(bp and bp.payload.expression == "x > 0", "payload 里有表达式", bp and bp.payload.expression)

local element = assert_kind.descriptor.encode(bp)
check(element.condition == "not (x > 0)", "编码成 DAP condition", element.condition)
check(element.line == 2, "编码带行号")

-- 4. 和 source 断点合组：同一个 setBreakpoints 请求
local snap = core.snapshot()
local groups = {}
for _, g in ipairs(core.breakpoints().registry:groups()) do
	groups[g.request] = (groups[g.request] or 0) + 1
end
check(groups.setBreakpoints == 1, "assert 与 source 合进了同一个组", tostring(groups.setBreakpoints))

-- 5. 落盘 → 读回（persist 白名单里带了 expression）
local file = vim.fn.tempname() .. ".json"
check(core.save_breakpoints(file), "保存断点")
core.apply({ type = "breakpoint.clear" })
local loaded = core.load_breakpoints(file)
check(type(loaded) == "number" and loaded > 0, "读回断点", loaded)
local back = core.snapshot().breakpoints.list
local found = nil
for _, b in ipairs(back) do
	if b.kind == "assert" then
		found = b
	end
end
check(found and found.payload.expression == "x > 0", "expression 持久化成功", found and found.payload.expression)
check(found and found.payload.source.path == path, "source 也回来了")

if #failures > 0 then
	print("\n" .. #failures .. " failed")
	vim.cmd("cq")
end
print("\nexample kind ok")
vim.cmd("qall!")
