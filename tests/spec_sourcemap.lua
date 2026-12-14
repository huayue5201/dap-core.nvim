-- tests/spec_sourcemap.lua
-- 远程调试的路径映射：只在协议边界翻译，store 里永远是本地路径。

local Sourcemap = require("dap-core.sourcemap")

describe("sourcemap", function()
	it("数组形式：远端 → 本地、本地 → 远端", function()
		local sm = Sourcemap.new({ { remote = "/app", ["local"] = "/Users/me/proj" } })
		assert_eq("/Users/me/proj/src/a.py", sm:to_local("/app/src/a.py"))
		assert_eq("/app/src/a.py", sm:to_remote("/Users/me/proj/src/a.py"))
	end)

	it("map 形式（与 VS Code sourceFileMap 同构）", function()
		local sm = Sourcemap.new({ ["/app"] = "/proj" })
		assert_eq("/proj/a.go", sm:to_local("/app/a.go"))
	end)

	it("最长前缀优先", function()
		local sm = Sourcemap.new({
			{ remote = "/app", ["local"] = "/proj" },
			{ remote = "/app/vendor", ["local"] = "/third_party" },
		})
		assert_eq("/third_party/x.go", sm:to_local("/app/vendor/x.go"))
		assert_eq("/proj/x.go", sm:to_local("/app/x.go"))
	end)

	it("按路径边界匹配，不做字符串前缀（/app 不该吃 /app2）", function()
		local sm = Sourcemap.new({ { remote = "/app", ["local"] = "/proj" } })
		assert_eq("/app2/a.py", sm:to_local("/app2/a.py"))
	end)

	it("没有规则时原样返回（本地调试）", function()
		local sm = Sourcemap.new(nil)
		assert_eq(true, sm:is_empty())
		assert_eq("/tmp/a.py", sm:to_local("/tmp/a.py"))
		assert_eq("/tmp/a.py", sm:to_remote("/tmp/a.py"))
	end)

	it("末尾斜杠不影响匹配", function()
		local sm = Sourcemap.new({ { remote = "/app/", ["local"] = "/proj/" } })
		assert_eq("/proj/a.py", sm:to_local("/app/a.py"))
	end)

	it("from_config 同时认 pathMappings 和 sourceFileMap，全局默认优先叠在前面", function()
		local sm = Sourcemap.from_config({ sourceFileMap = { ["/remote"] = "/local" } }, {
			{ remote = "/global", ["local"] = "/glocal" },
		})
		assert_eq("/local/a.py", sm:to_local("/remote/a.py"))
		assert_eq("/glocal/a.py", sm:to_local("/global/a.py"))
	end)

	it("windows 风格的盘符前缀也能匹配", function()
		local sm = Sourcemap.new({ { remote = "C:\\work", ["local"] = "/mnt/c/work" } })
		assert_eq("/mnt/c/work/a.py", sm:to_local("C:\\work/a.py"))
	end)

	it("就地改写 Source 对象", function()
		local sm = Sourcemap.new({ { remote = "/app", ["local"] = "/proj" } })
		local src = { name = "a.py", path = "/app/a.py" }
		assert_eq("/proj/a.py", sm:source_to_local(src).path)
		assert_eq("/app/a.py", sm:source_to_remote(src).path)
	end)
end)

local Bus = require("dap-core.bus")
local Session = require("dap-core.session")

describe("sourcemap 接线", function()
	local function new_session(rules)
		local bus = Bus.new()
		local s = Session.new({ bus = bus })
		s.path_map = Sourcemap.new(rules)
		return s, bus
	end

	it("断点事件里的远端路径翻译成本地路径", function()
		local s, bus = new_session({ { remote = "/app", ["local"] = "/proj" } })
		local got
		bus:on("session.breakpoint", function(p)
			got = p.breakpoint
		end)
		s:_on_event("breakpoint", {
			reason = "changed",
			breakpoint = { id = 7, verified = true, line = 3, source = { path = "/app/a.py" } },
		})
		assert(got ~= nil)
		assert_eq("/proj/a.py", got.source.path, "store 只认本地路径")
	end)

	it("stackTrace 的源路径翻译成本地路径", function()
		local s = new_session({ { remote = "/app", ["local"] = "/proj" } })
		s.request = function(_, _, _, cb)
			cb(nil, {
				stackFrames = {
					{ id = 1, name = "main", line = 3, source = { path = "/app/a.py" } },
					{ id = 2, name = "no-source", line = 9 },
				},
			})
			return {}
		end
		local frames
		s:stack_trace(1, function(_, f)
			frames = f
		end)
		assert_eq("/proj/a.py", frames[1].source.path)
		assert_eq(nil, frames[2].source, "没有 source 的帧不能被造出来")
	end)

	it("setBreakpoints 的 source.path 用远端路径", function()
		local Registry = require("dap-core.breakpoint.registry")
		local Store = require("dap-core.breakpoint.store")
		local Sync = require("dap-core.breakpoint.sync")
		local registry = Registry.new()
		require("dap-core.breakpoint.types.source")
		registry:register("source", require("dap-core.breakpoint.types.source"))
		local store = Store.new({ registry = registry })
		local sync = Sync.new({ store = store, registry = registry, env = { set_timeout = function() end } })
		local sent
		local session = {
			id = "s1",
			path_map = Sourcemap.new({ { remote = "/app", ["local"] = "/proj" } }),
			caps = { supports = function() end },
			request = function(_, _, payload)
				sent = payload
				return {}
			end,
		}
		store:add("source", { source = { path = "/proj/a.py" }, line = 3 })
		sync:_send(
			registry:groups()[1],
			"/proj/a.py",
			{ { kind = registry:get("source"), bp = store:list()[1] } },
			session
		)
		assert_eq("/app/a.py", sent.source.path, "发给 adapter 的必须是远端路径")
	end)
end)
