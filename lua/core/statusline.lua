-- One statusline component that is built from segments. Instead of every feature adding a component to
-- lualine.lua, it registers a small segment here and the statusline joins the ones that have something to say:
--
--   require("core.statusline").register("jdk", {
--       text = function() return vim.b.jdk_label end, -- nil or "" means: nothing to show
--       cond = function() return vim.bo.filetype == "java" end, -- optional
--       min_width = 100, -- optional: dropped in windows narrower than this
--       order = 30, -- optional: lower comes first (default 50)
--   })
--
-- A segment shows only what is out of the ordinary (a non default state), so the line stays short and a
-- visible segment means something. lualine.lua has the single `component()`; branches and plugins
-- register their own segments, nothing in lualine.lua has to change for them.
local M = {}

local segments = {}
local SEPARATOR = " · "

--- Adds a segment, or replaces the one with the same name
--- @param name string
--- @param spec { text: fun(): string|nil, cond: (fun(): boolean)|nil, min_width: integer|nil, order: integer|nil }
function M.register(name, spec)
	spec.name = name
	spec.order = spec.order or 50
	for index, existing in ipairs(segments) do
		if existing.name == name then
			segments[index] = spec
			table.sort(segments, function(a, b)
				return a.order < b.order
			end)
			return
		end
	end
	table.insert(segments, spec)
	-- table.sort is not stable: the registration order breaks ties
	local position = {}
	for index, segment in ipairs(segments) do
		position[segment] = index
	end
	table.sort(segments, function(a, b)
		if a.order ~= b.order then
			return a.order < b.order
		end
		return position[a] < position[b]
	end)
end

function M.unregister(name)
	for index, segment in ipairs(segments) do
		if segment.name == name then
			table.remove(segments, index)
			return
		end
	end
end

--- Width of the window the statusline is drawn for (the whole screen with a global statusline)
local function width()
	if vim.o.laststatus == 3 then
		return vim.o.columns
	end
	local window = vim.g.statusline_winid
	return vim.api.nvim_win_get_width(window and window ~= 0 and vim.api.nvim_win_is_valid(window) and window or 0)
end

--- The text of all segments that have something to show, in order
function M.text()
	local parts = {}
	local available = width()
	for _, segment in ipairs(segments) do
		if not segment.min_width or available >= segment.min_width then
			-- one broken segment must not take the statusline down
			local ok, shown = pcall(function()
				if segment.cond and not segment.cond() then
					return nil
				end
				return segment.text()
			end)
			if ok and type(shown) == "string" and shown ~= "" then
				table.insert(parts, shown)
			end
		end
	end
	return table.concat(parts, SEPARATOR)
end

--- The lualine component (an empty text hides it, with its separators)
function M.component(options)
	return vim.tbl_extend("force", { M.text }, options or {})
end

-- ---------------------------------------------------------------------------------------------------------------------
-- Defaults: only what differs from the usual
-- ---------------------------------------------------------------------------------------------------------------------

M.register("encoding", {
	order = 10,
	min_width = 80,
	text = function()
		local encoding = vim.bo.fileencoding ~= "" and vim.bo.fileencoding or vim.o.encoding
		return encoding ~= "utf-8" and encoding or nil
	end,
})

M.register("fileformat", {
	order = 11,
	min_width = 80,
	text = function()
		local format = vim.bo.fileformat
		return format ~= "unix" and (format == "dos" and "CRLF" or "CR") or nil
	end,
})

return M
