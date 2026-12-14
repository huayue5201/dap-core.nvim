-- tests/integration_infra.lua
-- 基础设施端到端：命名流窗口（含批量吞吐）、第三方 section、日志窗口、
-- REPL buffer，以及 examples/embedded 用一个假 probe-rs adapter 走完 RTT + 读内存 + 写内存。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_infra.lua

vim.opt.rtp:append(vim.fn.getcwd())
vim.opt.rtp:append(vim.fn.getcwd() .. "/examples/embedded")

local core = require("dap-core")
local ui = require("dap-ui")
local stream = require("dap-ui.stream")
local logview = require("dap-ui.logview")
local repl = require("dap-ui.repl")

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what .. (detail and (" — " .. tostring(detail)) or ""))
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

local dir = vim.fn.fnamemodify(vim.fn.tempname(), ":h")
local adapter = dir .. "/fake_probe.py"
vim.fn.writefile({
	"import sys, json, base64",
	"mem = bytearray(b'\\xde\\xad\\xbe\\xef' + b'\\x00' * 60)",
	"def read_msg():",
	"    ln = 0",
	"    while True:",
	"        line = sys.stdin.buffer.readline()",
	"        if not line: return None",
	"        line = line.decode().strip()",
	"        if line.lower().startswith('content-length:'): ln = int(line.split(':')[1])",
	"        if line == '': break",
	"    if ln == 0: return None",
	"    return json.loads(sys.stdin.buffer.read(ln).decode())",
	"def send(msg):",
	"    body = json.dumps(msg).encode()",
	"    sys.stdout.buffer.write(('Content-Length: %d\\r\\n\\r\\n' % len(body)).encode() + body)",
	"    sys.stdout.buffer.flush()",
	"def event(name, body): send({'seq': 99, 'type': 'event', 'event': name, 'body': body})",
	"def respond(req, body=None): send({'seq': 98, 'type': 'response', 'request_seq': req['seq'], 'success': True, 'command': req['command'], 'body': body or {}})",
	"def addr_of(ref):",
	"    ref = str(ref)",
	"    if ref.startswith('0x'): return int(ref, 16) - 0x20000000",
	"    return int(ref)",
	"while True:",
	"    req = read_msg()",
	"    if req is None: break",
	"    c = req.get('command')",
	"    if c == 'initialize':",
	"        respond(req, {'capabilities': {'supportsConfigurationDoneRequest': True, 'supportsReadMemoryRequest': True, 'supportsWriteMemoryRequest': True}})",
	"    elif c == 'launch':",
	"        respond(req, {})",
	"        event('initialized', {})",
	"    elif c == 'setBreakpoints':",
	"        respond(req, {'breakpoints': [{'verified': True, 'line': b.get('line', 1)} for b in req.get('arguments', {}).get('breakpoints', [])]})",
	"    elif c == 'configurationDone':",
	"        respond(req, {})",
	"        event('probe-rs-rtt-data', {'channel': 0, 'data': 'tick 1\\n'})",
	"        event('probe-rs-rtt-data', {'channel': 0, 'data': [116, 105, 99, 107, 32, 50, 10]})",
	"    elif c == 'readMemory':",
	"        a = req.get('arguments', {})",
	"        off = addr_of(a.get('memoryReference', '0x20000000')) + int(a.get('offset') or 0)",
	"        n = int(a.get('count') or 4)",
	"        respond(req, {'address': hex(0x20000000 + off), 'unreadableBytes': 0, 'data': base64.b64encode(bytes(mem[off:off+n])).decode()})",
	"    elif c == 'writeMemory':",
	"        a = req.get('arguments', {})",
	"        off = addr_of(a.get('memoryReference', '0x20000000')) + int(a.get('offset') or 0)",
	"        data = base64.b64decode(a.get('data', ''))",
	"        mem[off:off+len(data)] = data",
	"        respond(req, {'bytesWritten': len(data)})",
	"    elif c == 'disconnect':",
	"        respond(req, {})",
	"        break",
	"    else:",
	"        respond(req, {})",
}, adapter)

core.setup({ workspace_folder = dir, log = { enabled = true, level = "debug" } })
ui.setup({ panel = { auto_open = false, jump_to_frame = false }, stopped = { jump = false } })
core.register_adapter({
	type = "fake-embedded",
	command = "python3",
	args = { adapter },
	default_request = "launch",
})

-- 1) 命名流窗口：批量追加 5000 行只裁到 max_lines，且都在一次 flush 内落地
stream.open("bench", { height = 4, max_lines = 50 })
appended = {}
for i = 1, 5000 do
	appended[i] = "line " .. i
