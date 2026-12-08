-- multipart/form-data for rest.nvim, which parses such bodies but cannot send them. Written as in IntelliJ:
--
--   Content-Type: multipart/form-data; boundary=boundary
--
--   --boundary
--   Content-Disposition: form-data; name="file"; filename="report.pdf"
--
--   < ./report.pdf
--   --boundary--
--
-- A part whose content is a single `< path` line sends that file byte for byte (path relative to the .http file).
-- {{variables}} are filled in everywhere else. The body is put together in a temporary file, since files may be binary.

local M = {}

local function expand(text, context)
	text = text:gsub("{{(.-)}}", function(name)
		return context:resolve(vim.trim(name))
	end)
	return text
end

local function read(path)
	local file = io.open(path, "rb")
	if not file then
		return nil
	end
	local content = file:read("*a")
	file:close()
	return content
end

--- The bytes to send and a readable version of them (files shown as `< path`). Raises on a malformed body.
---@param text string the body as written in the .http file
---@param directory string where relative file paths start
function M.build(text, context, directory)
	local lines = vim.split((text:gsub("\r", "")), "\n")
	while #lines > 0 and vim.trim(lines[1]) == "" do
		table.remove(lines, 1)
	end
	local first = vim.trim(lines[1] or "")
	assert(first:match("^%-%-."), "a multipart body starts with --<boundary>")
	local delimiter, closing = first, first .. "--"

	local parts, part, closed = {}, nil, false
	for _, line in ipairs(lines) do
		local marker = line:gsub("%s+$", "")
		if marker == delimiter or marker == closing then
			if part then
				table.insert(parts, part)
			end
			if marker == closing then
				closed = true
				break
			end
			part = { headers = {}, content = {}, in_content = false }
		elseif part.in_content then
			table.insert(part.content, line)
		elseif line == "" then
			part.in_content = true
		else
			table.insert(part.headers, line)
		end
	end
	assert(closed, "the multipart body has no closing " .. closing)

	local sent, shown = {}, {}
	local function add(bytes, readable)
		table.insert(sent, bytes)
		table.insert(shown, readable or bytes)
	end
	for _, item in ipairs(parts) do
		add(expand(delimiter, context) .. "\r\n")
		for _, header in ipairs(item.headers) do
			add(expand(header, context) .. "\r\n")
		end
		add("\r\n")
		local path = #item.content == 1 and (item.content[1]:match("^<@?%s+(.-)%s*$"))
		if path then
			path = vim.fs.normalize(expand(path, context))
			if not (path:match("^/") or path:match("^%a:/")) then
				path = vim.fs.normalize(vim.fs.joinpath(directory, path))
			end
			local content = read(path)
			assert(content, "cannot read the file to upload: " .. path)
			add(content, "< " .. path)
		else
			add(expand(table.concat(item.content, "\r\n"), context))
		end
		add("\r\n")
	end
	add(closing .. "\r\n")
	return table.concat(sent), (table.concat(shown):gsub("\r", ""))
end

--- Teach rest.nvim's parser to send multipart bodies
function M.setup()
	local parser = require("rest-nvim.parser")
	if parser.multipart_added then
		return
	end
	parser.multipart_added = true
	local parse_body = parser.parse_body
	parser.parse_body = function(content_type, body_node, source, context)
		local kind = body_node:type()
		if not (kind == "multipart_form_data" or (content_type or ""):lower():match("^multipart/")) then
			return parse_body(content_type, body_node, source, context)
		end
		local directory = type(source) == "number" and vim.fs.dirname(vim.api.nvim_buf_get_name(source)) or vim.uv.cwd()
		local ok, bytes, preview = pcall(M.build, vim.treesitter.get_node_text(body_node, source), context, directory)
		if not ok then
			vim.schedule(function()
				vim.notify((tostring(bytes):gsub("^.-:%d+: ", "")), vim.log.levels.ERROR, { title = "rest.nvim" })
			end)
			return nil
		end
		local path = vim.fn.tempname() -- removed with Neovim's temporary directory on exit
		local file = assert(io.open(path, "wb"))
		file:write(bytes)
		file:close()
		-- "external" without content is what rest.nvim sends with --data-binary @path
		return { __TYPE = "external", data = { path = path, preview = preview } }
	end
end

return M
