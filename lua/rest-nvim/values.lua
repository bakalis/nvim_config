-- <leader>th in a .http file: show what each {{variable}} stands for, after it, like inlay hints. The values come from
-- rest.nvim's own lookup (the @name = value lines above, the selected env file, what scripts saved, the environment),
-- so they are what a request would send now.
local M = {}

local namespace = vim.api.nvim_create_namespace("rest-variable-values")
local group = vim.api.nvim_create_augroup("rest-variable-values", { clear = true })

local MAX_LENGTH = 50

local function shorten(value)
	value = value:gsub("%c+", " ")
	if vim.fn.strchars(value) > MAX_LENGTH then
		value = vim.fn.strcharpart(value, 0, MAX_LENGTH) .. "…"
	end
	return value
end

-- Each value is a badge: italic on a tinted background with rounded ends, so it cannot pass for text of the file
local LEFT, RIGHT = "\u{e0b6}", "\u{e0b4}" -- Nerd Font half circles
local kinds = { RestValue = "DiagnosticHint", RestValueMissing = "DiagnosticWarn", RestValueLater = "Comment" }

--- `amount` of the color `top` over `bottom`
local function blend(top, bottom, amount)
	local result = 0
	for _, shift in ipairs({ 16, 8, 0 }) do
		local a, b = bit.band(bit.rshift(top, shift), 0xff), bit.band(bit.rshift(bottom, shift), 0xff)
		result = result + bit.lshift(math.floor(a * amount + b * (1 - amount) + 0.5), shift)
	end
	return result
end

--- Taken from the current colorscheme on every draw, so changing the theme or the background carries over
local function define_highlights()
	local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
	-- a transparent theme has no background to blend with
	local background = normal.bg or (vim.o.background == "light" and 0xffffff or 0x1e1e1e)
	for name, source in pairs(kinds) do
		local color = vim.api.nvim_get_hl(0, { name = source, link = false }).fg or normal.fg or 0x888888
		local tint = blend(color, background, 0.22)
		vim.api.nvim_set_hl(0, name, { fg = color, bg = tint, italic = true })
		vim.api.nvim_set_hl(0, name .. "Edge", { fg = tint })
	end
end

local function badge(text, highlight)
	return { { " " }, { LEFT, highlight .. "Edge" }, { text, highlight }, { RIGHT, highlight .. "Edge" } }
end

--- The names pre-request scripts set, for each line of the section they are in
local function script_names(lines)
	local by_line, names = {}, {}
	for row, line in ipairs(lines) do
		if line:match("^###") then
			names = {}
		end
		local name = line:match("request%.variables%.set%(%s*[\"']([^\"']+)[\"']")
		if name then
			names[name] = true
		end
		by_line[row] = names
	end
	return by_line
end

local function render(buf)
	vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
	define_highlights()
	local context = require("rest-nvim.context").Context:new()
	local env = vim.b[buf]._rest_nvim_env_file
	if env and vim.uv.fs_stat(env) then
		context:load_file(env)
	end
	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	local from_script = script_names(lines)
	local saved = require("rest-nvim.script.javascript").globals

	local function describe(name, row)
		if vim.startswith(name, "$") then
			return "generated when sent", "RestValueLater"
		end
		if from_script[row][name] then
			return "set by the script when sent", "RestValueLater"
		end
		if context.vars[name] == nil and saved[name] == nil and vim.env[name] == nil then
			return "not set", "RestValueMissing"
		end
		return shorten(context:resolve(name)), "RestValue"
	end

	local in_script = false
	for row, line in ipairs(lines) do
		if line:match("^%s*[<>]%s*{%%") then
			in_script = true
		end
		if not in_script and not line:match("^%s*#") then
			for start, name, finish in line:gmatch("(){{(.-)}}()") do
				local text, highlight = describe(vim.trim(name), row)
				vim.api.nvim_buf_set_extmark(buf, namespace, row - 1, finish - 1, {
					virt_text = badge(text, highlight),
					virt_text_pos = "inline",
				})
			end
			-- declarations count from their line on
			local name, value = line:match("^@([^%s=]+)%s*=%s*(.-)%s*$")
			if name then
				value = value:gsub("{{(.-)}}", function(inner)
					return context:resolve(vim.trim(inner))
				end)
				context:set_global(name, value)
			end
		end
		if in_script and line:find("%}", 1, true) then
			in_script = false
		end
	end
end

function M.toggle()
	local buf = vim.api.nvim_get_current_buf()
	vim.api.nvim_clear_autocmds({ group = group, buffer = buf })
	if vim.b[buf].rest_values then
		vim.b[buf].rest_values = false
		vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
		return
	end
	vim.b[buf].rest_values = true
	render(buf)
	-- BufEnter: after picking another env file. CursorHold: after a script saved a new value
	vim.api.nvim_create_autocmd({ "BufEnter", "TextChanged", "InsertLeave", "CursorHold" }, {
		group = group,
		buffer = buf,
		callback = function()
			render(buf)
		end,
	})
end

return M
