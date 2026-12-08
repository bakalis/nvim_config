-- A "Request" tab in rest.nvim's result pane, showing what was sent: method, URL, headers and body with
-- all variables filled in. rest.nvim cannot add panes, so this slips one into the list as the pane is
-- created: setup() must run before anything requires rest-nvim.request or rest-nvim.ui.result.

local M = {}

local sent -- lines describing the last request

local function describe(req)
	local utils = require("rest-nvim.utils")
	local url = utils.url_decode(req.url)
	local lines = { "### " .. req.name, req.method .. " " .. url .. (req.http_version and " " .. req.http_version or "") }

	local names = vim.tbl_keys(req.headers)
	table.sort(names)
	for _, name in ipairs(names) do
		for _, value in ipairs(req.headers[name]) do
			table.insert(lines, name .. ": " .. value)
		end
	end
	if #(req.cookies or {}) > 0 then
		local cookies = vim.tbl_map(function(cookie)
			return cookie.name .. "=" .. cookie.value
		end, req.cookies)
		table.insert(lines, "cookie: " .. table.concat(cookies, "; "))
	end

	local body = req.body
	if body then
		local text = body.data
		if body.__TYPE == "external" then
			-- `<@` sends the file as it is, without reading it here
			-- multipart bodies carry a readable version (rest-nvim/multipart.lua)
			text = body.data.preview or body.data.content or ("<@ " .. body.data.path)
		end
		table.insert(lines, "")
		vim.list_extend(lines, vim.split(tostring(text or ""), "\r?\n"))
	end
	return lines
end

local pane = {
	name = "Request",
	render = function(self)
		vim.treesitter.stop(self.bufnr)
		if sent then
			pcall(vim.treesitter.start, self.bufnr, "http")
		end
		vim.api.nvim_buf_set_lines(self.bufnr, 0, -1, false, sent or { "No request sent yet" })
	end,
}

function M.setup()
	local panes = require("rest-nvim.ui.panes")
	local create_pane_group = panes.create_pane_group
	panes.create_pane_group = function(name, list, opts)
		if name == "rest_nvim_result" then
			table.insert(list, 2, pane) -- right after "Response"
		end
		return create_pane_group(name, list, opts)
	end

	-- registered after rest.nvim's own handler, so the headers it adds are already there
	vim.api.nvim_create_autocmd("User", {
		group = vim.api.nvim_create_augroup("rest-request-pane", { clear = true }),
		pattern = "RestRequestPre",
		callback = function()
			local ok, lines = pcall(describe, _G.rest_request)
			sent = ok and lines or { "Could not show the request: " .. tostring(lines) }
		end,
	})
end

return M
