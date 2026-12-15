-- "Skip tests" for Maven started from Neovim, like IntelliJ's Toggle 'Skip Tests' Mode.
-- Two flavours, only one can be on:
--   -DskipTests              tests are compiled but not run
--   -Dmaven.test.skip=true   tests are not even compiled
-- The flags live in maven.nvim's own "default arguments" list (press g in its project view to see them
-- and toggle them there too). maven.nvim only adds that list to commands started from its project view
-- and favorites, so commands typed into :MavenExec are covered here as well.
local M = {}

local SKIP_TESTS = "-DskipTests"
local SKIP_COMPILE = "-Dmaven.test.skip"

-- phases that run tests, anything else (dependency:tree, clean, ...) is left alone
local test_phases = { test = true, ["integration-test"] = true, verify = true, package = true, install = true, deploy = true }

--- The default arguments handed to maven.nvim's setup
function M.default_arguments()
	return {
		{ arg = SKIP_TESTS, enabled = false },
		{ arg = SKIP_COMPILE, value = "true", enabled = false },
	}
end

local function arguments()
	return require("maven.config").options.default_arguments_view.arguments
end

local function find(arg)
	for _, argument in ipairs(arguments()) do
		if argument.arg == arg then
			return argument
		end
	end
end

local function as_text(argument)
	return argument.arg .. (argument.value and ("=" .. argument.value) or "")
end

--- "tests", "compile" or nil: what is currently skipped
function M.mode()
	if not package.loaded["maven.config"] then
		return nil
	end
	local skip, compile = find(SKIP_TESTS), find(SKIP_COMPILE)
	if compile and compile.enabled then
		return "compile"
	end
	return skip and skip.enabled and "tests" or nil
end

function M.statusline()
	local mode = M.mode()
	return mode == "tests" and "skip tests" or (mode == "compile" and "skip test compile" or "")
end

--- Switch one flavour on or off ("tests" or "compile"); turning one on turns the other off
function M.toggle(flavour)
	require("lazy").load({ plugins = { "maven.nvim" } })
	local wanted, other = find(flavour == "compile" and SKIP_COMPILE or SKIP_TESTS), find(flavour == "compile" and SKIP_TESTS or SKIP_COMPILE)
	if not (wanted and other) then
		vim.notify("maven.nvim has no skip-tests arguments configured", vim.log.levels.ERROR)
		return
	end
	wanted.enabled = not wanted.enabled
	if wanted.enabled then
		other.enabled = false
	end
	vim.notify(wanted.enabled and ("Maven: tests skipped (" .. as_text(wanted) .. ")") or "Maven: tests run again")
	vim.cmd("redrawstatus")
end

--- Add the enabled default arguments to every command that runs tests, also typed ones
function M.setup()
	local history = require("lang.maven_history")
	history.setup()
	local console = require("maven.utils.console")
	if console.skip_tests_wrapped then
		return
	end
	console.skip_tests_wrapped = true
	local execute = console.execute_command
	console.execute_command = function(command, args, show_output, callback, cwd)
		if show_output then
			history.record(args) -- as typed, before profiles and skip flags are added
		end
		args =require("lang.spring").maven_arguments(args, cwd) -- spring-boot:run gets the chosen profiles
		local runs_tests = false
		for _, argument in ipairs(args) do
			runs_tests = runs_tests or test_phases[argument] == true
		end
		if runs_tests then
			args = vim.list_slice(args)
			for _, argument in ipairs(arguments()) do
				local text = as_text(argument)
				if argument.enabled == true and not vim.tbl_contains(args, text) then
					table.insert(args, text)
				end
			end
		end
		return execute(command, args, show_output, callback, cwd)
	end
end

-- ---------------------------------------------------------------------------------------------------------------------
-- Reload: jdtls reads the build files again, so new dependencies, modules and compiler settings take effect. Works
-- from any buffer, pom.xml included, and reloads every module (like IntelliJ's "Reload All Maven Projects").
-- <leader>Ju in a Java file does the same but lets you pick the modules.
-- ---------------------------------------------------------------------------------------------------------------------
local build_files = { ["pom.xml"] = true, ["build.gradle"] = true, ["build.gradle.kts"] = true, ["settings.gradle"] = true }

local function unsaved_build_file()
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		local name = vim.api.nvim_buf_get_name(buf)
		if vim.bo[buf].modified and build_files[vim.fs.basename(name)] then
			return vim.fn.fnamemodify(name, ":~:.")
		end
	end
end

local function reload_with(client)
	local buf = next(client.attached_buffers)
	client:request("workspace/executeCommand", { command = "java.project.getAll" }, function(err, projects)
		if err or not projects or #projects == 0 then
			vim.notify("Could not list the projects: " .. (err and err.message or "none found"), vim.log.levels.ERROR)
			return
		end
		client:notify("java/projectConfigurationsUpdate", {
			identifiers = vim.tbl_map(function(uri)
				return { uri = uri }
			end, projects),
		})
		vim.notify("Reloading " .. #projects .. " project(s) of " .. vim.fs.basename(client.config.root_dir or ""))
	end, buf)
end

function M.reload()
	local unsaved = unsaved_build_file()
	if unsaved then
		vim.notify(unsaved .. " has unsaved changes, save it first", vim.log.levels.WARN)
		return
	end
	local clients = vim.lsp.get_clients({ name = "jdtls" })
	if #clients == 0 then
		vim.notify("jdtls is not running: open a Java file of the project first", vim.log.levels.WARN)
		return
	end
	for _, client in ipairs(clients) do
		reload_with(client)
	end
end

--- Opens Maven's settings.xml: the user's (~/.m2/settings.xml, where servers, mirrors and profiles live), or with
--- `global` the one of the Maven installation (conf/settings.xml, found through `mvn -v`).
--- A missing user file is offered to be created from a minimal template.
function M.open_settings(global)
	local path
	if global then
		local result = vim.system({ vim.fn.has("win32") == 1 and "mvn.cmd" or "mvn", "-v" }, { text = true }):wait()
		local home = (result.stdout or ""):match("Maven home:%s*([^\r\n]+)")
		if not home then
			vim.notify("Could not find the Maven installation (mvn -v failed)", vim.log.levels.WARN, { title = "Maven" })
			return
		end
		path = vim.fs.joinpath(vim.trim(home), "conf", "settings.xml")
	else
		path = vim.fs.joinpath(require("core.platform").home(), ".m2", "settings.xml")
		if not vim.uv.fs_stat(path) then
			if vim.fn.confirm(path .. " does not exist. Create it?", "&Yes\n&No", 1) ~= 1 then
				return
			end
			vim.fn.mkdir(vim.fs.dirname(path), "p")
			vim.fn.writefile({
				'<?xml version="1.0" encoding="UTF-8"?>',
				'<settings xmlns="http://maven.apache.org/SETTINGS/1.2.0"',
				'          xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"',
				'          xsi:schemaLocation="http://maven.apache.org/SETTINGS/1.2.0 https://maven.apache.org/xsd/settings-1.2.0.xsd">',
				"  <servers>",
				"  </servers>",
				"  <mirrors>",
				"  </mirrors>",
				"  <profiles>",
				"  </profiles>",
				"</settings>",
			}, path)
		end
	end
	vim.cmd.edit(vim.fn.fnameescape(path))
end

return M
