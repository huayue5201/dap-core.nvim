-- dap-ext/breakpoint_state.lua
-- 按源文件路径分片持久化断点：断点归属于源文件，重启 Neovim 后不依赖启动 cwd；
-- 没有 source 的断点（function / exception / data 等）归入当前 root 的 workspace 分片。
--
-- 只存用户意图（core 的 persist 白名单），不存 verified 状态/adapter id/命中次数。
-- 源文件断点：<dir>/files/<sha256(canonical_source)>.json
-- 无源断点：  <dir>/workspace/<sha256(canonical_root)>.json
-- 旧版按 cwd 的 <root-hash>.json 会在 setup 时迁移。
local M = {}

local VERSION = 1

local state = {
	enabled = false,
	dir = nil,
	root = nil,
	suppress = false,
	timer = nil,
	handles = {},
	augroup = nil,
	-- shard path -> { [item_key] = item }，最近一次从磁盘读入或写入的内容
	baseline = {},
}

local function default_dir()
	if vim and vim.fn and vim.fn.stdpath then
		local dir = vim.fn.stdpath("state") or vim.fn.stdpath("cache")
		return dir .. "/dap-core/breakpoints"
	end
	return "/tmp/dap-core-breakpoints"
end

local function default_root()
	if vim and vim.fn and vim.fn.getcwd then
		return vim.fn.getcwd()
	end
	return "/"
end

local function is_virtual(path)
	return type(path) == "string" and path:match("^%a[%w+.-]*://") ~= nil
end

