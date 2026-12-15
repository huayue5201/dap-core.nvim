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
