-- dap-ext/adapters/jdtls.lua
-- Eclipse JDT Language Server 的 DAP 入口（Java）。
--
-- 注意：jar 路径是占位符，真实部署里 jar 名与参数由 jdtls 安装方式决定，
-- 用户必须自己配 transport 或在配置里给 command/args。默认 attach 到已运行的
-- JVM（launch 需要 jdtls 的 launch 包装脚本）。

return {
	type = "jdtls",
	command = "java",
	args = { "-jar", "jdtls-dap.jar" },
	default_request = "attach",
	aliases = { "java" },
}
