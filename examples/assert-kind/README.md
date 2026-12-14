# assert-kind：第三方断点类型示例

大概 150 行，验证"新增一种断点类型"只需要注册一个描述符：

```lua
vim.opt.rtp:append("/path/to/dap-core.nvim")
require("dap-core").setup({})
require("dap-assert-kind").setup()          -- 就这一行
```

然后在 `assert x > 0` 这一行下断点：

```lua
require("dap-core").apply({
	type = "breakpoint.add_at",
	anchor = { path = "t.py", line = 2 },
	kind = "assert",
})
```

断点只在断言**为假**时停下——编码时把表达式变成 DAP 的 `condition = "not (x > 0)"`，
所以任何支持条件断点的 adapter 都能用，不要求它认识 `assert`。

## 它用到了哪些扩展点

| 描述符字段 | 这里怎么用 |
| --- | --- |
| `from_anchor` | 读 buffer 那一行，用 `parse()` 抠出表达式；不是 assert 行就返回 `nil`，于是这行不会出现 assert 候选 |
| `matches` | 判断"这个断点是不是在这个锚点上"（决定 `toggle_at` 是新增还是删除） |
| `validate` | 表达式必须非空且单行（UI 提交前就能拿到错误） |
| `encode` | 把 `expression` 编成带 `condition` 的 DAP 元素 |
| `decode` | adapter 回报的行号可能被调整，跟着改 |
| `persist` | `expression` 会随断点落盘，重开 nvim 还在 |
| `order` | 15（source 是 10），所以默认类型仍是行断点，assert 是"同一行上的第二个候选" |
| `request` + `scope` | 与 source 相同 → 自动合组，一次 `setBreakpoints` 发出去 |

## 没用到的东西

没有改 dap-core 任何文件，没有 require 它的内部模块（只用了 `dap-core.util.non_empty`），
也没有自己的 sync 逻辑——请求形状由 `encode` 决定，什么时候发由 core 的 store/sync 决定。

## 局限（故意的）

- 只在 buffer 已加载时能解析（core 不碰 buffer，这是插件的职责）；
- 表达式用文本提取，不解析语法树，多行 assert 不支持；
- 一个断点对应一个 assert；同一行有两个 assert 需要更复杂的 payload（例如 `column`）。
