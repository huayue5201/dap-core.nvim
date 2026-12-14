-- tests/spec_jsonc.lua
-- jsonc：去掉 VS Code 允许而 JSON 不允许的东西，且不能误伤字符串内容。

local jsonc = require("dap-ext.jsonc")
local json_lite = require("tests.json_lite")

local function decode(text)
	local res = jsonc.decode(text, json_lite.decode)
	assert_true(res ~= nil, "decode failed")
	return res
end

describe("dap-ext.jsonc.strip", function()
	it("行注释", function()
		local out = jsonc.strip('{\n  // 注释\n  "a": 1\n}')
		assert_eq('{\n  \n  "a": 1\n}', out)
	end)

	it("块注释（含多行）", function()
		local out = jsonc.strip('{\n /* 前\n 中\n 后 */ "a": 1\n}')
		assert_eq('{\n  "a": 1\n}', out)
	end)

	it("字符串里的 // 与 /* 不是注释", function()
		local out = jsonc.strip('{"url": "http://x/y", "c": "/* not */"}')
		assert_eq('{"url": "http://x/y", "c": "/* not */"}', out)
	end)

	it("转义引号不会提前结束字符串", function()
		local out = jsonc.strip('{"q": "a\\"//b"}')
		assert_eq('{"q": "a\\"//b"}', out)
	end)

	it("尾逗号：数组和对象", function()
		assert_eq('{"a": [1, 2], "b": {"c": 3}}', jsonc.strip('{"a": [1, 2,], "b": {"c": 3,},}'))
	end)

	it("尾逗号：跨行/带空白", function()
		assert_eq('{\n  "a": [\n    1\n  ]\n}', jsonc.strip('{\n  "a": [\n    1,\n  ],\n}'))
	end)

	it("字符串内容里的 ,\\n] 不能被当成尾逗号", function()
		local out = jsonc.strip('{"s": "x,\n]"}')
		assert_eq('{"s": "x,\n]"}', out)
	end)

	it("BOM 被去掉", function()
		assert_eq('{"a":1}', jsonc.strip("\239\187\191" .. '{"a":1}'))
	end)
end)

describe("dap-ext.jsonc.decode", function()
	it("带注释、尾逗号的 launch.json 能被解析", function()
		local text = [[
{
  // 调试配置
  "version": "0.2.0",
  "configurations": [
    {
      "name": "run", /* 名字 */
      "type": "debugpy",
      "request": "launch",
      "program": "${file}",
    },
  ],
}
]]
		local data = decode(text)
		assert_eq("0.2.0", data.version)
		assert_eq("run", data.configurations[1].name)
		assert_eq("${file}", data.configurations[1].program)
	end)

	it("没有 decoder 时报 no_decoder（不静默返回空表）", function()
		local res, err = jsonc.decode('{"a":1}', nil)
		assert_eq(nil, res)
		assert_eq("no_decoder", err.code)
	end)

	it("非法 JSON 报 decode_failed", function()
		local res, err = jsonc.decode("{oops}", json_lite.decode)
		assert_eq(nil, res)
		assert_eq("decode_failed", err.code)
	end)
end)
