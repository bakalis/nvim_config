-- gitsigns for Subversion working copies. gitsigns itself only speaks git, so this does the same job on top of
-- `svn cat -r BASE` (the file as of the last update): changed lines get signs in the sign column, and the usual
-- hunk keys work in the buffer.
--
--   ]h / [h       next / previous hunk
--   <leader>hp    preview the hunk (old lines with -, new lines with +)
--   <leader>hr    revert the hunk to BASE
--   <leader>hR    revert the whole buffer to BASE
--
-- Git working copies are left alone (gitsigns handles those), as are files svn does not know.
local M = {}

local namespace = vim.api.nvim_create_namespace("svn_signs")
local group = vim.api.nvim_create_augroup("SvnSigns", { clear = true })

local MAX_LINES = 20000
local DEBOUNCE_MS = 150

local SIGNS = {
	add = { text = "+", hl = "SvnSignsAdd" },
	change = { text = "~", hl = "SvnSignsChange" },
	delete = { text = "_", hl = "SvnSignsDelete" },
	topdelete = { text = "‾", hl = "SvnSignsDelete" },
	changedelete = { text = "~", hl = "SvnSignsChange" },
}

--- per buffer: { base = string[]|nil, hunks = {...}, pending = number }
local state = {}

local function define_highlights()
	local function source(preferred, fallback)
		return vim.fn.hlexists(preferred) == 1 and preferred or fallback
	end
	-- the colors gitsigns uses when it is loaded, so git and svn files look the same
	vim.api.nvim_set_hl(0, "SvnSignsAdd", { link = source("GitSignsAdd", "Added"), default = true })
	vim.api.nvim_set_hl(0, "SvnSignsChange", { link = source("GitSignsChange", "Changed"), default = true })
	vim.api.nvim_set_hl(0, "SvnSignsDelete", { link = source("GitSignsDelete", "Removed"), default = true })
end

--- True when the file belongs to a Subversion working copy (and not to a nearer git repository)
local function in_svn(file)
	local dir = vim.fs.dirname(file)
	local svn = vim.fs.find(".svn", { upward = true, path = dir, limit = 1 })[1]
	if not svn then
		return false
	end
	local git = vim.fs.find(".git", { upward = true, path = dir, limit = 1 })[1]
	return not git or #svn > #git
end

local function buffer_lines(buf)
	return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

--- Hunks between BASE and the buffer: { old_start, old_count, new_start, new_count, kind }
local function compute_hunks(buf)
	local s = state[buf]
	if not (s and s.base) then
		return {}
	end
	local new = buffer_lines(buf)
	local indices = vim.diff(table.concat(s.base, "\n") .. "\n", table.concat(new, "\n") .. "\n", {
		result_type = "indices",
		algorithm = "histogram",
	})
	local hunks = {}
	for _, h in ipairs(indices) do
		local old_start, old_count, new_start, new_count = h[1], h[2], h[3], h[4]
		local kind
		if old_count == 0 then
			kind = "add"
		elseif new_count == 0 then
			kind = new_start == 0 and "topdelete" or "delete"
		elseif old_count > new_count then
			kind = "changedelete"
		else
			kind = "change"
		end
		table.insert(hunks, {
			old_start = old_start,
			old_count = old_count,
			new_start = new_start,
			new_count = new_count,
			kind = kind,
		})
	end
	return hunks
end

local function first_line(hunk)
	return math.max(hunk.new_start, 1)
end

local function last_line(hunk)
	return math.max(hunk.new_start + hunk.new_count - 1, first_line(hunk))
end

local function place(buf, line, kind)
	local sign = SIGNS[kind]
	pcall(vim.api.nvim_buf_set_extmark, buf, namespace, line - 1, 0, {
		sign_text = sign.text,
		sign_hl_group = sign.hl,
		priority = 6,
	})
end

local function render(buf)
	if not (vim.api.nvim_buf_is_valid(buf) and state[buf]) then
		return
	end
	vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
	local hunks = compute_hunks(buf)
	state[buf].hunks = hunks
	for _, h in ipairs(hunks) do
		if h.kind == "add" then
			for line = h.new_start, h.new_start + h.new_count - 1 do
				place(buf, line, "add")
			end
		elseif h.kind == "delete" or h.kind == "topdelete" then
			place(buf, first_line(h), h.kind)
		else
			for line = h.new_start, h.new_start + h.new_count - 1 do
				place(buf, line, "change")
			end
			if h.kind == "changedelete" then
				place(buf, last_line(h), "changedelete")
			end
		end
	end
end

local function schedule_render(buf)
	local s = state[buf]
	if not s then
		return
	end
	s.pending = (s.pending or 0) + 1
	local ticket = s.pending
	vim.defer_fn(function()
		if state[buf] and state[buf].pending == ticket then
			render(buf)
		end
	end, DEBOUNCE_MS)
end

--- Reads the BASE text of the buffer's file (asynchronously) and draws the signs
local function load_base(buf)
	local file = vim.api.nvim_buf_get_name(buf)
	vim.system({ "svn", "cat", "-r", "BASE", "--", vim.fs.basename(file) }, { cwd = vim.fs.dirname(file) }, function(result)
		vim.schedule(function()
			if not (state[buf] and vim.api.nvim_buf_is_valid(buf)) then
				return
			end
			if result.code ~= 0 then -- not versioned (or added and not committed yet): nothing to compare with
				state[buf].base = nil
				vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
				state[buf].hunks = {}
				return
			end
			local text = result.stdout or ""
			if text:find("\0", 1, true) then -- binary
				return
			end
			if vim.bo[buf].fileformat == "dos" then
				text = text:gsub("\r\n", "\n")
			end
			text = text:gsub("\n$", "")
			state[buf].base = text == "" and {} or vim.split(text, "\n", { plain = true })
			render(buf)
		end)
	end)
end

local function hunk_at(buf, line)
	for _, h in ipairs(state[buf].hunks or {}) do
		if line >= first_line(h) and line <= last_line(h) then
			return h
		end
	end
end

local function jump(buf, direction)
	local hunks = state[buf].hunks or {}
	local line = vim.api.nvim_win_get_cursor(0)[1]
	local target
	if direction > 0 then
		for _, h in ipairs(hunks) do
			if first_line(h) > line then
				target = h
				break
			end
		end
	else
		for index = #hunks, 1, -1 do
			if first_line(hunks[index]) < line then
				target = hunks[index]
				break
			end
		end
	end
	if not target then
		vim.notify("No more hunks", vim.log.levels.INFO, { title = "svn" })
		return
	end
	vim.api.nvim_win_set_cursor(0, { first_line(target), 0 })
end

local function preview(buf)
	local h = hunk_at(buf, vim.api.nvim_win_get_cursor(0)[1])
	if not h then
		vim.notify("No hunk under the cursor", vim.log.levels.INFO, { title = "svn" })
		return
	end
	local lines = { string.format("@@ -%d,%d +%d,%d @@", h.old_start, h.old_count, h.new_start, h.new_count) }
	for index = h.old_start, h.old_start + h.old_count - 1 do
		table.insert(lines, "-" .. state[buf].base[index])
	end
	for _, text in ipairs(vim.api.nvim_buf_get_lines(buf, h.new_start - 1, h.new_start - 1 + h.new_count, false)) do
		table.insert(lines, "+" .. text)
	end
	vim.lsp.util.open_floating_preview(lines, "diff", { border = "rounded", focus = false })
end

local function reset_hunk(buf)
	local h = hunk_at(buf, vim.api.nvim_win_get_cursor(0)[1])
	if not h then
		vim.notify("No hunk under the cursor", vim.log.levels.INFO, { title = "svn" })
		return
	end
	local old = vim.list_slice(state[buf].base, h.old_start, h.old_start + h.old_count - 1)
	-- an addition has no old lines: the new ones are removed. A deletion has no new lines: the old ones go after new_start
	local from = h.new_count == 0 and h.new_start or h.new_start - 1
	vim.api.nvim_buf_set_lines(buf, from, from + h.new_count, false, old)
	render(buf)
end

local function reset_buffer(buf)
	if vim.fn.confirm("Revert the whole buffer to the BASE revision?", "&Yes\n&No", 2) ~= 1 then
		return
	end
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, state[buf].base or {})
	render(buf)
