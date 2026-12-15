# Example adapter descriptors

These files are **examples**, not shipped as part of the plugin runtime.
Copy the `lua/dap-ext/adapters/` directory into your Neovim config (e.g.
`~/.config/nvim/lua/dap-ext/adapters/`) or add this directory to `runtimepath`
and register them yourself:

```lua
require("dap-ext.adapters").install()   -- registers the descriptors below
```

Descriptors only describe how to start/connect an adapter process. Launch
configurations stay in your own config (`config.add` / `dap.configurations`).

Alternatively, use one adapter per file under `dap/<name>.lua` in your config
(plain nvim-dap style table):

```lua
-- dap/debugpy.lua
return {
  type = "executable",
  command = "python3",
  args = { "-m", "debugpy.adapter" },
}
```

and load the whole directory explicitly:

```lua
require("dap-ext.adapters_dir").load({ dir = vim.fn.stdpath("config") .. "/dap" })
```
