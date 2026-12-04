-- IntelliJ's "External Libraries": a tree of the project's dependency jars, their packages and classes. <leader>E in a
-- decompiled class opens it with the cursor on that class, <leader>JL opens it from anywhere in a Java project.
local platform = require("core.platform")
local dependency = require("lang.dependency")

local M = {}

local state -- { split, tree } while the panel exists

--- jar path, Eclipse project name, package and class of a jdt:// buffer. nil for the JDK's classes.
local function parse(uri)
	local text = uri:gsub("%%(%x%x)", function(hex)
		return string.char(tonumber(hex, 16))
	end)
	local project, jar = text:match("%?=([^/]+)/(.-%.jar)")
	local package, class = text:match("<([^<(]*)%(([^()]-)%.class")
	if jar and package then
		return { jar = (jar:gsub("\\", "")), project = project, package = package, class = (class:gsub("%$.*", "")) }
	end
end

local function escape(text)
	return (text:gsub("[^%w%._%-/=]", function(char)
		return string.format("%%%02X", char:byte())
	end))
end

--- The jdt:// URI jdtls understands for a class of a jar on a project's classpath
local function class_uri(project, jar, package, class)
	local handle = "=" .. project .. "/" .. jar:gsub("\\", "/"):gsub("/", "\\/") .. "<" .. package .. "(" .. class .. ".class"
	return string.format("jdt://contents/%s/%s/%s.class?%s", escape(vim.fs.basename(jar)), package, escape(class), escape(handle))
end

--- Eclipse names a Maven project after its artifactId
local function project_name(dir)
	local pom = platform.join(dir, "pom.xml")
	if vim.fn.filereadable(pom) == 1 then
		local text = table.concat(vim.fn.readfile(pom), "\n"):gsub("<!%-%-.-%-%->", ""):gsub("<parent>.-</parent>", "")
		local artifact = text:match("<artifactId>%s*(.-)%s*</artifactId>")
		if artifact then
			return artifact
		end
	end
	return vim.fs.basename(dir)
end

--- All dependency jars of all projects jdtls has imported: { path, project }, sorted by name
local function collect_jars(client, callback)
	local function request(command, arguments, handler)
		client:request("workspace/executeCommand", { command = command, arguments = arguments }, function(err, result)
			handler(not err and result or nil)
		end)
	end
	request("java.project.getAll", {}, function(projects)
		projects = projects or {}
		local jars, seen, waiting = {}, {}, #projects
		local function done()
			table.sort(jars, function(a, b)
				return vim.fs.basename(a.path):lower() < vim.fs.basename(b.path):lower()
			end)
			callback(jars)
		end
		if waiting == 0 then
			return done()
		end
		for _, uri in ipairs(projects) do
			request("java.project.getClasspaths", { uri, vim.json.encode({ scope = "test" }) }, function(result)
				local name = project_name(vim.uri_to_fname(uri))
				for _, key in ipairs({ "classpaths", "modulepaths" }) do
					for _, path in ipairs(result and result[key] or {}) do
						if path:match("%.jar$") and not seen[path] then
							seen[path] = true
							table.insert(jars, { path = path, project = name })
						end
					end
				end
				waiting = waiting - 1
				if waiting == 0 then
					done()
				end
			end)
		end
	end)
end