end
stream.append("bench", table.concat(appended, "\n"), { auto_open = false })
vim.wait(2000, function()
	return stream.bufnr("bench") and vim.api.nvim_buf_line_count(stream.bufnr("bench")) == 50
end, 10)
local sb = stream.bufnr("bench")
check(sb ~= nil, "stream buffer opened")
check(vim.api.nvim_buf_line_count(sb) == 50, "stream trimmed to max_lines", vim.api.nvim_buf_line_count(sb))
local lines = vim.api.nvim_buf_get_lines(sb, 0, -1, false)
check(lines[50] == "line 5000", "stream keeps the tail", lines[50])
check(stream.list()[1] == "bench", "stream list has bench")
stream.close("bench")
check(not stream.is_open("bench"), "stream closed")

-- 2) 第三方 section：注册后进面板列表、tree.rows 能渲染
local panel = require("dap-ui.panel")
local tree = require("dap-ui.panel.tree")
ui.register_section({
	name = "regs",
	title = "寄存器",
	group = "right",
	rows = function()
		return { { id = "reg:pc", kind = "reg", text = "pc = 0x20000000" } }
	end,
})
local rows = tree.rows({ section = "regs" })
check(#rows == 1 and rows[1].text == "pc = 0x20000000", "custom section rows rendered")
check(panel.click ~= nil, "panel module intact")

-- 3) 日志窗口
core.log().clear()
require("dap-core.log").write("info", "infra-log-probe")
local _, lbuf = logview.open()
local ltext = table.concat(vim.api.nvim_buf_get_lines(lbuf, 0, -1, false), "\n")
check(logview.is_open(), "log view opened")
check(ltext:find("infra-log-probe", 1, true) ~= nil, "log view shows log lines")
logview.close()
check(not logview.is_open(), "log view closed")

-- 4) REPL 持久 buffer：无会话时提交不炸
repl.open({ height = 4 })
check(repl.bufnr() ~= nil, "repl buffer opened")
local ok_submit = pcall(repl.submit, "1 + 2")
check(ok_submit, "repl submit without session does not throw")
repl.close()
check(repl.bufnr() == nil, "repl buffer closed")

-- 5) examples/embedded：RTT 事件 → 流窗口；读/写内存
local embedded = require("dap-embedded")
embedded.setup({ auto_open_stream = true, height = 4 })
local launched, lerr = core.launch({ type = "fake-embedded", request = "launch" })
check(launched ~= nil, "fake adapter launched", lerr)
vim.wait(3000, function()
	return stream.bufnr("rtt:0") ~= nil
		and table.concat(vim.api.nvim_buf_get_lines(stream.bufnr("rtt:0"), 0, -1, false), "\n"):find("tick 2", 1, true)
end, 20)
local rb = stream.bufnr("rtt:0")
local rtext = rb and table.concat(vim.api.nvim_buf_get_lines(rb, 0, -1, false), "\n") or ""
check(rtext:find("tick 1", 1, true) ~= nil, "rtt channel stream has tick 1", rtext)
check(rtext:find("tick 2", 1, true) ~= nil, "rtt channel stream has byte-array tick 2", rtext)

local got
embedded.read_memory("0x20000000", 4, function(err, entry)
	got = { err = err, entry = entry }
end)
vim.wait(3000, function()
	return got ~= nil
end, 20)
check(got ~= nil and got.err == nil, "read_memory succeeded", got and got.err)
check(got and got.entry and got.entry.hex == "deadbeef", "read_memory hex", got and got.entry and got.entry.hex)
local mrows = embedded.memory_rows({}, nil)
check(#mrows == 1 and mrows[1].text:find("0x20000000", 1, true) ~= nil, "memory section row rendered")

local wrote
embedded.write_memory("0x20000000", "01 02 03", function(err, body)
	wrote = { err = err, body = body }
end)
vim.wait(3000, function()
	return wrote ~= nil
end, 20)
check(wrote ~= nil and wrote.err == nil, "write_memory succeeded", wrote and wrote.err)
local got2
embedded.read_memory("0x20000000", 4, function(err, entry)
	got2 = { err = err, entry = entry }
end)
vim.wait(3000, function()
	return got2 ~= nil
end, 20)
check(
	got2 and got2.entry and got2.entry.hex == "010203ef",
	"written bytes read back",
	got2 and got2.entry and got2.entry.hex
)

core.stop()
stream.close_all()

if #failures > 0 then
	print("\n" .. #failures .. " FAILED")
	os.exit(1)
end
print("\ninfra integration OK")
os.exit(0)
