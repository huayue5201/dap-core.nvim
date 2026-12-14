-- dap-core/breakpoint/types/exception.lua
-- 异常断点：DAP 里它是 filters 列表，不是"位置 + 元素"。
--
-- 正因为它形状不同，才需要 descriptor 的组级钩子（`payload` + `batch`），
-- 而不是在 core 里写一个 `if request == "setExceptionBreakpoints"` 分支。
-- 于是 UI 可以完全不知道"异常断点长什么样"，仍然能列出/开关它。

local M = {
	name = "exception",
	label = "Exception",
	position = "none",
	scope = "global",
	request = "setExceptionBreakpoints",
	order = 40,
	required = { "filter" },
	persist = { "filter", "condition", "hit_condition", "label" },

	-- 注意：DAP 没有 supportsExceptionBreakpointFilters 这个字段。
	-- "支持异常断点"的证据是 adapter 在 initialize 里给了 exceptionBreakpointFilters 列表。
	available = function(caps)
		if not caps then
			return true
		end
		if type(caps.known) == "function" and caps:known() == false then
			return true
		end
		local list = caps.get and caps:get("exception_filters") or caps.exceptionBreakpointFilters
		if type(list) == "table" and #list > 0 then
			return true
		end
		return caps:supports("exception_filter_options")
	end,

	validate = function(payload)
		if type(payload.filter) ~= "string" or payload.filter == "" then
			return false, "exception.filter must be a non-empty string"
		end
		return true
	end,

	-- 从锚点建异常断点：anchor.filter 来自"adapter 声明的 filter 列表"
	-- （UI 从 initialize 的 capabilities 或 adapter 配置里取，core 不认识具体值）
	from_anchor = function(anchor)
		if type(anchor.filter) == "string" and anchor.filter ~= "" then
			return { filter = anchor.filter, condition = anchor.condition }
		end
		return nil
	end,

	matches = function(bp, anchor)
		return type(anchor.filter) == "string" and bp.payload.filter == anchor.filter
	end,

	encode = function(bp)
		local el = { filter = bp.payload.filter }
		if bp.payload.condition then
			el.condition = bp.payload.condition
		end
		return el
	end,

	decode = function(el, bp)
		-- 组级反馈，逐条 decode 很少用；保留以免 future adapter 返回元素
		bp.verified = el.verified ~= false
		return { status = bp.verified and "verified" or "rejected" }
	end,

	-- groups 是 { {bp=..., kind=...}, ... }；这里输出 setExceptionBreakpoints 的参数
	payload = function(entries, opts)
		local filters = {}
		local filter_options = {}
		local supports_options = not opts or not opts.caps or opts.caps:supports("exception_filter_options")
		for _, e in ipairs(entries) do
			local p = e.bp.payload
			table.insert(filters, p.filter)
			if supports_options and (p.condition or p.break_on) then
				table.insert(filter_options, { filterId = p.filter, condition = p.condition })
			end
		end
		local out = { filters = filters }
		if #filter_options > 0 then
			out.filterOptions = filter_options
		end
		return out
	end,

	batch = true,
}

return M
