-- dap-ext/adapters/codelldb.lua
-- VSCode 的 CodeLLDB 扩展自带的 adapter（Rust/C/C++）。
--
-- 发行包默认走 TCP（codelldb --port 0 自己挑端口），这里只描述最常见的
-- "codelldb 在 PATH 上、走 stdio" 的形态；走 TCP 的话用户用 transport 覆盖。

return {
	type = "codelldb",
	command = "codelldb",
	default_request = "launch",
	aliases = { "rust", "cpp", "c" },
}
