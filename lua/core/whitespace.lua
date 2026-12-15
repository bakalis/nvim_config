-- A mode that makes whitespace visible, <leader>tw (or :WhitespaceToggle):
--   * spaces, tabs and non breaking spaces are drawn as characters (· → ␣) through 'list'
--   * every kind gets a tinted background of its own: spaces blue, tabs yellow, trailing whitespace red,
--     so mixed indentation and stray spaces at the end of a line stand out
-- The colors are derived from the current colorscheme (diagnostic colors blended into the background), and follow
-- when the theme or the background changes.
local M = {}

local KINDS = {
	-- name, pattern, source highlight, tint strength, priority (higher wins where patterns overlap)
	{ name = "VisibleWhitespaceSpace", pattern = [[ \+]], source = "DiagnosticInfo", amount = 0.16, priority = 10 },
	{ name = "VisibleWhitespaceNbsp", pattern = [[\%u00a0\+]], source = "DiagnosticHint", amount = 0.3, priority = 11 },
	{ name = "VisibleWhitespaceTab", pattern = [[\t\+]], source = "DiagnosticWarn", amount = 0.24, priority = 12 },
	{ name = "VisibleWhitespaceTrailing", pattern = [[\s\+$]], source = "DiagnosticError", amount = 0.38, priority = 13 },
}

local enabled = false
local saved -- 'list' and 'listchars' as they were before
local group = vim.api.nvim_create_augroup("VisibleWhitespace", { clear = true })

local function blend(top, bottom, amount)
	local result = 0
	for _, shift in ipairs({ 16, 8, 0 }) do
		local a, b = bit.band(bit.rshift(top, shift), 0xff), bit.band(bit.rshift(bottom, shift), 0xff)
		result = result + bit.lshift(math.floor(a * amount + b * (1 - amount) + 0.5), shift)
	end
	return result
end

local function define_highlights()
	local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
	-- a transparent theme has no background to blend with
	local background = normal.bg or (vim.o.background == "light" and 0xffffff or 0x1e1e1e)
	local foreground = normal.fg or (vim.o.background == "light" and 0x333333 or 0xcccccc)
	for _, kind in ipairs(KINDS) do
		local color = vim.api.nvim_get_hl(0, { name = kind.source, link = false }).fg or foreground
		vim.api.nvim_set_hl(0, kind.name, { bg = blend(color, background, kind.amount) })
	end
	-- the characters themselves: quiet, the tint does the work
	vim.api.nvim_set_hl(0, "Whitespace", { fg = blend(foreground, background, 0.4) })
end

local function eligible(win)
	if vim.api.nvim_win_get_config(win).relative ~= "" then
		return false -- floats: pickers, previews
	end
	return vim.bo[vim.api.nvim_win_get_buf(win)].buftype == ""
end

local function remove_matches(win)
	for _, id in ipairs(vim.w[win].visible_whitespace or {}) do
		pcall(vim.fn.matchdelete, id, win)
	end
	vim.w[win].visible_whitespace = nil
end

local function add_matches(win)
	if vim.w[win].visible_whitespace or not eligible(win) then
		return
	end
	local ids = {}
	for _, kind in ipairs(KINDS) do
		table.insert(ids, vim.fn.matchadd(kind.name, kind.pattern, kind.priority, -1, { window = win }))
	end
	vim.w[win].visible_whitespace = ids
end

--- Matches belong to a window, so every window that shows a normal buffer gets its own set
local function refresh_windows()
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		if enabled and eligible(win) then
			add_matches(win)
		else
			remove_matches(win)
		end
	end
end

function M.enable()
	if enabled then
		return
	end
	enabled = true
	saved = { list = vim.o.list, listchars = vim.o.listchars }
	vim.o.listchars = "tab:→ ,space:·,nbsp:␣,trail:·,extends:›,precedes:‹"
	vim.o.list = true
	define_highlights()
	refresh_windows()
	vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = define_highlights })
	vim.api.nvim_create_autocmd({ "WinNew", "WinEnter", "BufWinEnter", "TabEnter" }, {
		group = group,
		callback = function()
			refresh_windows()
		end,
	})
end

function M.disable()
	if not enabled then
		return
	end
	enabled = false
	vim.api.nvim_clear_autocmds({ group = group })
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		remove_matches(win)
	end
	vim.o.list = saved.list
	vim.o.listchars = saved.listchars
end

function M.toggle()
	if enabled then
		M.disable()
	else
		M.enable()
	end
	vim.notify("Visible whitespace " .. (enabled and "on" or "off"), vim.log.levels.INFO, { title = "Whitespace" })
end

function M.setup()
	vim.api.nvim_create_user_command("WhitespaceToggle", M.toggle, { desc = "Show or hide whitespace in color" })
	vim.keymap.set("n", "<leader>tw", M.toggle, { desc = "[T]oggle visible [W]hitespace" })
end

return M
