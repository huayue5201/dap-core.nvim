-- tests/spec_adapters_dir.lua
-- dap-ext/adapters_dir.lua：扫描 dap/*.lua，合并 adapters/configurations，执行 setup 钩子。

local AdaptersDir = require("dap-ext.adapters_dir")

local function write(path, text)
	local f = assert(io.open(path, "w"))
	f:write(text)
	f:close()
end

describe("dap-ext.adapters_dir", function()
	it("loads dap files, merges configurations by filetype and runs setup", function()
		local dir = os.tmpname()
		os.execute("rm -f " .. dir .. " && mkdir -p " .. dir)
		write(
			dir .. "/a.lua",
			[[
return {
  adapters = {
    alpha = { type = "executable", command = "a", args = {} },
  },
  configurations = {
    lang = {
      { name = "A: One", type = "alpha" },
    },
  },
  setup = function(dap) dap._setup_hook = "a" end,
}
]]
		)
		write(
			dir .. "/b.lua",
			[[
return {
  adapters = {
    beta = { type = "server", host = "127.0.0.1", port = 1234 },
  },
  configurations = {
    lang = {
      { name = "A: One", type = "beta" },
      { name = "B: Two", type = "beta" },
    },
  },
}
]]
		)
		local target = { adapters = {}, configurations = {} }
		local stats = AdaptersDir.load({
			files = { dir .. "/a.lua", dir .. "/b.lua" },
			target = target,
			quiet = true,
		})
		assert_eq(2, stats.files)
		assert_eq(2, stats.adapters)
		assert_eq(0, #stats.errors)
		assert_eq("executable", target.adapters.alpha.type)
		assert_eq("127.0.0.1", target.adapters.beta.host)
		assert_eq(2, #target.configurations.lang)
		assert_eq("A: One", target.configurations.lang[1].name)
		assert_eq("beta", target.configurations.lang[1].type)
		assert_eq("B: Two", target.configurations.lang[2].name)
		assert_eq("a", target._setup_hook)
		os.execute("rm -rf " .. dir)
	end)

	it("collects load errors without aborting other files", function()
		local dir = os.tmpname()
		os.execute("rm -f " .. dir .. " && mkdir -p " .. dir)
		write(dir .. "/bad.lua", "return {")
		write(dir .. "/ok.lua", 'return { adapters = { good = { type = "executable", command = "g" } } }')
		local target = { adapters = {}, configurations = {} }
		local stats = AdaptersDir.load({
			files = { dir .. "/bad.lua", dir .. "/ok.lua" },
			target = target,
			quiet = true,
		})
		assert_eq(2, stats.files)
		assert_eq(1, stats.adapters)
		assert_eq(1, #stats.errors)
		assert_true(target.adapters.good ~= nil)
		os.execute("rm -rf " .. dir)
	end)
end)
