-- dap-core/attach.lua
-- Interactive input helpers for launch/attach configurations. Configuration
-- fields may be functions; dap-core calls them before launch/attach. Raising
-- on cancel or invalid input avoids starting an adapter with an empty target.

local M = {}

local function prompt_int(label, default)
	local input = vim.fn.input(label, tostring(default or ""))
	local n = tonumber(input)
	if not n or n <= 0 or n % 1 ~= 0 then
		error("Attach cancelled or invalid input: " .. tostring(input), 0)
	end
	return n
end

function M.pid(label)
	return prompt_int(label or "PID to attach: ")
end

function M.port(label, default)
	local n = prompt_int(label or "Port: ", default)
	if n > 65535 then
		error("Invalid attach port: " .. tostring(n), 0)
	end
	return n
end

function M.host(label, default)
	local input = vim.fn.input(label or "Host: ", tostring(default or "127.0.0.1"))
	input = vim.trim(input)
	if input == "" then
		error("Attach cancelled: host is empty", 0)
	end
	return input
end

return M
