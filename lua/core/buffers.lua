-- Closing a buffer shows the one you were in before it (like closing a tab in IntelliJ), not its neighbour in the list.
local M = {}

local history = {} -- buffers in the order they were last entered, the latest at the end

local function forget(buf)
	for i = #history, 1, -1 do
		if history[i] == buf then
			table.remove(history, i)
		end
	end
end

vim.api.nvim_create_autocmd("BufEnter", {
	group = vim.api.nvim_create_augroup("buffer-history", { clear = true }),
	callback = function(args)
		forget(args.buf)
		table.insert(history, args.buf)
	end,
})

local function usable(buf, closing)
	return buf ~= closing and vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].buflisted
end

--- The most recently used buffer that is still open, else any open one
local function previous(closing)
	for i = #history, 1, -1 do
		if usable(history[i], closing) then
			return history[i]
		end
	end
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if usable(buf, closing) then
			return buf
		end
	end
end

--- Delete a buffer, keeping its windows: they show the previously used buffer instead
---@param buf integer 0 for the current one
---@param force boolean discard unsaved changes
function M.close(buf, force)
	buf = (buf == 0 or not buf) and vim.api.nvim_get_current_buf() or buf
	if vim.bo[buf].modified and not force then
		vim.notify("Buffer has unsaved changes", vim.log.levels.WARN)
		return
	end
	-- panels and other unlisted buffers close as before
	if vim.bo[buf].buflisted then
		local target = previous(buf)
		for _, win in ipairs(vim.fn.win_findbuf(buf)) do
			-- the last file: leave an empty buffer
			target = target or vim.api.nvim_create_buf(true, false)
			vim.api.nvim_win_set_buf(win, target)
		end
	end
	forget(buf)
	-- a buffer with bufhidden=wipe is already gone once no window shows it
	if vim.api.nvim_buf_is_valid(buf) then
		vim.cmd((force and "bdelete! " or "bdelete ") .. buf)
	end
end

return M
