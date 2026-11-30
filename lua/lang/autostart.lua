-- Starts jdtls as soon as Neovim is in a Java project, instead of waiting for the first Java file to be opened,
-- so the project is already imported and indexed when you get to the code.
--
-- A Java project is a folder (the current one or one above it) with a Maven or Gradle build file, or with a JDK set
-- for it (chosen with <leader>Jj, or declared in .sdkmanrc, .tool-versions, .java-version). jdtls only starts from a
-- Java buffer, so one source file of the project is loaded in the background (not shown, not in the bufferline);
-- from there the normal path runs (lang/java.lua). `vim.g.java_autostart = false` turns this off.
local platform = require("core.platform")

local M = {}

local markers = { "pom.xml", "build.gradle", "build.gradle.kts", "mvnw", "gradlew" }
local started = {} -- [root] = true, one attempt per project and session

local function project_dir()
	local cwd = vim.fn.getcwd()
	local marked = vim.fs.root(cwd, markers)
	if marked then
		return marked
	end
	return platform.project_jdk(cwd) and cwd or nil
end

local function running(root)
	for _, client in ipairs(vim.lsp.get_clients({ name = "jdtls" })) do
		if client.config.root_dir and platform.same_path(client.config.root_dir, root) then
			return true
		end
	end
	return false
end

-- Calls back with one Java source of the project, preferring main sources. Asynchronous, ripgrep skips what git
-- ignores (target/, build/).
local function find_source(dir, callback)
	local function pick(files)
		local chosen = files[1]
		for _, file in ipairs(files) do
			if file:find("src[/\\]main[/\\]java") then
				chosen = file
				break
			end
		end
		callback(chosen and vim.fs.normalize(vim.fs.joinpath(dir, chosen)) or nil)
	end
	if not platform.has("rg") then
		local found = vim.fs.find(function(name)
			return name:match("%.java$") ~= nil
		end, { path = dir, type = "file", limit = 1 })[1]
		return callback(found)
	end
	vim.system({ "rg", "--files", "--glob", "*.java" }, { cwd = dir, text = true }, function(result)
		vim.schedule(function()
			pick(vim.split(result.stdout or "", "\n", { trimempty = true }))
		end)
	end)
end

-- Opened for a commit message, a rebase or a diff: Neovim is a short-lived tool there, no server wanted
local function short_lived()
	if vim.wo.diff then
		return true
	end
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if vim.tbl_contains({ "gitcommit", "gitrebase" }, vim.bo[buf].filetype) then
			return true
		end
	end
	return false
end

local function load_in_background(file)
	local buf = vim.fn.bufadd(file)
	if vim.api.nvim_buf_is_loaded(buf) then
		return -- already open, jdtls is starting from it
	end
	-- no swap file while nobody looks at it (it could stop on a "swap file exists" question), on once it is shown
	vim.bo[buf].swapfile = false
	vim.api.nvim_create_autocmd("BufWinEnter", {
		buffer = buf,
		once = true,
		callback = function()
			vim.bo[buf].swapfile = vim.o.swapfile
		end,
	})
	vim.fn.bufload(buf) -- detects the filetype, ftplugin/java.lua starts jdtls
end

function M.start()
	-- not in headless Neovim (neotest runs its parsers in one)
	if vim.g.java_autostart == false or #vim.api.nvim_list_uis() == 0 or short_lived() then
		return
	end
	local dir = project_dir()
	if not dir then
		return
	end
	find_source(dir, function(file)
		if not file then
			return
		end
		local root = require("lang.java").find_root(file)
		if started[root] or running(root) then
			return
		end
		started[root] = true
		vim.notify("jdtls: starting for " .. vim.fs.basename(root))
		load_in_background(file)
	end)
end

function M.setup()
	local group = vim.api.nvim_create_augroup("java-autostart", { clear = true })
	vim.api.nvim_create_autocmd({ "VimEnter", "DirChanged" }, {
		group = group,
		callback = function()
			vim.defer_fn(M.start, 100) -- after the startup (or the directory change) has settled
		end,
	})
end

return M
