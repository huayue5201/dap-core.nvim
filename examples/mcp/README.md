# dap-mcp —— 把 dap-core 的工具表暴露成 MCP server

这不是一个完整产品，是一个**薄适配层示例**：证明 AI 层需要的东西只有三样
（读 snapshot、调意图、订阅事件），因此接到任何宿主都是几十行。

```
nvim --headless -u NONE --cmd 'set rtp+=/path/to/dap-core.nvim' -l examples/mcp/server.lua
```

在 MCP 客户端配置里指向上面这条命令即可。工具名与 dap-core 的意图一一对应
（点号换成下划线），`dap/context` 是非标准扩展，直接返回当前现场文本。

边界：
- 只暴露工具调用，不暴露任意 Lua / 文件读写；
- 工具失败用 `isError: true` 回给模型（jsonrpc error 会让模型看不到原因）；
- 纯函数 `handle()` 可单测（见 `tests/spec_mcp.lua`）。
