-- tests/integration_auto.lua
-- 替换 nvim-dap 系列的最后一块端到端：
--   launch.json 自动发现 → 语言默认配置 → 命中次数（hitBpIds）→ 断点行号漂移对账
--   → step-in-target 选择器 → 反汇编/内存视图
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_auto.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
local ui = require("dap-ui")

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
local src = dir .. "/foo.py"
vim.fn.writefile({ "def f(a, b):", "    return a + b", "print(f(1, 2))" }, src)
vim.fn.mkdir(dir .. "/.vscode", "p")
vim.fn.writefile({
	"{",
	"  // 带注释的 launch.json",
	'  "version": "0.2.0",',
	'  "configurations": [',
	'    { "name": "auto1", "type": "fake-auto", "request": "launch", "program": "${file}" },',
	"  ]",
	"}",
}, dir .. "/.vscode/launch.json")

local adapter = dir .. "/fake_auto.py"
local log_file = dir .. "/adapter.log"
vim.fn.writefile({
	"import sys, json, base64",
	"mem = bytearray(b'\\xde\\xad\\xbe\\xef' + b'\\x00' * 60)",
	"LOG = " .. string.format("%q", log_file),
	"def note(kind, data=None):",
	"    with open(LOG, 'a') as f: f.write(json.dumps({'kind': kind, 'data': data}) + '\\n')",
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
	"    if ref.startswith('0x'): return int(ref, 16) - 0x1000",
	"    return int(ref)",
	"src = None",
	"bp_id = 7",
	"def stopped():",
	"    event('stopped', {'reason': 'breakpoint', 'threadId': 1, 'allThreadsStopped': True, 'hitBreakpointIds': [bp_id]})",
	"while True:",
	"    req = read_msg()",
	"    if req is None: break",
	"    c = req.get('command')",
	"    a = req.get('arguments', {})",
	"    if c == 'initialize':",
	"        respond(req, {'capabilities': {'supportsConfigurationDoneRequest': True, 'supportsStepInTargetsRequest': True, 'supportsDisassembleRequest': True, 'supportsReadMemoryRequest': True, 'supportsWriteMemoryRequest': True}})",
	"    elif c == 'launch':",
	"        src = a.get('program')",
	"        note('launch', {'program': src})",
	"        respond(req, {})",
	"        event('initialized', {})",
	"    elif c == 'setBreakpoints':",
	"        bps = a.get('breakpoints', [])",
	"        respond(req, {'breakpoints': [{'id': bp_id, 'verified': True, 'line': b.get('line', 1)} for b in bps]})",
	"    elif c == 'configurationDone':",
	"        respond(req, {})",
	"        stopped()",
	"    elif c == 'threads':",
	"        respond(req, {'threads': [{'id': 1, 'name': 'main'}]})",
	"    elif c == 'stackTrace':",
	"        respond(req, {'stackFrames': [{'id': 100, 'name': 'f', 'line': 2, 'column': 0, 'source': {'path': src or ''}, 'instructionPointerReference': '0x1000'}]})",
	"    elif c == 'scopes':",
	"        respond(req, {'scopes': [{'name': 'Locals', 'variablesReference': 1, 'expensive': False}]})",
	"    elif c == 'variables':",
	"        respond(req, {'variables': [{'name': 'a', 'value': '1', 'variablesReference': 0}, {'name': 'b', 'value': '2', 'variablesReference': 0}]})",
	"    elif c == 'stepInTargets':",
	"        respond(req, {'targets': [{'id': 't1', 'label': 'foo()'}, {'id': 't2', 'label': 'bar()'}]})",
	"    elif c == 'stepIn':",
	"        note('stepIn', {'targetId': a.get('targetId'), 'threadId': a.get('threadId')})",
	"        respond(req, {})",
	"        stopped()",
	"    elif c == 'disassemble':",
	"        respond(req, {'lines': [{'address': '0x1000', 'instruction': 'mov eax, 1', 'symbol': 'f'}, {'address': '0x1004', 'instruction': 'ret'}]})",
	"    elif c == 'readMemory':",
	"        off = addr_of(a.get('memoryReference', '0x1000')) + int(a.get('offset') or 0)",
	"        n = int(a.get('count') or 4)",
	"        respond(req, {'address': hex(0x1000 + off), 'unreadableBytes': 0, 'data': base64.b64encode(bytes(mem[off:off+n])).decode()})",
	"    elif c == 'writeMemory':",
	"        off = addr_of(a.get('memoryReference', '0x1000')) + int(a.get('offset') or 0)",
	"        data = base64.b64decode(a.get('data', ''))",
	"        mem[off:off+len(data)] = data",
	"        note('writeMemory', {'address': a.get('memoryReference'), 'data': a.get('data')})",
	"        respond(req, {'bytesWritten': len(data)})",
	"    elif c == 'continue':",
	"        respond(req, {'allThreadsContinued': True})",
	"    elif c == 'disconnect':",
	"        respond(req, {})",
	"        break",
	"    else:",
	"        respond(req, {})",
}, adapter)

