-- dap-ext/adapters/netcoredbg.lua
-- Samsung 的 .NET 调试器（MIT）。参数形态与 VSCode 的 C# 扩展一致。

return {
	type = "netcoredbg",
	command = "netcoredbg",
	args = { "--interpreter=vscode" },
	default_request = "launch",
	aliases = { "csharp", "dotnet" },
}