--- The packages of a jar as nested folders, with chains of single folders joined (org.junit) like IntelliJ does
local function package_nodes(jar)
	local command = platform.is_windows and { "tar", "-tf", jar.path } or { "unzip", "-Z1", jar.path }
	local result = platform.system(command)
	if result.code ~= 0 then
		vim.notify("Could not read " .. jar.path, vim.log.levels.ERROR)
		return {}
	end
	local top = { folders = {}, classes = {} }
	for entry in result.stdout:gmatch("[^\r\n]+") do
		local path = entry:match("^(.*)%.class$")
		-- inner classes are part of their outer class's source
		if path and not path:find("$", 1, true) and not path:find("^META%-INF/") and not path:find("%-info$") then
			local parts = vim.split(path, "/", { plain = true })
			local folder = top
			for i = 1, #parts - 1 do
				folder.folders[parts[i]] = folder.folders[parts[i]] or { folders = {}, classes = {} }
				folder = folder.folders[parts[i]]
			end
			table.insert(folder.classes, parts[#parts])
		end
	end

	local NuiTree = require("nui.tree")
	local function build(folder, package)
		local nodes = {}
		local names = vim.tbl_keys(folder.folders)
		table.sort(names)
		for _, name in ipairs(names) do
			local child, label = folder.folders[name], name
			local full = package == "" and name or (package .. "." .. name)
			while #child.classes == 0 and vim.tbl_count(child.folders) == 1 do
				local only, next_child = next(child.folders)
				label, full, child = label .. "." .. only, full .. "." .. only, next_child
			end
			table.insert(nodes, NuiTree.Node({ id = jar.path .. "|" .. full, text = label, kind = "package" }, build(child, full)))
		end
		table.sort(folder.classes)
		for _, class in ipairs(folder.classes) do
			table.insert(nodes, NuiTree.Node({
				id = jar.path .. "|" .. package .. "|" .. class,
				text = class,
				kind = "class",
				jar = jar,
				package = package,
			}))
		end
		return nodes
	end
	return build(top, "")
end

local function load(node)
	if node.kind == "jar" and not node.loaded then
		state.tree:set_nodes(package_nodes(node.jar), node:get_id())
		node.loaded = true
	end
end

local function editor_window()
	local previous = vim.fn.win_getid(vim.fn.winnr("#"))
	local candidates = vim.list_extend({ previous }, vim.api.nvim_tabpage_list_wins(0))
	for _, win in ipairs(candidates) do
		if vim.api.nvim_win_is_valid(win) and win ~= state.split.winid then
			local buf = vim.api.nvim_win_get_buf(win)
			if vim.bo[buf].buftype == "" or vim.startswith(vim.api.nvim_buf_get_name(buf), "jdt://") then
				return win
			end
		end
	end
end

local function open_class(node)
	local uri = class_uri(node.jar.project, node.jar.path, node.package, node.text)
	-- a class already opened with gd has a longer URI: reuse its buffer
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		local name = vim.api.nvim_buf_get_name(buf)
		local info = vim.startswith(name, "jdt://") and vim.api.nvim_buf_is_loaded(buf) and parse(name)
		if info and info.jar == node.jar.path and info.package == node.package and info.class == node.text then
			uri = name
		end
	end
	local win = editor_window()
	if win then
		vim.api.nvim_set_current_win(win)
	else
		vim.cmd("rightbelow vsplit")
	end
	vim.cmd.edit(vim.fn.fnameescape(uri))
end

local function activate()
	local node = state.tree:get_node()
	if not node then
		return
	end
	if node.kind == "class" then
		return open_class(node)
	end
	load(node)
	if node:is_expanded() then
		node:collapse()
	else
		node:expand()
	end
	state.tree:render()
end

local function close()
	if state then
		state.split:unmount()
		state = nil
	end
end

local function create()
	local NuiSplit = require("nui.split")
	local NuiTree = require("nui.tree")
	local NuiLine = require("nui.line")
	pcall(vim.cmd, "Neotree close")
	local split = NuiSplit({
		relative = "editor",
		position = "left",
		size = 50,
		buf_options = { filetype = "java-libraries" },
		win_options = { number = false, relativenumber = false, wrap = false, cursorline = true, signcolumn = "no", winbar = " External Libraries" },
	})
	split:mount()
	local tree = NuiTree({
		bufnr = split.bufnr,
		prepare_node = function(node)
			local line = NuiLine()
			line:append(string.rep("  ", node:get_depth() - 1))
			if node.kind == "class" then
				line:append("  󰬷 ", "Type")
			else
				line:append(node:is_expanded() and " " or " ", "Comment")
				line:append(node.kind == "jar" and " " or " ", "Directory")
			end
			line:append(node.text)
			return line
		end,
	})
	state = { split = split, tree = tree }
	local options = { buffer = split.bufnr, nowait = true }
	for _, key in ipairs({ "<CR>", "l", "<2-LeftMouse>" }) do
		vim.keymap.set("n", key, activate, options)
	end
	vim.keymap.set("n", "h", function()
		local node = tree:get_node()
		if not node then
			return
		end
		if not node:is_expanded() then
			node = node:get_parent_id() and tree:get_node(node:get_parent_id()) or node
		end
		node:collapse()
		tree:render()
		local _, line = tree:get_node(node:get_id())
		if line then
			vim.api.nvim_win_set_cursor(0, { line, 0 })
		end
	end, options)
	vim.keymap.set("n", "q", close, options)
	vim.api.nvim_create_autocmd("BufWipeout", {
		buffer = split.bufnr,
		once = true,
		callback = function()
			if state and state.split == split then
				state = nil
			end
		end,
	})
end

--- Expand down to a class of a jar and put the cursor on it
local function reveal(info)
	local tree = state.tree
	-- nui stores a node's id with a "-" in front of the one it was created with
	local jar_id = "-" .. info.jar
	local jar = tree:get_node(jar_id)
	if not jar then
		vim.notify("Not in the project's libraries: " .. info.jar, vim.log.levels.WARN)
		return
	end
	load(jar)
	local target = "-" .. info.jar .. "|" .. info.package .. "|" .. info.class
	local node = tree:get_node(target)
	local current = node
	while current and current:get_parent_id() do
		current = tree:get_node(current:get_parent_id())
		current:expand()
	end
	jar:expand()
	tree:render()
	local _, line = tree:get_node(node and target or jar_id)
	if line and vim.api.nvim_win_is_valid(state.split.winid) then
		vim.api.nvim_set_current_win(state.split.winid)
		vim.api.nvim_win_set_cursor(state.split.winid, { line, 0 })
		vim.cmd("normal! zz")
	end
end

function M.open()
	local name = vim.api.nvim_buf_get_name(0)
	local info = vim.startswith(name, "jdt://") and parse(name) or nil
	local client = vim.lsp.get_clients({ name = "jdtls" })[1]
	if not client then
		vim.notify("jdtls is not running: open a Java file of the project first", vim.log.levels.WARN)
		return
	end
	collect_jars(client, vim.schedule_wrap(function(jars)
		close()
		create()
		local NuiTree = require("nui.tree")
		local nodes = {}
		for _, jar in ipairs(jars) do
			local coordinates = dependency.coordinates("jdt://x?" .. jar.path)
			local label = coordinates and table.concat({ coordinates.group, coordinates.artifact, coordinates.version }, ":")
			table.insert(nodes, NuiTree.Node({ id = jar.path, text = label or vim.fs.basename(jar.path), kind = "jar", jar = jar }, {}))
		end
		state.tree:set_nodes(nodes)
		state.tree:render()
		if info then
			reveal(info)
		end
	end))
end

return M
