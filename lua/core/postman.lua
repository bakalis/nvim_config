-- :PostmanImport {collection.json | environment.json | directory} [output directory]
-- Turns Postman exports into files for rest.nvim: one .http file per Postman folder (directories mirror the folders)
-- and one .env file per environment. Existing files are kept unless the command is given with "!". What could not be
-- converted is listed in the quickfix list.
--
-- A collection is treated as untrusted: nothing from it may become something rest.nvim acts on, other than requests
-- and JavaScript (which runs sandboxed). In a .http file a stray line can run unrestricted Lua (# @lang=lua) or read
-- and write local files (< path, >> path).
local M = {}

-- ---------------------------------------------------------------------------------------------------------------------
-- Small helpers
-- ---------------------------------------------------------------------------------------------------------------------

--- Anything that ends up on a single line of a .http file
local function one_line(value)
	return vim.trim((tostring(value or ""):gsub("[%c]+", " ")))
end

local function file_name(name)
	local clean = one_line(name):gsub('[/\\:*?"<>|]', "-"):gsub("^[%.%s]+", ""):gsub("[%.%s]+$", ""):sub(1, 80)
	return clean ~= "" and clean or "unnamed"
end

--- A name not used yet (ignoring case, macOS and Windows do)
local function unique(used, name)
	local candidate, n = name, 1
	while used[candidate:lower()] do
		n = n + 1
		candidate = name .. "-" .. n
	end
	used[candidate:lower()] = true
	return candidate
end

-- Postman's generated values that rest.nvim has under another or the same name
local dynamic = { guid = "uuid", randomUUID = "uuid", timestamp = "timestamp", randomInt = "randomInt" }

local function variables(text, warn)
	return (tostring(text or ""):gsub("{{%s*%$([%w_]+)%s*}}", function(name)
		if dynamic[name] then
			return "{{$" .. dynamic[name] .. "}}"
		end
		warn("{{$" .. name .. "}} has no equivalent in rest.nvim")
		return "{{$" .. name .. "}}"
	end))
end

--- Percent-encode, leaving {{variables}} alone
local function encode(text, keep)
	local parts, position = {}, 1
	local function plain(piece)
		return (piece:gsub("[^%w%-%._~" .. keep .. "]", function(char)
			return string.format("%%%02X", char:byte())
		end))
	end
	for start, variable, finish in text:gmatch("()({{.-}})()") do
		table.insert(parts, plain(text:sub(position, start - 1)))
		table.insert(parts, variable)
		position = finish
	end
	table.insert(parts, plain(text:sub(position)))
	return table.concat(parts)
end

--- Is there a line that rest.nvim would read as more than body text?
local function has_directive(text)
	for line in (text .. "\n"):gmatch("([^\n]*)\n") do
		line = vim.trim(line)
		if
			line:match("^###")
			or line:match("^#%s*@")
			or line:match("^//%s*@")
			or line:match("^@[^%s=]+%s*=")
			or line:match("^[<>]%s*{%%")
			or line:match("^<@")
			or line:match("^<%s")
			or line:match("^>>")
			or line:match("^>%s+%S")
		then
			return true
		end
	end
	return false
end

local function commented(title, text)
	local lines = { "# TODO " .. title }
	for line in (text:gsub("\r", "") .. "\n"):gmatch("([^\n]*)\n") do
		table.insert(lines, "#   | " .. line)
	end
	return lines
end

-- ---------------------------------------------------------------------------------------------------------------------
-- Scripts: only whole scripts made of recognised calls are converted, anything else is kept as a comment
-- ---------------------------------------------------------------------------------------------------------------------

local scopes = { "environment", "collectionVariables", "globals", "variables" }

--- Returns the converted script and the names of the variables it saves, or nil
local function convert_script(source, phase)
	local code, saved = source:gsub("\r", ""), {}
	local setter = phase == "test" and "client.global.set(" or "request.variables.set("
	local function replace(pattern, replacement)
		code = code:gsub(pattern, replacement)
	end
	for _, scope in ipairs(scopes) do
		for name in code:gmatch("pm%." .. scope .. "%.set%(%s*[\"']([^\"']+)[\"']") do
			table.insert(saved, name)
		end
		replace("pm%." .. scope .. "%.set%(", setter)
		replace("pm%." .. scope .. "%.get%(", "request.variables.get(")
	end
	for name in code:gmatch("postman%.set%a-Variable%(%s*[\"']([^\"']+)[\"']") do
		table.insert(saved, name)
	end
	replace("postman%.setEnvironmentVariable%(", setter)
	replace("postman%.setGlobalVariable%(", setter)
	if phase == "test" then
		replace("pm%.response%.to%.have%.status%((%d+)%)", "client.assert(response.status === %1, \"expected status %1\")")
		replace("pm%.response%.json%(%)", "response.body")
		replace("JSON%.parse%(responseBody%)", "response.body")
		replace("pm%.response%.code", "response.status")
		replace("pm%.test%(", "client.test(")
	end
	local leftover = code:match("%f[%w_]pm%.")
		or code:match("%f[%w_]postman%.")
		or code:match("%f[%w_]tests%[")
		or code:match("%f[%w_]responseBody%f[^%w_]")
		or code:match("%f[%w_]require%(")
		or code:find("%}", 1, true)
	if leftover then
		return nil, saved
	end
	return code, saved
end

--- The scripts of one kind that apply to a request (collection, folders, request) as one block
local function script_block(scripts, phase, context)
	local converted, comments = {}, {}
	for _, source in ipairs(scripts) do
		local code, saved = convert_script(source, phase)
		if code then
			table.insert(converted, code)
			for _, name in ipairs(saved) do
				context.script_variables[name] = true
			end
		else
			context.warn((phase == "test" and "test" or "pre-request") .. " script needs converting by hand")
			vim.list_extend(comments, commented((phase == "test" and "test" or "pre-request") .. " script:", source))
		end
	end
	local lines = {}
	if #converted > 0 then
		table.insert(lines, phase == "test" and "> {%" or "< {%")
		for _, code in ipairs(converted) do
			-- braces keep the `const` names of different scripts apart
			local text = #converted > 1 and ("{\n" .. code .. "\n}") or code
			vim.list_extend(lines, vim.split(text, "\n"))
		end
		table.insert(lines, "%}")
	end
	return lines, comments
end

-- ---------------------------------------------------------------------------------------------------------------------
-- One request
-- ---------------------------------------------------------------------------------------------------------------------

--- Postman stores auth settings as a list of {key, value}
local function auth_values(auth)
	local values, settings = {}, auth[auth.type]
	if vim.islist(settings or {}) then
		for _, item in ipairs(settings or {}) do
			values[item.key] = item.value
		end
	else
		values = settings
	end
	return values
end

-- the script sandbox has no btoa()
local base64_script = [[
const basic = (text) => {
  const bytes = unescape(encodeURIComponent(text));
  const abc = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  let out = "";
  for (let i = 0; i < bytes.length; i += 3) {
    const n = (bytes.charCodeAt(i) << 16) | ((bytes.charCodeAt(i + 1) || 0) << 8) | (bytes.charCodeAt(i + 2) || 0);
    out += abc[n >> 18] + abc[(n >> 12) & 63];
    out += i + 1 < bytes.length ? abc[(n >> 6) & 63] : "=";
    out += i + 2 < bytes.length ? abc[n & 63] : "=";
  }
  return out;
};]]

--- Applies the auth to headers and query. Returns pre-request script lines when one is needed, and comments.
local function apply_auth(auth, headers, query, warn)
	if not auth or not auth.type or auth.type == "noauth" then
		return {}, {}
	end
	local values = auth_values(auth) or {}
	local function value(key)
		return one_line(variables(values[key], warn))
	end
	if auth.type == "bearer" then
		table.insert(headers, { "Authorization", "Bearer " .. value("token") })
	elseif auth.type == "apikey" then
		if values["in"] == "query" then
			table.insert(query, { key = value("key"), value = value("value") })
		else
			table.insert(headers, { value("key"), value("value") })
		end
	elseif auth.type == "basic" then
		local user, password = value("username"), value("password")
		if not (user .. password):find("{{", 1, true) then
			warn("a literal username/password is stored (base64) in the .http file")
			table.insert(headers, { "Authorization", "Basic " .. vim.base64.encode(user .. ":" .. password) })
		else
			table.insert(headers, { "Authorization", "Basic {{basicAuth}}" })
			local function expression(text)
				local json = vim.json.encode(text):gsub("%%}", "%%\\u007d")
				return json .. ".replace(/{{(.*?)}}/g, (_, name) => request.variables.get(name.trim()) ?? \"\")"
			end
			local lines = vim.split(base64_script, "\n")
			table.insert(lines, "request.variables.set(\"basicAuth\", basic(" .. expression(user) .. " + \":\" + " .. expression(password) .. "));")
			return lines, {}
		end
	else
		warn("auth type '" .. one_line(auth.type) .. "' is not converted")
		return {}, { "# TODO auth type " .. one_line(auth.type) .. " is not converted" }
	end
	return {}, {}
end

local function build_url(url, query, warn)
	local raw, extra, path_variables = url, nil, {}
	if type(url) == "table" then
		raw, extra, path_variables = url.raw or "", url.query, url.variable or {}
		if raw == "" then
			local host = type(url.host) == "table" and table.concat(url.host, ".") or url.host or ""
			local path = type(url.path) == "table" and table.concat(url.path, "/") or url.path or ""
			raw = (url.protocol and (url.protocol .. "://") or "") .. host .. "/" .. path
		end
	end
	raw = one_line(variables(raw, warn))
	local base = raw:match("^([^?#]*)") or raw
	local pairs_list = {}
	if extra then
		for _, item in ipairs(extra) do
			if not item.disabled then
				table.insert(pairs_list, item)
			end
		end
	else
		for part in (raw:match("%?([^#]*)") or ""):gmatch("[^&]+") do
			local key, value = part:match("^([^=]*)=?(.*)$")
			table.insert(pairs_list, { key = key, value = value })
		end
	end
	vim.list_extend(pairs_list, query)
	-- :id in the path
	for _, item in ipairs(path_variables) do
		local value = item.value and item.value ~= "" and one_line(variables(item.value, warn)) or ("{{" .. item.key .. "}}")
		base = base:gsub("/:" .. vim.pesc(item.key) .. "%f[^%w_%-]", function()
			return "/" .. value
		end)
	end
	base = base:gsub(" ", "%%20")
	local encoded = {}
	for _, item in ipairs(pairs_list) do
		local function part(text)
			-- already encoded sequences stay as they are
			return encode(one_line(variables(text == vim.NIL and "" or text, warn)), "%%:/,@!$'()*;+")
		end
		table.insert(encoded, part(item.key) .. (item.value ~= nil and item.value ~= vim.NIL and ("=" .. part(item.value)) or ""))
	end
	return base .. (#encoded > 0 and ("?" .. table.concat(encoded, "&")) or "")
end

local BOUNDARY = "PostmanBoundary"
local FILE_PLACEHOLDER = "./CHOOSE_FILE"

--- Postman form-data as a multipart body (sent by rest-nvim/multipart.lua, and by IntelliJ). Which file gets uploaded
--- is never taken from the collection: you replace the placeholder yourself.
local function build_multipart(fields, headers, warn)
	local lines, comments = {}, {}
	local function quoted(text)
		return (one_line(variables(text, warn)):gsub('"', "%%22"))
	end
	for _, field in ipairs(fields) do
		if not field.disabled then
			local disposition = 'Content-Disposition: form-data; name="' .. quoted(field.key) .. '"'
			local content_type = field.contentType and ("Content-Type: " .. one_line(field.contentType))
			local sources = field.type == "file" and (type(field.src) == "table" and field.src or { field.src or "" })
			local values = {}
			if sources then
				for _, source in ipairs(sources) do
					local name = vim.fs.basename((one_line(source):gsub("\\", "/")))
					table.insert(values, { disposition .. '; filename="' .. quoted(name ~= "" and name or "file") .. '"', FILE_PLACEHOLDER })
					warn("replace " .. FILE_PLACEHOLDER .. " with the file to upload")
					table.insert(comments, "# TODO replace " .. FILE_PLACEHOLDER .. " with the file to upload (Postman had: " .. one_line(source) .. ")")
				end
			else
				local value = variables(field.value, warn):gsub("\r", "")
				if has_directive(value) or value:find("--" .. BOUNDARY, 1, true) then
					warn("form field '" .. one_line(field.key) .. "' has lines rest.nvim would act on, it was left out")
					vim.list_extend(comments, commented("form field " .. one_line(field.key) .. ", left out:", value))
				else
					table.insert(values, { disposition, value })
				end
			end
			for _, value in ipairs(values) do
				vim.list_extend(lines, { "--" .. BOUNDARY, value[1] })
				if content_type then
					table.insert(lines, content_type)
				end
				table.insert(lines, "")
				if value[2] == FILE_PLACEHOLDER then
					table.insert(lines, "< " .. FILE_PLACEHOLDER)
				else
					vim.list_extend(lines, vim.split(value[2], "\n"))
				end
			end
		end
	end
	if #lines == 0 then
		return {}, comments
	end
	table.insert(lines, "--" .. BOUNDARY .. "--")
	-- Postman's own header, if any, has no boundary
	for i = #headers, 1, -1 do
		if headers[i][1]:lower() == "content-type" then
			table.remove(headers, i)
		end
	end
	table.insert(headers, { "Content-Type", "multipart/form-data; boundary=" .. BOUNDARY })
	return lines, comments
end

--- Returns the body lines and comment lines, may add a Content-Type header
local function build_body(body, headers, warn)
	if not body or body.disabled or not body.mode then
		return {}, {}
	end
	local function content_type(default)
		for _, header in ipairs(headers) do
			if header[1]:lower() == "content-type" then
				return header[2]:lower()
			end
		end
		if default then
			table.insert(headers, { "Content-Type", default })
		end
		return default or ""
	end
	local text
	if body.mode == "raw" then
		text = variables(body.raw, warn):gsub("\r", "")
		if vim.trim(text) == "" then
			return {}, {}
		end
		local language = vim.tbl_get(body, "options", "raw", "language")
		local type_ = content_type(language == "json" and "application/json" or language == "xml" and "application/xml" or nil)
		if text:find("{{", 1, true) and not type_:find("json") and not type_:find("xml") then
			warn("rest.nvim does not fill in {{variables}} in plain text bodies")
		end
	elseif body.mode == "urlencoded" then
		local fields = {}
		for _, item in ipairs(body.urlencoded or {}) do
			if not item.disabled then
				local key, value = encode(variables(item.key, warn), ""), encode(variables(item.value, warn), "")
				table.insert(fields, key .. "=" .. value)
			end
		end
		content_type("application/x-www-form-urlencoded")
		text = table.concat(fields, "&")
	elseif body.mode == "graphql" then
		local graphql = body.graphql or {}
		local request = { query = variables(graphql.query, warn) }
		if graphql.variables and vim.trim(graphql.variables) ~= "" then
			local ok, decoded = pcall(vim.json.decode, graphql.variables)
			if ok then
				request.variables = decoded
			else
				warn("GraphQL variables are not valid JSON and were left out")
			end
		end
		content_type("application/json")
		text = vim.json.encode(request)
	elseif body.mode == "formdata" then
		return build_multipart(body.formdata or {}, headers, warn)
	else
		-- file: a path from a collection must not be read without you seeing it
		warn("body of type '" .. one_line(body.mode) .. "' is not converted")
		return {}, commented("body of type " .. one_line(body.mode) .. ":", vim.json.encode(body[body.mode] or {}))
	end
	if has_directive(text) then
		warn("the body has lines rest.nvim would act on, it was left out")
		return {}, commented("body, left out because rest.nvim would act on some of its lines:", text)
	end
	return vim.split(text, "\n"), {}
end

local function build_request(item, inherited, context)
	local request = type(item.request) == "string" and { url = item.request } or item.request
	local warn = context.warn
	local headers, query = {}, {}
	for _, header in ipairs(type(request.header) == "table" and request.header or {}) do
		if not header.disabled then
			local name = one_line(header.key):gsub("[%s:]", "")
			if name ~= "" then
				table.insert(headers, { name, one_line(variables(header.value, warn)) })
			end
		end
	end
	local auth_script, auth_comments = apply_auth(request.auth or inherited.auth, headers, query, warn)
	local url = build_url(request.url, query, warn)
	local body, body_comments = build_body(request.body, headers, warn)
	local pre, pre_comments = script_block(inherited.prerequest, "prerequest", context)
	local post, post_comments = script_block(inherited.test, "test", context)

	local lines = { "### " .. one_line(item.name) }
	for _, comments in ipairs({ auth_comments, pre_comments, post_comments, body_comments }) do
		-- all comments go before the request line: after it they would be part of the body
		vim.list_extend(lines, comments)
	end
	if #auth_script > 0 then
		-- one pre-request block: the auth runs after the collection's own scripts
		if #pre > 0 then
			table.remove(pre) -- "%}"
		else
			pre = { "< {%" }
		end
		table.insert(pre, "{")
		vim.list_extend(pre, auth_script)
		vim.list_extend(pre, { "}", "%}" })
	end
	vim.list_extend(lines, pre)
	local method = one_line(request.method):upper():match("^%u+$") or "GET"
	table.insert(lines, method .. " " .. url)
	for _, header in ipairs(headers) do
		table.insert(lines, header[1] .. ": " .. header[2])
	end
	if #body > 0 then
		table.insert(lines, "")
		vim.list_extend(lines, body)
	end
	if #post > 0 then
		table.insert(lines, "")
		vim.list_extend(lines, post)
	end
	table.insert(lines, "")
	return lines
end

-- ---------------------------------------------------------------------------------------------------------------------
-- Collections and environments
-- ---------------------------------------------------------------------------------------------------------------------

--- auth and scripts of a collection or folder, added to what is inherited from above
local function inherit(node, parent)
	local result = { auth = node.auth or parent.auth, prerequest = vim.list_slice(parent.prerequest), test = vim.list_slice(parent.test) }
	for _, event in ipairs(node.event or {}) do
		local exec = event.script and event.script.exec
		local source = type(exec) == "table" and table.concat(exec, "\n") or exec or ""
		if result[event.listen] and not event.disabled and vim.trim(source) ~= "" then
			table.insert(result[event.listen], source)
		end
	end
	return result
end

local function write(path, lines, state)
	if not state.overwrite and vim.uv.fs_stat(path) then
		table.insert(state.report, { filename = path, lnum = 1, text = "already exists, not overwritten (use :PostmanImport!)" })
		return false
	end
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile(lines, path)
	state.written = state.written + 1
	return true
end

local function import_folder(node, inherited, directory, name, state)
	local path = vim.fs.joinpath(directory, name .. ".http")
	local lines, warnings, folders = {}, {}, {}
	for _, item in ipairs(node.item or {}) do
		if item.item then
			table.insert(folders, item)
		elseif item.request then
			local line = #lines + 1
			local context = {
				script_variables = state.script_variables,
				warn = function(message)
					table.insert(warnings, { filename = path, lnum = line, text = one_line(item.name) .. ": " .. message })
				end,
			}
			-- the request's own scripts and auth come on top of the inherited ones
			vim.list_extend(lines, build_request(item, inherit(item, inherited), context))
		end
	end
	if #lines > 0 and write(path, lines, state) then
		vim.list_extend(state.report, warnings)
	end
	return folders
end

local function import_tree(node, inherited, directory, file, state)
	local folders = import_folder(node, inherited, directory, file, state)
	-- subfolders of a folder go in a directory named like its file; those of the collection next to _root.http
	local below = file == "_root" and directory or vim.fs.joinpath(directory, file)
	local used = { _root = true }
	for _, folder in ipairs(folders) do
		import_tree(folder, inherit(folder, inherited), below, unique(used, file_name(folder.name)), state)
	end
end

local function env_line(key, value)
	if key:find("[#=%s]") or value:find("[\r\n]") then
		return nil
	end
	if not value:find("[%s#]") and not value:find("^[\"']") then
		return key .. "=" .. value
	end
	for _, quote in ipairs({ '"', "'" }) do
		if not value:find(quote, 1, true) then
			return key .. "=" .. quote .. value .. quote
		end
	end
end

local function write_env(path, entries, state)
	local lines, order, values = {}, {}, {}
	for _, entry in ipairs(entries) do
		if not entry.disabled and entry.enabled ~= false and entry.key then
			local value = entry.value
			value = (value == nil or value == vim.NIL) and "" or type(value) == "table" and vim.json.encode(value) or tostring(value)
			if not values[entry.key] then
				table.insert(order, entry.key)
			end
			values[entry.key] = value -- later entries (the environment) win over the collection's
		end
	end
	local warnings = {}
	local function warn(message)
		table.insert(warnings, { filename = path, lnum = 1, text = message })
	end
	for _, key in ipairs(order) do
		local value = values[key]
		if state.script_variables[key] then
			-- a value in the env file would win over the one a script saves
			warn(key .. " is left out: a script sets it")
		elseif value ~= "" then
			local line = env_line(key, value)
			if line then
				table.insert(lines, line)
			else
				warn(one_line(key) .. " cannot be written to a .env file")
			end
		end
	end
	if write(path, lines, state) then
		vim.list_extend(state.report, warnings)
	end
end

local function read_json(path)
	local ok, data = pcall(function()
		return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"), { luanil = { object = true, array = true } })
	end)
	return ok and type(data) == "table" and data or nil
end

--- Import `source` (a file or a directory of exports) into `output`
function M.import(source, output, overwrite)
	local state = { overwrite = overwrite, report = {}, written = 0, script_variables = {} }
	local files = vim.fn.isdirectory(source) == 1 and vim.fn.globpath(source, "*.json", false, true) or { source }
	local collections, environments = {}, {}
	for _, file in ipairs(files) do
		local data = read_json(file)
		if data and data.item and data.info then
			table.insert(collections, data)
		elseif data and data.values and data.name then
			table.insert(environments, data)
		else
			table.insert(state.report, { filename = file, lnum = 1, text = "not a Postman collection (v2) or environment export" })
		end
	end

	-- collections first: their scripts decide which variables stay out of the env files
	local used = {}
	local collection_variables = {}
	for _, collection in ipairs(collections) do
		vim.list_extend(collection_variables, collection.variable or {})
		local name = unique(used, file_name(collection.info.name))
		import_tree(collection, inherit(collection, { prerequest = {}, test = {} }), vim.fs.joinpath(output, name), "_root", state)
	end

	local env_names = {}
	for _, environment in ipairs(environments) do
		local name = unique(env_names, file_name(environment.name))
		local entries = vim.list_extend(vim.list_slice(collection_variables), environment.values)
		write_env(vim.fs.joinpath(output, name .. ".env"), entries, state)
	end
	-- collection variables without an environment get a file of their own. They are not written into the .http files,
	-- where they would win over the environment (in Postman it is the other way round)
	if #environments == 0 and #collection_variables > 0 then
		write_env(vim.fs.joinpath(output, "collection.env"), collection_variables, state)
	end

	local ignore = vim.fs.joinpath(output, ".gitignore")
	if state.written > 0 and not vim.uv.fs_stat(ignore) then
		vim.fn.writefile({ "# may hold secrets", "*.env" }, ignore)
	end
	return state
end

function M.setup()
	-- leaves the command line open: type the path (Tab completes), optionally an output directory, and press Enter
	vim.keymap.set("n", "<leader>pmi", ":PostmanImport ", { desc = "[P]ost[m]an [I]mport" })
	vim.api.nvim_create_user_command("PostmanImport", function(command)
		local source = command.fargs[1] and vim.fn.fnamemodify(vim.fn.expand(command.fargs[1]), ":p")
		if not source or not vim.uv.fs_stat(source) then
			vim.notify("PostmanImport: no such file or directory", vim.log.levels.ERROR)
			return
		end
		local output = vim.fn.fnamemodify(vim.fn.expand(command.fargs[2] or "."), ":p"):gsub("/$", "")
		local state = M.import(source, output, command.bang)
		vim.fn.setqflist({}, " ", { title = "Postman import", items = state.report })
		vim.notify(("Postman import: %d file(s) written to %s, %d note(s)"):format(state.written, output, #state.report))
		if #state.report > 0 then
			vim.cmd.copen()
		end
	end, { nargs = "+", bang = true, complete = "file", desc = "Convert Postman exports to .http and .env files" })
end

return M
