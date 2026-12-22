-- Makes neotest-java run tests the way the pom.xml says. neotest-java starts the JUnit console launcher itself, so
-- Maven's test configuration would be ignored. When the module has a pom.xml, the configuration of the
-- maven-surefire-plugin is read from the *effective* pom (parents, profiles, properties and pluginManagement
-- already applied, what `mvn test` would use) and replaces neotest-java's own options for that run:
--   <argLine>                    -> JVM arguments (e.g. --add-opens, -Xmx, -javaagent:..., -Dspring.profiles.active=test)
--   <systemPropertyVariables>    -> -Dname=value JVM arguments
--   <environmentVariables>       -> environment of the test process
-- and, like surefire does, the test classpath becomes the JVM's own class path. The JUnit console launcher would
-- otherwise load the tests in a class loader of its own, which a -javaagent (it lives in the system class loader)
-- cannot see into: Mockito's agent would not find ByteBuddy there.
-- ${group:artifact:jar} in an argLine is replaced by that jar of the test classpath the run uses (what jdtls resolved),
-- so versions always match the classpath. Other placeholders no one defines here (@{argLine}, ${argLine}) are left out.
-- A module without a pom, or without such configuration, keeps the options given to neotest-java in lua/plugins/neotest.lua,
-- and so does everything while the mode is switched off (<leader>tP, M.toggle).
-- Reading the effective pom takes a few seconds with Maven, so it is done once per pom.xml change and remembered.
local M = {}

local cache = {} -- pom path -> { mtime, settings }
local from_pom = setmetatable({}, { __mode = "k" }) -- jvm_args lists that come from a pom

--- true: tests run with the pom's surefire configuration. false: with the options given to neotest-java in
--- lua/plugins/neotest.lua. Toggled with <leader>tP, like the skip tests mode of Maven.
M.enabled = true

function M.toggle()
	M.enabled = not M.enabled
	vim.notify(
		M.enabled and "Tests run with the surefire configuration of the pom.xml"
			or "Tests run with neotest-java's own options",
		vim.log.levels.INFO,
		{ title = "neotest" }
	)
	vim.cmd("redrawstatus")
end

--- Only the unusual state is shown: the pom's configuration is the default
function M.statusline()
	return M.enabled and "" or "own test opts"
end

--- Splits an argLine into arguments (quotes group words)
local function split_arguments(text)
	local arguments, current, quote = {}, "", nil
	for character in text:gmatch(".") do
		if quote then
			if character == quote then
				quote = nil
			else
				current = current .. character
			end
		elseif character == '"' or character == "'" then
			quote = character
		elseif character:match("%s") then
			if current ~= "" then
				table.insert(arguments, current)
				current = ""
			end
		else
			current = current .. character
		end
	end
	if current ~= "" then
		table.insert(arguments, current)
	end
	return arguments
end

--- xml2lua gives a single child as a table or string and several as a list: always a list
local function as_list(value)
	if value == nil then
		return {}
	end
	if type(value) == "table" and value[1] ~= nil then
		return value
	end
	return { value }
end

local function text_of(value)
	if type(value) == "table" then
		value = value[1] or value["#text"]
	end
	return type(value) == "string" and vim.trim(value) or nil
end

--- Placeholders of an argument that are not ${group:artifact:jar}, those are resolved when the command is built
local function has_foreign_placeholder(argument)
	if argument:find("@{", 1, true) then
		return true
	end
	for placeholder in argument:gmatch("%${([^}]*)}") do
		if not placeholder:match("^[^:]+:[^:]+:jar$") then
			return true
		end
	end
	return false
end

