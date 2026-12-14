-- tests/spec_launchjson.lua
-- launch.json 读取：jsonc → 注册进 core（纯 Lua 下用注入的 decoder / reader）。

local json_lite = require("tests.json_lite")
local launchjson = require("dap-ext.launchjson")

local TEXT = [[
{
  // 团队共享的调试配置
  "version": "0.2.0",
  "configurations": [
    { "name": "pytest", "type": "debugpy", "request": "launch", "program": "${file}", "args": ["-k", "smoke",] },
    { "name": "attach", "type": "debugpy", "request": "attach", "connect": { "host": "127.0.0.1", "port": 5678 } },
    { "type": "missing-name" },
  ],
  "compounds": [
    { "name": "both", "configurations": ["pytest", "attach"] },
  ],
  "inputs": [
    { "id": "target", "type": "promptString", "default": "main.py" },
    { "id": "no-default", "type": "promptString" },
  ],
}
]]

describe("dap-ext.launchjson.parse", function()
	it("读出 configurations，跳过没有 name 的条目", function()
		local data = launchjson.parse(TEXT, { decode = json_lite.decode })
		assert_eq(2, #data.configurations)
		assert_eq("pytest", data.configurations[1].name)
		assert_eq("smoke", data.configurations[1].args[2])
	end)

	it("compounds 与 inputs 一并取出", function()
		local data = launchjson.parse(TEXT, { decode = json_lite.decode })
		assert_eq("both", data.compounds[1].name)
		assert_eq(2, #data.compounds[1].configurations)
		assert_eq(2, #data.inputs)
	end)

	it("坏 JSON 报 decode_failed（不抛异常）", function()
		local data, err = launchjson.parse("{", { decode = json_lite.decode })
		assert_eq(nil, data)
		assert_eq("decode_failed", err.code)
	end)
end)

describe("dap-ext.launchjson.load / register", function()
	local function fake_core()
		local added, inputs, errors = {}, {}, {}
		return {
			apply = function(intent)
				if intent.type == "config.add" then
					if intent.config.name == "bad" then
						return nil, { code = "boom" }
					end
					table.insert(added, intent.config)
					return { config = intent.config }
				elseif intent.type == "config.add_input" then
					local input = intent.input
					inputs[input.id] = input.default
					return true
				end
				return nil, { code = "unknown_intent" }
			end,
			added = added,
			inputs = inputs,
			errors = errors,
		}
	end

	it("register 逐条 config.add，inputs 有 default 的写入", function()
		local core = fake_core()
		local data = launchjson.parse(TEXT, { decode = json_lite.decode })
		local report = launchjson.register(core, data)
		assert_eq(2, report.added)
		assert_eq("main.py", core.inputs.target)
		assert_eq(nil, core.inputs["no-default"])
		assert_eq(0, #report.failed)
	end)

	it("单条失败不影响其他条，失败原因被记录", function()
		local core = fake_core()
		local report =
			launchjson.register(core, { configurations = { { name = "bad" }, { name = "good" } }, inputs = {} })
		assert_eq(1, report.added)
		assert_eq(1, #report.failed)
		assert_eq("bad", report.failed[1].name)
	end)

	it("load 支持注入 reader（不碰 io）", function()
		local core = fake_core()
		local report = launchjson.load(core, "/fake/launch.json", {
			read = function(path)
				return path == "/fake/launch.json" and TEXT or nil
			end,
			decode = json_lite.decode,
		})
		assert_eq(2, report.added)
		assert_eq("/fake/launch.json", report.path)
	end)

	it("文件不存在报 read_failed", function()
		local core = fake_core()
		local report, err = launchjson.load(core, "/nope.json", {
			read = function()
				return nil
			end,
		})
		assert_eq(nil, report)
		assert_eq("read_failed", err.code)
	end)

	it("compounds 能列出并顺序启动", function()
		local data = launchjson.parse(TEXT, { decode = json_lite.decode })
		local compounds = launchjson.compounds(data)
		assert_eq("both", compounds[1].name)
		assert_eq("pytest", compounds[1].configurations[1])

		-- 启动现在走 core 的 session.launch_compound 意图（逐条 launch 在 core 里）
		local core = {
			apply = function(intent)
				if intent.name ~= "both" then
					return nil, { code = "unknown_compound" }
				end
				return { compound = "both", sessions = { "s1", "s2" }, failed = {} }
			end,
		}
		local res = launchjson.launch_compound(core, data, "both")
		assert_eq("both", res.compound)
		assert_eq(2, #res.sessions)
		local none, err = launchjson.launch_compound(core, data, "nope")
		assert_eq(nil, none)
		assert_eq("unknown_compound", err.code)
	end)
end)

describe("launchjson.discover", function()
	local tmp = os.getenv("TMPDIR") or "/tmp"
	local function mkdir(path)
		os.execute("mkdir -p '" .. path .. "'")
		return path
	end
	local function write(path, text)
		local dir = path:match("^(.*)/[^/]+$")
		if dir then
			os.execute("mkdir -p '" .. dir .. "'")
		end
		local fh = assert(io.open(path, "w"))
		fh:write(text)
		fh:close()
	end
	local base = mkdir(tmp .. "/dapcore-discover-" .. tostring(os.time()) .. "-" .. tostring(math.random(1, 100000)))

	it("从子目录往上找到 .vscode/launch.json", function()
		local root = mkdir(base .. "/proj")
		write(root .. "/.vscode/launch.json", "{}")
		local deep = mkdir(root .. "/src/pkg")
		assert_eq(root .. "/.vscode/launch.json", launchjson.discover({ dir = deep }))
	end)

	it("不在 .git 之上继续往上爬（避免跨项目误读）", function()
		local root = mkdir(base .. "/with-git")
		write(root .. "/.git/HEAD", "ref: refs/heads/main")
		write(base .. "/.vscode/launch.json", "{}") -- 上层有，但越界了
		local deep = mkdir(root .. "/a/b")
		assert_eq(nil, launchjson.discover({ dir = deep }))
	end)

	it("就近优先", function()
		local root = mkdir(base .. "/near")
		write(root .. "/.vscode/launch.json", "{}")
		local sub = mkdir(root .. "/app")
		write(sub .. "/.vscode/launch.json", "{}")
		assert_eq(sub .. "/.vscode/launch.json", launchjson.discover({ dir = sub .. "/x" }))
	end)

	it("load_discovered 一步读进来，找不到就返回 nil", function()
		local root = mkdir(base .. "/auto")
		write(
			root .. "/.vscode/launch.json",
			'{\n  // 注释\n  "configurations": [ { "name": "a", "type": "t", "request": "launch", } ],\n}'
		)
		local added = {}
		local core = {
			apply = function(intent)
				if intent.type == "config.add" then
					table.insert(added, intent.config.name)
				end
				return {}
			end,
		}
		local report, err, path = launchjson.load_discovered(core, { dir = root .. "/src" })
		assert_eq(nil, err)
		assert_eq(root .. "/.vscode/launch.json", path)
		assert_eq(1, report.added)
		assert_eq("a", added[1])

		local empty = mkdir(base .. "/empty/proj")
		write(empty .. "/.git", "gitdir: x") -- 立刻停
		local none = launchjson.load_discovered(core, { dir = empty })
		assert_eq(nil, none)
	end)
end)
