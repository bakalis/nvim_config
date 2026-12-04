-- From a decompiled class (a jdt:// buffer) to the dependency it comes from. The buffer gets a clickable bar with the
-- artifact's coordinates; clicking it (or <leader>Ja) opens the pom.xml that declares it. A transitive dependency is
-- looked up with `mvn dependency:tree`, and the jump goes to the direct dependency that brings it in.
local platform = require("core.platform")

local M = {}

local function decode(uri)
	local text = uri:gsub("%%(%x%x)", function(hex)
		return string.char(tonumber(hex, 16))
	end)
	-- jdtls escapes the slashes inside the handle: \/
	return (text:gsub("\\", ""))
end

--- groupId, artifactId and version of the jar a jdt:// buffer was read from. nil for the JDK's own classes and for jars
--- that did not come from a Maven repository.
function M.coordinates(uri)
	local text = decode(uri)
	local function attribute(name)
		return text:match("=/maven%." .. name .. "=/([^=]+)=/")
	end
	local group, artifact, version = attribute("groupId"), attribute("artifactId"), attribute("version")
	if group and artifact then
		return { group = group, artifact = artifact, version = version }
	end
	-- no attributes: read them from the path, <repository>/<group dirs>/<artifact>/<version>/<file>.jar
	local path = text:match("/repository/([^?=<]-)/[^/?=<]+%.jar")
	if path then
		group, artifact, version = path:match("^(.+)/([^/]+)/([^/]+)$")
		if group then
			return { group = group:gsub("/", "."), artifact = artifact, version = version }
		end
	end
end

--- Line numbers of the <dependency> blocks of a pom that name this artifact
local function declarations(pom, group, artifact)
	local found = {}
	if vim.fn.filereadable(pom) == 0 then
		return found
	end
	-- blank out comments, keeping the line breaks so that line numbers stay right
	local text = table.concat(vim.fn.readfile(pom), "\n"):gsub("<!%-%-.-%-%->", function(comment)
		return (comment:gsub("[^\n]", " "))
	end)
	for start, block in text:gmatch("()<dependency>(.-)</dependency>") do
		block = block:gsub("<exclusions>.-</exclusions>", function(exclusions)
			return (exclusions:gsub("[^\n]", " "))
		end)
		local group_value = block:match("<groupId>%s*(.-)%s*</groupId>")
		local at = block:find("<artifactId>%s*" .. vim.pesc(artifact) .. "%s*</artifactId>")
		-- a ${property} as groupId (usually ${project.groupId}) is accepted
		if at and group_value and (group_value == group or group_value:find("${", 1, true)) then
			local before = text:sub(1, start - 1) .. "<dependency>" .. block:sub(1, at - 1)
			table.insert(found, { file = pom, line = select(2, before:gsub("\n", "")) + 1 })
		end
	end
	return found
end

local function poms(root)
	return vim.fs.find(function(name, path)
		return name == "pom.xml" and not path:find("/target/", 1, true)
	end, { path = root, type = "file", limit = 200 })
end

local function open(location)
	vim.cmd("normal! m'") -- <C-o> comes back
	vim.cmd.edit(vim.fn.fnameescape(location.file))
	vim.api.nvim_win_set_cursor(0, { location.line, 0 })
	vim.cmd("normal! ^zz")
end

local function pick(items, prompt, format, callback)
	if #items == 1 then
		callback(items[1])
		return
	end
	vim.ui.select(items, { prompt = prompt, format_item = format }, function(item)
		if item then
			callback(item)
		end
	end)
end

local function find_declarations(files, group, artifact)
	local found = {}
	for _, pom in ipairs(files) do
		vim.list_extend(found, declarations(pom, group, artifact))
	end
	return found
end

local function jump(root, found)
	pick(found, "Declared in", function(item)
		return (vim.fs.relpath(root, item.file) or item.file) .. ":" .. item.line
	end, open)
end

--- The paths to the artifact in `mvn dependency:tree -Dincludes=...` output: one per module and way of getting there
function M.parse_tree(output)
	local paths, stack = {}, {}
	local function flush()
		-- the last entry of a branch is the artifact itself: keep it when it is deeper than the module
		if #stack > 1 then
			table.insert(paths, vim.list_slice(stack))
		end
	end
	local depth_before = 0
	for line in output:gmatch("[^\r\n]+") do
		local indent, coordinates = line:match("^%[INFO%] ([|+\\%- ]*)([%w_.%-]+:[%w_.%-]+:[%w_.%-]+:[^%s]+)")
		if coordinates then
			local depth = #indent / 3
			if depth <= depth_before then
				flush()
			end
			while #stack > depth do
				table.remove(stack)
			end
			local group, artifact = coordinates:match("^([^:]+):([^:]+)")
			table.insert(stack, { group = group, artifact = artifact })
			depth_before = depth
		elseif #stack > 0 then
			flush()
			stack, depth_before = {}, 0
		end
	end
	flush()
	return paths
end

local function find_transitive(root, target)
	local name = target.group .. ":" .. target.artifact
	vim.notify(name .. " is not declared in a pom.xml, running mvn dependency:tree…")
	require("lang.jdk").apply(root)
	local command = {
		platform.maven_executable(root),
		"-B",
		"-Dstyle.color=never",
		"dependency:tree",
		"-Dincludes=" .. name,
	}
	vim.system(command, { cwd = root, text = true }, vim.schedule_wrap(function(result)
		local paths = M.parse_tree(result.stdout or "")
		if #paths == 0 then
			if result.code ~= 0 then
				local errors = vim.tbl_filter(function(line)
					return vim.startswith(line, "[ERROR]")
				end, vim.split(result.stdout or "", "\n"))
				vim.notify("mvn dependency:tree failed\n" .. table.concat(errors, "\n", 1, math.min(#errors, 5)), vim.log.levels.ERROR)
			else
				vim.notify(name .. " is not in the dependency tree", vim.log.levels.WARN)
			end
			return
		end
		pick(paths, name .. " comes in through", function(path)
			local names = vim.tbl_map(function(node)
				return node.artifact
			end, path)
			return table.concat(names, " → ")
		end, function(path)
			local direct = path[2]
			local found = find_declarations(poms(root), direct.group, direct.artifact)
			if #found == 0 then
				vim.notify(direct.group .. ":" .. direct.artifact .. " is inherited from a parent pom outside the project", vim.log.levels.WARN)
				return
			end
			jump(root, found)
		end)
	end))
end

--- Open the declaration of the dependency the current decompiled class belongs to
function M.goto_declaration()
	local uri = vim.api.nvim_buf_get_name(0)
	if not vim.startswith(uri, "jdt://") then
		vim.notify("Not a class from a dependency", vim.log.levels.WARN)
		return
	end
	local target = M.coordinates(uri)
	if not target then
		vim.notify("No Maven coordinates for this class (a JDK class, or a jar from outside the repository)", vim.log.levels.WARN)
		return
	end
	local client = vim.lsp.get_clients({ name = "jdtls", bufnr = 0 })[1] or vim.lsp.get_clients({ name = "jdtls" })[1]
	local root = client and client.config.root_dir
	if not root then
		vim.notify("jdtls is not running", vim.log.levels.WARN)
		return
	end
	local files = poms(root)
	if #files == 0 then
		vim.notify("No pom.xml under " .. root, vim.log.levels.WARN)
		return
	end
	local found = find_declarations(files, target.group, target.artifact)
	if #found > 0 then
		jump(root, found)
	else
		find_transitive(root, target)
	end
end

local function decorate(buf)
	-- <leader>E reveals the class in the library tree, as it reveals a project file in the file tree
	vim.keymap.set("n", "<leader>E", function()
		require("lang.libraries").open()
	end, { buffer = buf, desc = "Java: Reveal class in External Libraries" })
	local target = M.coordinates(vim.api.nvim_buf_get_name(buf))
	if not target then
		return
	end
	vim.keymap.set("n", "<leader>Ja", M.goto_declaration, { buffer = buf, desc = "Java: Goto Dependency in pom.xml" })
	local label = table.concat({ target.group, target.artifact, target.version }, ":"):gsub("%%", "%%%%")
	for _, win in ipairs(vim.fn.win_findbuf(buf)) do
		-- [0]: only while this window shows this buffer
		vim.wo[win][0].winbar = "%@v:lua.JavaGotoDependency@  " .. label .. "   [go to pom.xml] %X"
	end
end

function M.setup()
	-- a click in the winbar calls this with the clicked window not necessarily current
	_G.JavaGotoDependency = function()
		local win = vim.fn.getmousepos().winid
		vim.schedule(function()
			if win ~= 0 and vim.api.nvim_win_is_valid(win) then
				vim.api.nvim_set_current_win(win)
			end
			M.goto_declaration()
		end)
	end
	vim.api.nvim_create_autocmd("BufWinEnter", {
		group = vim.api.nvim_create_augroup("java-dependency", { clear = true }),
		pattern = "jdt://*",
		callback = function(args)
			decorate(args.buf)
		end,
	})
end

return M