--- { jvm_args = string[], env = table<string,string> } from the parsed effective pom, or nil without configuration
local function settings_from(project)
	local build = project and project.build
	local plugins = build and build.plugins and build.plugins.plugin
	for _, plugin in ipairs(as_list(plugins)) do
		if text_of(plugin.artifactId) == "maven-surefire-plugin" then
			local configuration = plugin.configuration
			if type(configuration) ~= "table" then
				return nil
			end
			local jvm_args, env = {}, {}
			local arg_line = text_of(configuration.argLine)
			if arg_line then
				for _, argument in ipairs(split_arguments(arg_line)) do
					if not has_foreign_placeholder(argument) then
						table.insert(jvm_args, argument)
					end
				end
			end
			local properties = type(configuration.systemPropertyVariables) == "table" and configuration.systemPropertyVariables or {}
			local names = vim.tbl_keys(properties)
			table.sort(names)
			for _, name in ipairs(names) do
				local text = text_of(properties[name])
				if text and not text:find("${", 1, true) then
					table.insert(jvm_args, "-D" .. name .. "=" .. text)
				end
			end
			for name, value in pairs(type(configuration.environmentVariables) == "table" and configuration.environmentVariables or {}) do
				local text = text_of(value)
				if text then
					env[name] = text
				end
			end
			if #jvm_args == 0 and next(env) == nil then
				return nil
			end
			return { jvm_args = jvm_args, env = env }
		end
	end
	return nil
end

--- Settings of the module in `dir`, or nil. Runs Maven without blocking the editor (call it from a neotest task).
function M.settings(dir)
	local nio = require("nio")
	local pom = vim.fs.joinpath(dir, "pom.xml")
	local stat = vim.uv.fs_stat(pom)
	if not stat then
		return nil
	end
	local cached = cache[pom]
	if cached and cached.mtime == stat.mtime.sec then
		return cached.settings
	end
	local output = vim.fn.tempname() .. "-effective-pom.xml"
	local run = nio.wrap(function(callback)
		vim.system({
			vim.fn.has("win32") == 1 and "mvn.cmd" or "mvn",
			"-q",
			"-B",
			"help:effective-pom",
			"-Doutput=" .. output,
		}, { cwd = dir, text = true }, callback)
	end, 1)
	local result = run()
	nio.scheduler() -- back on the main loop: vim.fn functions are not allowed where the process ended
	local settings
	if result.code == 0 and vim.uv.fs_stat(output) then
		local text = table.concat(vim.fn.readfile(output), "\n")
		-- a multi-module effective pom wraps every module in <projects>: the first <project> is this module's
		local first = text:match("<project[%s>].-</project>")
		local ok, parsed = pcall(function()
			return require("neotest.lib").xml.parse(first or text)
		end)
		settings = ok and settings_from(parsed.project) or nil
	else
		vim.schedule(function()
			vim.notify(
				"Could not read the surefire settings of " .. pom .. ", running with neotest-java's own options",
				vim.log.levels.WARN,
				{ title = "neotest" }
			)
		end)
	end
	pcall(vim.fn.delete, output)
	cache[pom] = { mtime = stat.mtime.sec, settings = settings }
	return settings
end

-- ---------------------------------------------------------------------------------------------------------------------
-- The command itself
-- ---------------------------------------------------------------------------------------------------------------------

--- The jar of group:artifact among the entries of the test classpath of this run, or nil
local function classpath_jar(entries, group, artifact)
	local folder = "/" .. group:gsub("%.", "/") .. "/" .. artifact .. "/"
	for _, entry in ipairs(entries) do
		local normalized = entry:gsub("\\", "/")
		if normalized:find(folder, 1, true) and normalized:match("([^/]+)$"):find(artifact .. "-", 1, true) == 1 then
			return normalized
		end
	end
	return nil
end

--- The JVM arguments with every ${group:artifact:jar} replaced. An argument whose jar is not on the classpath is left out.
local function resolve_jvm_args(jvm_args, entries)
	local resolved, missing = {}, {}
	for _, argument in ipairs(jvm_args) do
		local complete = true
		local value = argument:gsub("%${([^}]*)}", function(placeholder)
			local group, artifact = placeholder:match("^([^:]+):([^:]+):jar$")
			local jar = group and classpath_jar(entries, group, artifact)
			if not jar then
				complete = false
				table.insert(missing, group and (group .. ":" .. artifact) or placeholder)
				return ""
			end
			return jar
		end)
		if complete then
			table.insert(resolved, value)
		end
	end
	if #missing > 0 then
		vim.schedule(function()
			vim.notify(
				"Not on the test classpath, left out of the test JVM arguments: " .. table.concat(missing, ", "),
				vim.log.levels.WARN,
				{ title = "neotest" }
			)
		end)
	end
	return resolved
