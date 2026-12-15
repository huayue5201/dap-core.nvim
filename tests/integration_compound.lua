-- tests/integration_compound.lua
-- compound：一次起两个真实 debugpy 会话，各自命中断点；坏的成员进 failed 不打断别人。
--   nvim --headless -u NONE --cmd 'set rtp+=.' -l tests/integration_compound.lua

vim.opt.rtp:append(vim.fn.getcwd())

local core = require("dap-core")
require("dap-ext.adapters").install()

local function script(name, value)
	local path = vim.fn.tempname() .. "-" .. name .. ".py"
	vim.fn.writefile({
		"def run():",
		"    x = " .. value,
		"    return x",
		"",
		"print(run())",
	}, path)
	return path
end

local one = script("one", 1)
local two = script("two", 2)

core.setup({})
core.register_adapter({
	type = "pycompound",
	command = "python3",
	args = { "-m", "debugpy.adapter" },
	default_request = "launch",
})

for name, path in pairs({ one = one, two = two }) do
	core.apply({
		type = "config.add",
		config = { name = "cfg-" .. name, type = "pycompound", request = "launch", program = path },
	})
end
core.apply({
	type = "config.add_compound",
	compound = { name = "both", configurations = { "cfg-one", "cfg-two" } },
})

local failures = {}
local function check(ok, what, detail)
	if ok then
		print("ok   " .. what)
	else
		table.insert(failures, what)
		print("FAIL " .. what .. (detail and (" — " .. tostring(detail)) or ""))
	end
end

check(#core.compounds() == 1, "compound 已登记", #core.compounds())
check(core.compounds()[1].name == "both", "名字正确")

core.apply({ type = "breakpoint.toggle_at", anchor = { path = one, line = 2 } })
core.apply({ type = "breakpoint.toggle_at", anchor = { path = two, line = 2 } })

-- 成员有坏的：好的照跑，坏的进 failed
core.apply({
	type = "config.add_compound",
	compound = { name = "partial", configurations = { "cfg-one", "does-not-exist" } },
})
local partial, perr = core.apply({ type = "session.launch_compound", name = "partial" })
check(perr == nil, "部分失败不抛错", perr and perr.message)
check(#partial.sessions == 1, "好的成员启动了", #partial.sessions)
check(#partial.failed == 1 and partial.failed[1].name == "does-not-exist", "坏的成员进 failed")

local hit = {}
core.on("session.stopped", function(payload)
	hit[payload.session_id] = true
end)

local res, err = core.apply({ type = "session.launch_compound", name = "both" })
check(err == nil, "compound 启动没报错", err and err.message)
check(#res.sessions == 2, "起了两个会话", #res.sessions)
check(#res.failed == 0, "没有失败成员", #res.failed)

vim.wait(30000, function()
	return hit[res.sessions[1]] and hit[res.sessions[2]]
end, 50)
check(hit[res.sessions[1]] == true, "第一个会话命中断点")
check(hit[res.sessions[2]] == true, "第二个会话命中断点")

-- snapshot 里两个会话都带 compound 标记
local tagged = 0
for _, s in ipairs(core.snapshot().sessions) do
	if s.compound == "both" then
		tagged = tagged + 1
	end
end
check(tagged == 2, "snapshot 里两个会话都标记了 compound", tagged)
check(core.sessions()[1].compound ~= nil, "core.sessions() 也带 compound")

for _, id in ipairs(res.sessions) do
	core.apply({ type = "session.stop", reason = "terminate", session_id = id })
end

if #failures > 0 then
	print(#failures .. " failure(s)")
	os.exit(1)
end
print("integration_compound OK")
