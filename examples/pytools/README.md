# dap-pytools（示例：发行版助手）

演示"一个发行版在 dap-core 之上该加什么"。core 只提供两个钩子，其余都是普通意图：

| 钩子 | 用它做什么 |
| --- | --- |
| `register_adapter{ prepare = fn }` | venv 探测 → 决定用哪个解释器跑 adapter（改的是 `transport`，不是 launch 参数） |
| `config.set_filetype` | 打开 `.py` 文件时默认用哪条配置 |

```lua
require("dap-pytools").setup({})           -- 自动找 venv / .venv / python3
require("dap-ui").setup({}); require("dap-ui").commands()

:DapCoreUI launch   -- 当前文件（文件类型已绑好），或 launch.json 里的配置
```

`prepare` 在 schema 校验**之前**跑，所以它补出来的字段同样会被校验；
抛错会变成 `adapter_prepare_failed`，不会静默降级。
