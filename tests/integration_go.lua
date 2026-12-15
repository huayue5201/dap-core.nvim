-- tests/integration_go.lua
-- Go 端到端：delve 走 spawn_tcp（dlv dap 是 TCP server，自己挑端口），断点命中、栈与变量可读。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_go.lua
-- 需要 go 与 dlv 在 PATH 上（CI 里跑不了就跳过，见 LOOP ~= "uv" 判断）。

vim.opt.rtp:append(vim.fn.getcwd())

if vim.fn.executable("go") ~= 1 or vim.fn.executable("dlv") ~= 1 then
	print("integration_go SKIP (no go/dlv)")
	os.exit(0)
end

local core = require("dap-core")
require("dap-ext.adapters").install()

-- 注意：macOS 上 /var → /private/var，Go 编译时把真实路径写进二进制，
-- client 侧若用软链路径下断点，dlv 会回 "could not find file"。所以先 realpath。
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
dir = vim.loop.fs_realpath(dir) or dir
vim.fn.writefile({
	"package main",
	"",
	'import "fmt"',
	"",
	"//go:noinline",
	"func add(a, b int) int {",
	"	return a + b",
	"}",
	"",
	"func main() {",
	"	sum := add(1, 2)",
	"	fmt.Println(sum)",
	"}",
}, dir .. "/main.go")
vim.fn.writefile({ "module example.com/demo", "", "go 1.20" }, dir .. "/go.mod")

local file = dir .. "/main.go"

-- 自己 build：mode="debug" 让 dlv 跑 go build，在没有 HOME/GOFLAGS 的环境里会失败，
-- 测试里不依赖那条路径。
local build = vim.fn.system({ "go", "build", "-C", dir, "-o", dir .. "/demo", "." })
if vim.v.shell_error ~= 0 then
	print("integration_go SKIP (go build failed): " .. tostring(build):sub(1, 200))
	os.exit(0)
end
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
vim.cmd("edit " .. vim.fn.fnameescape(file))

-- //go:noinline 很关键：add 太小会被内联，内联后第 7 行没有独立语句，
-- dlv 会回 "could not find statement … please use a line with a statement"。
core.apply({ type = "breakpoint.toggle_at", anchor = { path = file, line = 7 } })

local stopped = nil
core.on("session.stopped", function(payload)
	stopped = payload
end)

core.apply({
	type = "config.add",
	config = {
		name = "go",
		type = "delve",
		request = "launch",
		mode = "exec",
		program = dir .. "/demo",
		cwd = dir,
	},
})
local ok_launch = core.apply({ type = "session.launch", name = "go" })
check(ok_launch ~= nil, "delve 会话启动（spawn_tcp）", ok_launch and ok_launch.phase)
vim.wait(60000, function()
	return stopped ~= nil
end, 100)
check(stopped ~= nil, "命中断点", stopped and stopped.reason)
check(stopped and stopped.reason == "breakpoint", "停止原因是 breakpoint")
check((core.snapshot().breakpoints.list[1] or {}).status == "verified", "断点被 adapter 验证")

-- 栈
local frames
core.query("stack_trace", { thread_id = stopped.thread_id }, function(err, res)
	frames = res
end)
vim.wait(5000, function()
	return frames ~= nil
end, 50)
local top = frames and frames[1]
check(top ~= nil, "拿到栈帧")
check(top and top.name == "main.add", "栈顶是 main.add", top and top.name)
check(
	top and (top.source.path == file or (top.source.path or ""):find("main.go", 1, true) ~= nil),
	"栈帧有源文件",
	top and top.source.path
)

-- 变量
local scopes
core.query("scopes", { frame_id = top.id }, function(err, res)
	-- core.query 已经把 body 里的数组摊平（scopes 就是数组本身）
	scopes = res
end)
vim.wait(5000, function()
	return scopes ~= nil
end, 50)
local locals = scopes and scopes[1]
check(locals ~= nil, "拿到作用域")
local vars
core.query("variables", { reference = locals.variablesReference }, function(err, res)
	-- 同上：数组已经摊平
	vars = res
end)
vim.wait(5000, function()
	return vars ~= nil
end, 50)
local function var(name)
	for _, v in ipairs(vars or {}) do
		if v.name == name then
			return v
		end
	end
end
check(var("a") and tostring(var("a").value) == "1", "a == 1", var("a") and var("a").value)
check(var("b") and tostring(var("b").value) == "2", "b == 2", var("b") and var("b").value)

-- 求值（Go 的 evaluate 需要帧上下文）
local evaled
core.query("evaluate", { expression = "a + b", frame_id = top.id, context = "watch" }, function(err, res)
	evaled = res and res.result
end)
vim.wait(5000, function()
	return evaled ~= nil
end, 50)
check(tostring(evaled) == "3", "求值 a + b == 3", evaled)

core.apply({ type = "session.stop", reason = "terminate" })
vim.wait(5000, function()
	return core.snapshot().phase == "detached"
end, 50)
check(core.snapshot().phase == "detached", "terminate 后回到 detached")

if #failures > 0 then
	print("FAILURES: " .. #failures)
	for _, f in ipairs(failures) do
		print(" - " .. f)
	end
	os.exit(1)
end
print("integration_go OK")