end

local function set_keys(buf)
	local function map(lhs, rhs, desc)
		vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, desc = desc })
	end
	map("]h", function()
		jump(buf, 1)
	end, "Next hunk (svn)")
	map("[h", function()
		jump(buf, -1)
	end, "Previous hunk (svn)")
	map("<leader>hp", function()
		preview(buf)
	end, "Preview hunk (svn)")
	map("<leader>hr", function()
		reset_hunk(buf)
	end, "Revert hunk to BASE (svn)")
	map("<leader>hR", function()
		reset_buffer(buf)
	end, "Revert buffer to BASE (svn)")
	local function no_staging()
		vim.notify("Subversion has no staging area", vim.log.levels.INFO, { title = "svn" })
	end
	map("<leader>hs", no_staging, "Stage hunk (not in svn)")
	map("<leader>hu", no_staging, "Undo stage hunk (not in svn)")
end

local function attach(buf)
	if state[buf] or not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	local file = vim.api.nvim_buf_get_name(buf)
	if file == "" or vim.bo[buf].buftype ~= "" or file:find("^%a[%w+.-]*://") then
		return
	end
	if vim.api.nvim_buf_line_count(buf) > MAX_LINES or not vim.uv.fs_stat(file) or not in_svn(file) then
		return
	end
	state[buf] = { hunks = {} }
	set_keys(buf)
	vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
		group = group,
		buffer = buf,
		callback = function()
			schedule_render(buf)
		end,
	})
	vim.api.nvim_create_autocmd("BufWritePost", {
		group = group,
		buffer = buf,
		callback = function()
			load_base(buf)
		end,
	})
	vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
		group = group,
		buffer = buf,
		callback = function()
			state[buf] = nil
		end,
	})
	load_base(buf)
end

function M.setup()
	define_highlights()
	vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = define_highlights })
	vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile", "BufFilePost" }, {
		group = group,
		callback = function(event)
			attach(event.buf)
		end,
	})
	-- after a commit or update in another terminal BASE has moved on
	vim.api.nvim_create_autocmd({ "FocusGained", "ShellCmdPost" }, {
		group = group,
		callback = function()
			local buf = vim.api.nvim_get_current_buf()
			if state[buf] then
				load_base(buf)
			end
		end,
	})
	vim.api.nvim_create_user_command("SvnSignsRefresh", function()
		local buf = vim.api.nvim_get_current_buf()
		if state[buf] then
			load_base(buf)
		else
			attach(buf)
		end
	end, { desc = "Reread BASE and redraw the svn signs of this buffer" })
end

return M
