-- tests/integration_terminal.lua
-- runInTerminal：UI 终端窗口 + 真 debugpy 的 integratedTerminal。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_terminal.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
local ui = require("dap-ui")
local terminal = require("dap-ui.terminal")

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what)
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

local function buf_text(bufnr)
	if not vim.api.nvim_buf_is_valid(bufnr) then
		return ""
	end
	return table.concat(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), "\n")
end

core.setup({})
ui.setup({ terminal = { height = 8, auto_close = true } })

-- 1) 直接回一个 runInTerminal 请求（先不自动关，否则还没读就被 wipe 了）
terminal.setup({ auto_close = false })
local replied
local ok = terminal.run({ args = { "sh", "-c", "echo hello-from-dap" }, title = "demo" }, function(body)
	replied = body
end)
check(ok, "terminal.run 接受了请求")
check(replied ~= nil, "回了 body（否则 adapter 会一直等）")
check(
	replied and type(replied.processId) == "number" and replied.processId > 0,
	"body.processId 是 pid",
	replied and replied.processId
)
check(terminal.count() >= 1, "开了一个终端窗口")

local first = terminal.list()[1]
vim.wait(5000, function()
	return buf_text(first.bufnr):find("hello-from-dap", 1, true) ~= nil
end, 50)
check(
	buf_text(first.bufnr):find("hello-from-dap", 1, true) ~= nil,
	"终端里能看到程序输出",
	buf_text(first.bufnr)
)

terminal.close_all()
check(terminal.count() == 0, "close_all 关掉终端窗口")

-- 自动关窗口：进程退出后窗口自己消失
terminal.setup({ auto_close = true })
terminal.run({ args = { "sh", "-c", "sleep 0.1; echo bye" } }, function() end)
vim.wait(5000, function()
	return terminal.count() == 0
end, 50)
check(terminal.count() == 0, "进程退出后自动关窗口")
check(require("dap-core.env").get().run_in_terminal ~= nil, "env.run_in_terminal 已装成 UI 版本")

-- 2) 真 adapter：debugpy + console=integratedTerminal
local script = vim.fn.tempname() .. ".py"
vim.fn.writefile({ "print('from-integrated-terminal')" }, script)
core.apply({
	type = "config.add",
	config = {
		name = "term-demo",
		type = "python",
		request = "launch",
		program = script,
		console = "integratedTerminal",
	},
})

-- 这次不自动关窗口：程序跑得比我们读 buffer 快，关了就什么都看不到
terminal.setup({ auto_close = false })
local runs = 0
local real_run = terminal.run
terminal.run = function(spec, cb)
	runs = runs + 1
	return real_run(spec, cb)
end
local launched = core.apply({ type = "session.launch", name = "term-demo" })
check(launched ~= nil, "integratedTerminal 配置启动成功")

local seen, term_text = false, ""
vim.wait(20000, function()
	for _, item in ipairs(terminal.list()) do
		local text = buf_text(item.bufnr)
		if text:find("from-integrated-terminal", 1, true) then
			seen, term_text = true, text
			return true
		end
	end
	return false
end, 100)
check(runs >= 1, "adapter 真的发了 runInTerminal", runs)
check(seen, "debuggee 的输出出现在 nvim 终端里", term_text)
terminal.run = real_run

vim.wait(20000, function()
	local s = core.snapshot().sessions[1]
	return s == nil or s.phase == "detached"
end, 100)
check(core.snapshot().stopped == nil, "程序跑完后不再处于 stopped")

core.apply({ type = "session.stop", reason = "terminate" })
terminal.close_all()

if #failures > 0 then
	print(#failures .. " failure(s)")
	os.exit(1)
end
print("integration_terminal OK")