--- 规范化源文件路径：绝对路径 + 解析 symlink；虚拟路径（marimo:// 等）原样保留。
function M.canonical_source(path)
	if type(path) ~= "string" or path == "" then
		return nil
	end
	if is_virtual(path) then
		return path
	end
	if vim and vim.fn then
		if vim.fn.fnamemodify then
			local ok, p = pcall(vim.fn.fnamemodify, path, ":p")
			if ok and type(p) == "string" and p ~= "" then
				path = p
			end
		end
		if vim.fn.simplify then
			local ok, p = pcall(vim.fn.simplify, path)
			if ok and type(p) == "string" and p ~= "" then
				path = p
			end
		end
		local uv = vim.uv or vim.loop
		if uv and uv.fs_realpath then
			local rp = uv.fs_realpath(path)
			if not rp then
				-- 文件/目录已不存在（例如旧断点指向被删文件）：解析最近存在的父目录，再拼回剩余部分。
				local tail = {}
				local cur = path
				while cur and cur ~= "" do
					local parent, leaf = cur:match("^(.*)/([^/]+)$")
					if not parent or parent == "" then
						parent = "/"
					end
					if parent == cur or leaf == nil then
						break
					end
					tail[#tail + 1] = leaf
					local parent_rp = uv.fs_realpath(parent)
					if parent_rp then
						local parts = {}
						for i = #tail, 1, -1 do
							parts[#parts + 1] = tail[i]
						end
						local suffix = table.concat(parts, "/")
						rp = (parent_rp == "/" and "" or parent_rp) .. "/" .. suffix
						break
					end
					if parent == "/" then
						break
					end
					cur = parent
				end
			end
			if rp then
				path = rp
			end
		elseif vim.fn.resolve then
			local ok, p = pcall(vim.fn.resolve, path)
			if ok and type(p) == "string" and p ~= "" then
				path = p
			end
		end
	end
	if #path > 1 then
		path = path:gsub("/+$", "")
	end
	return path
end

local function hash_text(s)
	if vim and vim.fn and vim.fn.sha256 then
		local ok, h = pcall(vim.fn.sha256, s)
		if ok and type(h) == "string" and h ~= "" then
			return h
		end
	end
	-- 纯 Lua 兜底（少用，避免 hash 依赖宿主）
	local h1, h2 = 5381, 52711
	for i = 1, #s do
		local b = s:byte(i)
		h1 = (h1 * 33 + b) % 4294967296
		h2 = (h2 * 31 + b) % 4294967291
	end
	return string.format("%08x%08x-%d", h1, h2, #s)
end

--- 源文件 → 分片文件名（纯函数，便于单测）。
function M.shard_for(source, dir)
	local canon = M.canonical_source(source) or tostring(source or "")
	dir = dir or state.dir or default_dir()
	return dir .. "/files/" .. hash_text(canon) .. ".json"
end

--- 兼容旧名字：现在按源文件路径而不是项目根分片。
function M.file_for(source, dir)
	return M.shard_for(source, dir)
end

--- 无 source 断点（function/exception/data 等）的工作区分片。
function M.workspace_file_for(root, dir)
	local canon = M.canonical_source(root or default_root()) or tostring(root or "/")
	dir = dir or state.dir or default_dir()
	return dir .. "/workspace/" .. hash_text(canon) .. ".json"
end

--- 旧版按 cwd 的断点文件名（只用于迁移旧数据）。
function M.legacy_file_for(root, dir)
	root = tostring(root or "/")
	dir = dir or state.dir or default_dir()
	local safe = root:gsub("^/", ""):gsub("[^%w%-_%.]", "_")
	if #safe > 80 then
		safe = safe:sub(-80)
	end
	local hash = ""
	if vim and vim.fn and vim.fn.sha256 then
		hash = vim.fn.sha256(root):sub(1, 12) .. "-"
	end
	return dir .. "/" .. hash .. safe .. ".json"
end

local function get_core()
	local ok, core = pcall(require, "dap-core")
	if ok then
		return core
	end
	return nil
end

local function get_persist()
	local ok, persist = pcall(require, "dap-core.breakpoint.persist")
	if ok then
		return persist
	end
	return nil
end

local MUTABLE_PAYLOAD_KEYS = {
	condition = true,
	hit_condition = true,
	log_message = true,
	label = true,
}

local function stable_encode(v, seen)
	local t = type(v)
	if t == "table" then
		if seen[v] then
			return '"[cycle]"'
		end
		seen[v] = true
		local keys = {}
		for k in pairs(v) do
			keys[#keys + 1] = k
		end
		table.sort(keys, function(a, b)
			return tostring(a) < tostring(b)
		end)
		local parts = {}
		for _, k in ipairs(keys) do
			parts[#parts + 1] = string.format("%q", tostring(k)) .. ":" .. stable_encode(v[k], seen)
		end
		seen[v] = nil
		return "{" .. table.concat(parts, ",") .. "}"
	elseif t == "string" then
		return string.format("%q", v)
	elseif t == "number" or t == "boolean" then
		return tostring(v)
	end
	return "null"
end

--- 断点身份 key：payload 去掉可变更字段后的稳定序列化；避免同一断点改条件/标签时被当成新断点。
local function item_key(item)
	local p = type(item) == "table" and type(item.payload) == "table" and item.payload or {}
	local keys = {}
	for k in pairs(p) do
		if type(k) == "string" and not MUTABLE_PAYLOAD_KEYS[k] then
			keys[#keys + 1] = k
		end
	end
	table.sort(keys)
	local id = {}
	for _, k in ipairs(keys) do
		local val = p[k]
		if k == "source" and type(val) == "table" and val.path then
			val = M.canonical_source(val.path) or tostring(val.path)
		end
		id[#id + 1] = k .. "=" .. stable_encode(val, {})
	end
	return tostring(item and item.kind or "") .. "|" .. table.concat(id, "&")
end

local function item_sig(item)
	return stable_encode(item, {})
end

local function items_map(list)
	local map = {}
	for _, it in ipairs(list or {}) do
		if type(it) == "table" then
			map[item_key(it)] = it
		end
	end
	return map
end

local function map_to_list(map)
	local keys = {}
	for k in pairs(map or {}) do
		keys[#keys + 1] = k
	end
	table.sort(keys)
	local out = {}
	for _, k in ipairs(keys) do
		out[#out + 1] = map[k]
	end
	return out
end

local function lists_equal(list, baseline_map)
	local map = items_map(list)
	for k, v in pairs(map) do
		local b = baseline_map[k]
		if not b or item_sig(b) ~= item_sig(v) then
			return false
		end
	end
	for k in pairs(baseline_map) do
		if not map[k] then
			return false
		end
	end
	return true
end

local function read_shard_raw(path)
	local persist = get_persist()
	if not persist or not persist.read_data then
		return nil
	end
	local data, err = persist.read_data(path)
	if not data then
		return nil, err
	end
	return data
end

local function read_shard_items(path)
	local data = read_shard_raw(path)
	local items = type(data) == "table" and type(data.breakpoints) == "table" and data.breakpoints or nil
	return data, items
end

local function write_shard_data(path, data)
	local persist = get_persist()
	if not persist or not persist.write_data then
		return false, "persist module unavailable"
	end
	return persist.write_data(path, data)
end

-- 三路合并：base 为上次加载/写入内容，ours 为本次内存状态，theirs 为磁盘现状。
-- 保留对端新加/未与本地冲突的修改，同时让本地显式删除生效。
local function merge_three_way(base, ours, theirs)
	local out = {}
	local keys, seen = {}, {}
	local function add_key(k)
		if not seen[k] then
			seen[k] = true
			keys[#keys + 1] = k
		end
	end
	for k in pairs(base) do
		add_key(k)
	end
	for k in pairs(ours) do
		add_key(k)
	end
	for k in pairs(theirs) do
		add_key(k)
	end
	for _, k in ipairs(keys) do
		local b, o, t = base[k], ours[k], theirs[k]
		local o_changed = o ~= nil and (b == nil or item_sig(o) ~= item_sig(b))
		local o_deleted = b ~= nil and o == nil
		local t_changed = t ~= nil and (b == nil or item_sig(t) ~= item_sig(b))
		local t_deleted = b ~= nil and t == nil
		if o_changed then
			out[k] = o
		elseif o_deleted then
			out[k] = nil
		else
			if t_changed then
				out[k] = t
			elseif t_deleted then
				out[k] = nil
			elseif o ~= nil then
				out[k] = o
			elseif t ~= nil then
				out[k] = t
			end
		end
	end
	return out
end

local function list_json_in(dir_path)
	if not (vim and vim.fn and vim.fn.globpath) then
		return {}
	end
	local ok, list = pcall(vim.fn.globpath, dir_path, "*.json", false, true)
	if not ok or type(list) ~= "table" then
		return {}
	end
	table.sort(list)
	return list
end

local function add_items_to_shard(path, items, meta)
	if #items == 0 then
		return true
	end
	local data, existing = read_shard_items(path)
	local merged = items_map(existing or {})
	for _, it in ipairs(items) do
		local k = item_key(it)
		if merged[k] == nil then
			merged[k] = it
		end
	end
	local list = map_to_list(merged)
	local out_data = {
		version = type(data) == "table" and data.version or VERSION,
		source = type(data) == "table" and data.source or nil,
		root = type(data) == "table" and data.root or nil,
		breakpoints = list,
	}
	if meta then
		if meta.source and not out_data.source then
			out_data.source = meta.source
		end
		if meta.root and not out_data.root then
			out_data.root = meta.root
		end
	end
	return write_shard_data(path, out_data)
end

-- 迁移旧版按 cwd 的断点文件：源断点拆到 files/，当前 root 的无源断点移到 workspace/；
-- 其他 root 的旧文件保留其中尚未迁移的无源断点，等从那个 root 启动时再迁移。
local function migrate_legacy(dir, root, raw_root)
	local files = list_json_in(dir)
	if #files == 0 then
		return 0
	end
	local current_legacy = M.legacy_file_for(root, dir)
	local raw_legacy = raw_root and M.legacy_file_for(raw_root, dir) or nil
	local moved_total = 0
	for _, file in ipairs(files) do
		local data, items = read_shard_items(file)
		if items and #items > 0 then
			local is_current = file == current_legacy or file == raw_legacy
			local by_shard, remaining = {}, {}
			for _, item in ipairs(items) do
				local p = type(item) == "table" and item.payload or nil
				local src = type(p) == "table" and type(p.source) == "table" and p.source.path or nil
				if type(src) == "string" and src ~= "" then
					local canon = M.canonical_source(src) or src
					local target = M.shard_for(canon, dir)
					local bucket = by_shard[target]
					if not bucket then
						bucket = { items = {}, meta = { source = canon } }
						by_shard[target] = bucket
					end
					bucket.items[#bucket.items + 1] = item
				elseif is_current then
					local target = M.workspace_file_for(root, dir)
					local bucket = by_shard[target]
					if not bucket then
						bucket = { items = {}, meta = { root = M.canonical_source(root) or root } }
						by_shard[target] = bucket
					end
					bucket.items[#bucket.items + 1] = item
				else
					remaining[#remaining + 1] = item
				end
			end
			local moved = #items - #remaining
			if moved > 0 then
				local all_ok = true
				for target, bucket in pairs(by_shard) do
					local ok = add_items_to_shard(target, bucket.items, bucket.meta)
					if not ok then
						all_ok = false
					end
				end
				if all_ok then
					moved_total = moved_total + moved
					if #remaining == 0 then
						pcall(os.remove, file)
					else
						write_shard_data(file, {
							version = type(data) == "table" and data.version or VERSION,
							breakpoints = remaining,
						})
					end
				end
			end
		elseif type(data) == "table" then
			pcall(os.remove, file)
		end
	end
	return moved_total
end

local function cancel_timer()
	if state.timer then
		pcall(state.timer.stop)
		pcall(state.timer.close)
		state.timer = nil
	end
end

local function notify_error(err, opts)
	if vim and vim.notify and not opts.quiet then
		vim.schedule(function()
			vim.notify("dap: failed to save breakpoints: " .. tostring(err), vim.log.levels.WARN)
		end)
	end
end

local function load_shard_into_core(path, baseline)
	local core = get_core()
	if not core then
		return 0
	end
	local data, items = read_shard_items(path)
	if not data then
		return 0
	end
	local count = core.load_breakpoints(path)
	if type(count) ~= "number" then
		count = 0
	end
	if type(items) == "table" then
		baseline[path] = items_map(items)
	end
	return count
end

local function group_desired(core)
	local ok, bps = pcall(core.breakpoints)
	if not ok or type(bps) ~= "table" or not bps.persist or not bps.store or not bps.registry then
		return nil, "breakpoint subsystem unavailable"
	end
	local data, err = bps.persist.dump(bps.store, bps.registry)
	if not data then
		return nil, err
	end
	local grouped = {}
	local dir = state.dir or default_dir()
	local root = state.root or default_root()
	local root_label = M.canonical_source(root) or tostring(root)
	local wsfile = M.workspace_file_for(root, dir)
	for _, item in ipairs(data.breakpoints or {}) do
		local p = type(item) == "table" and item.payload or nil
		local src = type(p) == "table" and type(p.source) == "table" and p.source.path or nil
		local path, meta
		if type(src) == "string" and src ~= "" then
			local canon = M.canonical_source(src) or src
			path = M.shard_for(canon, dir)
			meta = { source = canon }
		else
			path = wsfile
			meta = { root = root_label }
		end
		local g = grouped[path]
		if not g then
			g = { meta = meta, items = {} }
			grouped[path] = g
		end
		g.items[#g.items + 1] = item
	end
	return grouped
end

local function save_now(opts)
	opts = opts or {}
	if state.suppress and not opts.force then
		return false
	end
	if not state.root then
		return false
	end
	local core = get_core()
	if not core then
		return false
	end
	local grouped, gerr = group_desired(core)
	if not grouped then
		notify_error(gerr, opts)
		return false
	end

	local targets = {}
	local function add_target(p)
		targets[p] = true
	end
	if opts.all then
		for p in pairs(state.baseline) do
			add_target(p)
		end
		for p in pairs(grouped) do
			add_target(p)
		end
	else
		for p, g in pairs(grouped) do
			local base = state.baseline[p] or {}
			if not lists_equal(g.items, base) then
				add_target(p)
			end
		end
		for p, base in pairs(state.baseline) do
			if not grouped[p] and next(base) ~= nil then
				add_target(p)
			end
		end
	end

	local paths = {}
	for p in pairs(targets) do
		paths[#paths + 1] = p
	end
	table.sort(paths)

	local first_err = nil
	for _, path in ipairs(paths) do
		local base = state.baseline[path] or {}
		local disk_data, disk_items = read_shard_items(path)
		local theirs = items_map(disk_items or {})
		local group = grouped[path]
		local ours = group and items_map(group.items) or {}
		local merged = merge_three_way(base, ours, theirs)
		local merged_list = map_to_list(merged)
		if #merged_list == 0 then
			pcall(os.remove, path)
			state.baseline[path] = nil
		else
			local meta = group and group.meta or {}
			local out_data = {
				version = type(disk_data) == "table" and disk_data.version or VERSION,
				source = type(disk_data) == "table" and disk_data.source or nil,
				root = type(disk_data) == "table" and disk_data.root or nil,
				breakpoints = merged_list,
			}
			if meta.source and not out_data.source then
				out_data.source = meta.source
			end
			if meta.root and not out_data.root then
				out_data.root = meta.root
			end
			if not out_data.source and not out_data.root then
				local first = merged_list[1]
				local p = type(first) == "table" and type(first.payload) == "table" and first.payload or nil
				local src = type(p) == "table" and type(p.source) == "table" and p.source.path or nil
				if type(src) == "string" and src ~= "" then
					out_data.source = M.canonical_source(src) or src
				else
					out_data.root = M.canonical_source(state.root) or tostring(state.root)
				end
			end
			local ok, werr = write_shard_data(path, out_data)
			if ok then
				state.baseline[path] = merged
			else
				first_err = first_err or werr
			end
		end
	end
	if first_err then
		notify_error(first_err, opts)
		return false
	end
	return true
end

local function schedule_save()
	if state.suppress then
		return
	end
	cancel_timer()
	local uv = vim and (vim.uv or vim.loop)
	if not uv then
		return
	end
	local timer = uv.new_timer()
	if not timer then
		return
	end
	state.timer = timer
	timer:start(300, 0, function()
		vim.schedule(function()
			cancel_timer()
			save_now()
		end)
	end)
end

--- 读取所有源文件分片 + 当前 root 的 workspace 分片（追加到 store）。
function M.load(opts)
	opts = opts or {}
	local dir = state.dir or default_dir()
	local root = opts.root or state.root or default_root()
	local core = get_core()
	if not core then
		return 0
	end
	local count = 0
	local baseline = opts.baseline or state.baseline
	for _, file in ipairs(list_json_in(dir .. "/files")) do
		count = count + load_shard_into_core(file, baseline)
	end
	local wsfile = M.workspace_file_for(root, dir)
	if read_shard_raw(wsfile) then
		count = count + load_shard_into_core(wsfile, baseline)
	end
	return count
end

--- 切换 workspace root（只影响无 source 的断点；不再清空/替换源文件断点）。
function M.switch(root, opts)
	opts = opts or {}
	root = M.canonical_source(root or default_root()) or default_root()
	if root == state.root then
		return 0
	end
	save_now({ force = true })
	state.root = root
	local count = 0
	local wsfile = M.workspace_file_for(root, state.dir)
	if read_shard_raw(wsfile) then
		state.suppress = true
		count = load_shard_into_core(wsfile, state.baseline)
		state.suppress = false
	end
	return count
end

function M.save()
	return save_now()
end

function M.root()
	return state.root
end

--- 停掉监听并把 enabled 置回 false，但**不保存**当前 store（detach 用于 core.setup 重建 store 前）。
function M.detach()
	cancel_timer()
	for _, h in ipairs(state.handles) do
		pcall(function()
			if type(h) == "table" and h.close then
				h.close()
			elseif type(h) == "function" then
				h()
			end
		end)
	end
	state.handles = {}
	if state.augroup and vim and vim.api then
		pcall(vim.api.nvim_del_augroup_by_id, state.augroup)
		state.augroup = nil
	end
	state.enabled = false
end

--- 启用按源文件路径断点持久化。
---@param opts { dir:string?, root:string?, notify:boolean? }?
function M.setup(opts)
	opts = opts or {}
	if state.enabled then
		-- 不能走 disable()：它会 save_now 当前（可能已被 core.setup 换成新）的 store，
		-- 把磁盘上的旧断点覆盖成空文件。这里只摘监听，随后从磁盘重新读。
		M.detach()
	end
	state.enabled = true
	state.dir = opts.dir or default_dir()
	local raw_root = opts.root or default_root()
	state.root = M.canonical_source(raw_root) or raw_root
	state.baseline = {}
	state.suppress = true
	local migrated = migrate_legacy(state.dir, state.root, raw_root)
	local count = M.load({ root = state.root })
	state.suppress = false
	if count > 0 or migrated > 0 then
		local ok, log = pcall(require, "dap-core.log")
		if ok and log and log.write then
			log.write(
				"info",
				"restored %d breakpoint(s) from %s (migrated %d legacy)",
				count,
				tostring(state.dir),
				migrated
			)
		end
	end
	local core = get_core()
	if core then
		local events = {
			"breakpoint.added",
			"breakpoint.removed",
			"breakpoint.cleared",
			"breakpoint.patched",
			"breakpoint.updated",
			"breakpoint.restored",
		}
		for _, ev in ipairs(events) do
			local h = core.on(ev, function()
				schedule_save()
			end)
			state.handles[#state.handles + 1] = h
		end
	end
	if vim and vim.api and vim.api.nvim_create_augroup then
		state.augroup = vim.api.nvim_create_augroup("DapCoreBreakpointState", { clear = true })
		vim.api.nvim_create_autocmd("VimLeavePre", {
			group = state.augroup,
			callback = function()
				cancel_timer()
				save_now({ force = true })
			end,
		})
	end
	return M
end

function M.disable()
	cancel_timer()
	save_now({ force = true })
	M.detach()
end

function M._state()
	return state
end

return M
