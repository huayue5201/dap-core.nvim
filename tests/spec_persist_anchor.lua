-- tests/spec_persist_anchor.lua
-- 持久化断點带源码锚点：代码插行/改行后重新加载能找回原来的行。
local anchor = require("dap-core.breakpoint.anchor")
local persist = require("dap-core.breakpoint.persist")
local breakpoint = require("dap-core.breakpoint")

local function write(path, lines)
	local f = assert(io.open(path, "w"))
	for _, l in ipairs(lines) do
		f:write(l .. "\n")
	end
	f:close()
end

describe("breakpoint anchor", function()
	it("capture / locate：插入行后找回", function()
		local lines = { "fn main() {", "  let a = 1;", "  call();", "}" }
		local a = anchor.capture(lines, 3)
		assert_eq("call();", a.text)
		local moved = { "// header", "// header 2", "fn main() {", "  let a = 1;", "  call();", "}" }
		assert_eq(5, anchor.locate(moved, 3, a))
	end)

	it("capture / locate：相邻相同行时用上下文", function()
		local lines = { "if x {", "  foo();", "}", "if y {", "  foo();", "}" }
		local a = anchor.capture(lines, 2)
		local moved = { "", "if x {", "  foo();", "}", "if y {", "  foo();", "}" }
		assert_eq(3, anchor.locate(moved, 2, a))
	end)

	it("capture / locate：找不到返回 nil", function()
		local a = anchor.capture({ "a = 1", "b = 2", "c = 3" }, 2)
		assert_eq(nil, anchor.locate({ "x", "y", "z" }, 2, a))
	end)

	it("persist dump/load：文件变更后断点行跟随", function()
		local path = os.tmpname()
		write(path, { "line 1", "line 2", "line 3", "line 4" })
		local src = breakpoint.new()
		local bp = src.store:add("source", { source = { path = path }, line = 3, condition = "x > 0" })
		assert(bp)
		local data = persist.dump(src.store, src.registry)
		assert(type(data.breakpoints[1].anchor) == "table", "anchor 应写入持久化数据")

		write(path, { "inserted 1", "inserted 2", "line 1", "line 2", "line 3", "line 4" })
		local dst = breakpoint.new()
		local count = persist.load(dst.store, dst.registry, data)
		assert_eq(1, count)
		local found = dst.store:list()[1]
		assert_eq(5, found.payload.line)
		assert_eq("x > 0", found.payload.condition)
		os.remove(path)
	end)

	it("persist load：旧版本没有 anchor 时保持原行号", function()
		local dst = breakpoint.new()
		local count = persist.load(dst.store, dst.registry, {
			version = 1,
			breakpoints = { { kind = "source", payload = { source = { path = "/nonexistent/x.rs" }, line = 9 } } },
		})
		assert_eq(1, count)
		assert_eq(9, dst.store:list()[1].payload.line)
	end)
end)
