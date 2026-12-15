-- tests/integration_rust.lua
-- Rust 端到端：lldb-dap 走 stdio，断点命中、栈帧、Locals 可读。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_rust.lua
-- 需要 rustc + lldb-dap；缺任一个就跳过（CI 里通常没有）。

vim.opt.rtp:append(vim.fn.getcwd())

local function find_lldb_dap()
	local candidates = {
		vim.fn.exepath("lldb-dap"),
		"/Library/Developer/CommandLineTools/usr/bin/lldb-dap",
		"/opt/homebrew/opt/llvm/bin/lldb-dap",
		"/usr/local/opt/llvm/bin/lldb-dap",
		"/usr/lib/llvm/bin/lldb-dap",
	}
	for _, p in ipairs(candidates) do
		if p ~= "" and vim.fn.executable(p) == 1 then
			return p
		end
	end
end

local lldb_dap = find_lldb_dap()
if vim.fn.executable("rustc") ~= 1 or not lldb_dap then
	print("integration_rust SKIP (no rustc/lldb-dap)")
	os.exit(0)
end

local core = require("dap-core")
require("dap-ext.adapters").install()

-- macOS 上 /tmp 与 /var 都是软链：rustc 把真实路径写进 debug info，
-- client 若用软链路径下断点，lldb 会回 verified=false（没有 message，很难查）。
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
dir = vim.loop.fs_realpath(dir) or dir

vim.fn.writefile({
	"#[inline(never)]",
	"fn add(a: i32, b: i32) -> i32 {",
	"    let sum = a + b;",
	"    sum",
	"}",
	"",
	"fn main() {",
	"    let total = add(1, 2);",
	'    println!("{}", total);',
	"}",
}, dir .. "/main.rs")

local build = vim.fn.system({ "rustc", "-g", "-o", dir .. "/demo", dir .. "/main.rs" })
if vim.v.shell_error ~= 0 then
	print("integration_rust SKIP (rustc failed): " .. tostring(build):sub(1, 200))
	os.exit(0)
end

local file = dir .. "/main.rs"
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

-- #[inline(never)] 是为了让第 3 行真的是可停的位置；小函数默认会被内联，
-- 内联后 breakpoint 会 verified=false。
core.apply({ type = "breakpoint.toggle_at", anchor = { path = file, line = 3 } })

local stopped = nil
core.on("session.stopped", function(payload)
	stopped = payload
end)

core.apply({
	type = "config.add",
	config = {
		name = "rust",
		type = "lldb",
		-- 不传 command：内置 lldb 描述符会自己按顺序探测 lldb-dap（本机在 Xcode CLT 里）
		request = "launch",
		program = dir .. "/demo",
		cwd = dir,
		stopOnEntry = false,
	},
})
local ok_launch = core.apply({ type = "session.launch", name = "rust" })
check(ok_launch ~= nil, "lldb-dap 会话启动", ok_launch and ok_launch.phase)
vim.wait(30000, function()
	return stopped ~= nil
end, 100)
check(stopped ~= nil, "命中断点", stopped and stopped.reason)
check(stopped and stopped.reason == "breakpoint", "停止原因是 breakpoint")
check((core.snapshot().breakpoints.list[1] or {}).status == "verified", "断点被 adapter 验证")
if not stopped then
	print("FAILURES: cannot continue without a stop")
	os.exit(1)
end

local frames
core.query("stack_trace", { thread_id = stopped.thread_id }, function(err, res)
	frames = res
end)
vim.wait(5000, function()
	return frames ~= nil
end, 50)
local top = frames and frames[1]
check(top ~= nil, "拿到栈帧")
check(top and top.name == "main::add", "栈顶是 main::add", top and top.name)
check(top and top.line == 3, "栈帧指向第 3 行", top and top.line)
check(top and top.source and top.source.path == file, "栈帧源文件是本地路径", top and top.source.path)

local scopes
core.query("scopes", { frame_id = top.id }, function(err, res)
	scopes = res
end)
vim.wait(5000, function()
	return scopes ~= nil
end, 50)
local locals
for _, sc in ipairs(scopes or {}) do
	if (sc.name or ""):find("Locals", 1, true) then
		locals = sc
	end
end
check(locals ~= nil, "拿到 Locals 作用域")

local vars
core.query("variables", { reference = locals and locals.variablesReference }, function(err, res)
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

-- 单步：第 4 行是 `sum`
-- 先挂监听再发请求：步进的 stopped 事件可能先于 apply 返回到达
local stepped = nil
core.on("session.stopped", function(payload)
	stepped = payload
end)
core.apply({ type = "session.step", kind = "next" })
vim.wait(10000, function()
	return stepped ~= nil
end, 50)
check(stepped ~= nil, "stepOver 后有新的停住")
if stepped then
	local frames2
	core.query("stack_trace", { thread_id = stepped.thread_id }, function(err, res)
		frames2 = res
	end)
	vim.wait(5000, function()
		return frames2 ~= nil
	end, 50)
	-- lldb 把 `let sum = a + b;` 之后的位置报成第 5 行（函数体收尾），
	-- 这里只要求"确实前进了"，不锁死具体行号。
	local line2 = frames2 and frames2[1] and frames2[1].line
	check(line2 ~= nil and line2 >= 4, "单步后停到了后面的行", line2)
end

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
print("integration_rust OK")