core.setup({ workspace_folder = dir })
ui.setup({ panel = { auto_open = false, jump_to_frame = false }, stopped = { jump = false } })
core.register_adapter({ type = "fake-auto", command = "python3", args = { adapter }, default_request = "launch" })

-- 1) launch.json 自动发现
local report, err = ui.load_launch_json(dir)
check(err == nil and report ~= nil, "load_launch_json from dir", err and err.message)
check(report and report.added == 1, "one configuration registered", report and report.added)
local found
for _, c in ipairs(core.configurations()) do
	if c.name == "auto1" then
		found = c
	end
end
check(found ~= nil, "auto1 in configurations")

-- 2) 语言默认配置：filetype 绑定（debugpy 是内建 adapter）
vim.cmd.edit(vim.fn.fnameescape(src))
vim.bo.filetype = "python"
local cfg = ui.defaults.ensure_config("python")
check(cfg ~= nil, "python default config built")
local bound = core.default_configuration("python")
check(bound ~= nil and bound.type == "debugpy", "python filetype bound to debugpy config")
check(ui.defaults.build("no-such-ft") == nil, "unknown filetype has no default")

-- 3) 启动 + 断点 + 命中次数
core.apply({ type = "breakpoint.add_at", anchor = { path = src, line = 2 } })
local session, lerr = ui.launch("auto1")
check(session ~= nil, "launched auto1", lerr and lerr.message)
vim.wait(4000, function()
	local s = core.snapshot()
	return s.phase == "stopped"
end, 20)
check(core.snapshot().phase == "stopped", "stopped at breakpoint")
local bp = core.snapshot().breakpoints.list[1]
check(bp and bp.hit_count == 1, "hit_count incremented from hitBreakpointIds", bp and bp.hit_count)
local tree = require("dap-ui.panel.tree")
local rows = tree.rows({
	section = "breakpoints",
	expanded = {},
	breakpoints = core.snapshot().breakpoints.list,
	snap = core.snapshot(),
})
local has_hit = false
for _, r in ipairs(rows) do
	if r.text and r.text:find("×1", 1, true) then
		has_hit = true
	end
end
check(has_hit, "breakpoint row shows hit count ×1")

-- 4) 断点行号漂移对账：在 buffer 顶部插一行，extmark 带着走，drift 把 store 的行号对回去
vim.api.nvim_buf_set_lines(0, 0, 0, false, { "# inserted" })
vim.wait(800, function()
	return core.snapshot().breakpoints.list[1].payload.line == 3
end, 20)
check(
	core.snapshot().breakpoints.list[1].payload.line == 3,
	"drift patched breakpoint line to 3",
	core.snapshot().breakpoints.list[1].payload.line
)

-- 5) step-in-target 选择器
local orig_select = vim.ui.select
vim.ui.select = function(items, _, on_choice)
	on_choice(items[1], 1)
end
ui.step_into_target()
vim.wait(3000, function()
	local s = core.snapshot()
	if s.phase ~= "stopped" then
		return false
	end
	local ok, lines = pcall(vim.fn.readfile, log_file)
	return ok and table.concat(lines, "\n"):find('"stepIn"', 1, true) ~= nil
end, 20)
vim.ui.select = orig_select
local log_text = table.concat(vim.fn.readfile(log_file), "\n")
check(log_text:find('"stepIn"', 1, true) ~= nil, "stepIn request sent")
check(log_text:find('"targetId": "t1"', 1, true) ~= nil, "stepIn carried targetId t1")

-- 6) 反汇编视图
ui.views.disasm.refresh()
vim.wait(2000, function()
	return #ui.views.disasm.lines() > 0
end, 20)
local dl = ui.views.disasm.lines()
check(#dl == 2 and dl[1].instruction == "mov eax, 1", "disasm lines fetched", #dl)
check(dl[1].address == "0x1000", "disasm address")

-- 7) 内存视图：读 + 写
ui.views.memory.refresh({ address = "0x1000", count = 8 })
vim.wait(2000, function()
	return ui.views.memory.hex() ~= ""
end, 20)
check(ui.views.memory.hex() == "deadbeef00000000", "memory read returns base64 hex", ui.views.memory.hex())
ui.views.memory.write("0x1000", "aa bb")
vim.wait(2000, function()
	local ok, lines = pcall(vim.fn.readfile, log_file)
	return ok and table.concat(lines, "\n"):find('"writeMemory"', 1, true) ~= nil
end, 20)
local log2 = table.concat(vim.fn.readfile(log_file), "\n")
check(log2:find('"writeMemory"', 1, true) ~= nil, "writeMemory request sent")

-- 8) 停止会话
core.apply({ type = "session.stop", reason = "terminate" })
vim.wait(2000, function()
	return core.snapshot().phase == "detached"
end, 20)
check(core.snapshot().phase == "detached", "session stopped")

if #failures > 0 then
	print("FAILED: " .. table.concat(failures, "; "))
	os.exit(1)
end
print("integration_auto OK")