end

local patched = false

--- Patches neotest-java's command builder once (install it BEFORE lang.java's adapt_junit_commands, which moves
--- long argument lists into a file and must see the final command). For runs with the options of a pom it
---   * resolves ${group:artifact:jar} in the JVM arguments against the classpath of the run, and
---   * puts the test classpath on the JVM class path (`java -cp junit.jar:<classpath> ConsoleLauncher execute`)
---     instead of handing it to the console launcher with --classpath.
function M.patch_command_builder(max_length)
	if patched then
		return
	end
	patched = true
	max_length = max_length or 6000
	local CommandBuilder = require("neotest-java.command.junit_command_builder")
	local separator = require("core.platform").path_list_separator
	local build = CommandBuilder.build_to_table
	CommandBuilder.build_to_table = function(self)
		if not from_pom[self._jvm_args] then
			return build(self)
		end
		local classpath = self._classpath_file_arg
		local entries = vim.split(classpath or "", separator, { plain = true, trimempty = true })
		local original = self._jvm_args
		self._jvm_args = resolve_jvm_args(original, entries)
		local ok, command = pcall(build, self)
		self._jvm_args = original
		assert(ok, command)

		local args = command.args
		local jar_flag, classpath_flag
		for index, argument in ipairs(args) do
			if argument == "-jar" and not jar_flag then
				jar_flag = index
			elseif argument:find("^%-%-classpath=") then
				classpath_flag = index
			end
		end
		if not (jar_flag and classpath_flag) then
			return command
		end
		local junit_jar = args[jar_flag + 1]
		local value = junit_jar .. separator .. args[classpath_flag]:gsub("^%-%-classpath=", "")
		table.remove(args, classpath_flag)
		local launcher = "org.junit.platform.console.ConsoleLauncher"
		if #command.command + #table.concat(args, " ") + #value > max_length then
			-- too long for a command line (Windows): the JVM reads `-cp` from an argument file (Java 9 and newer)
			local file = vim.fn.tempname()
			vim.fn.writefile({ '-cp "' .. value:gsub("\\", "/"):gsub('"', '\\"') .. '"' }, file)
			args[jar_flag] = "@" .. file:gsub("\\", "/")
			args[jar_flag + 1] = launcher
		else
			args[jar_flag] = "-cp"
			args[jar_flag + 1] = value
			table.insert(args, jar_flag + 2, launcher)
		end
		return command
	end
end

--- Wraps the adapter's build_spec so every run starts with the pom's test configuration
function M.apply(adapter)
	M.patch_command_builder()
	local build_spec = adapter.build_spec
	local own_jvm_args = vim.deepcopy(adapter.config.jvm_args or {})
	adapter.build_spec = function(args)
		local position = args.tree:data()
		local start = position.type == "dir" and position.path or vim.fs.dirname(position.path)
		local module = M.enabled and vim.fs.root(start, "pom.xml")
		local settings = module and M.settings(module)
		-- the pom's options replace neotest-java's own ones, and without a pom (or configuration) its own stay
		if settings then
			from_pom[settings.jvm_args] = true
			adapter.config.jvm_args = settings.jvm_args
		else
			adapter.config.jvm_args = own_jvm_args
		end
		local spec = build_spec(args)
		if settings and next(settings.env) then
			for _, one in ipairs(spec and (spec.command and { spec } or spec) or {}) do
				one.env = vim.tbl_extend("force", one.env or {}, settings.env)
			end
		end
		return spec
	end
	return adapter
end

return M
