-- JavaScript runner for the scripts in .http files, which rest.nvim loads for scripts without
-- `# @lang=...` (it ships only a Lua one). The script never runs inside Neovim: it is sent to a locked
-- down Node process (see javascript_sandbox.js) and only the values it reports back are applied here.
-- A failing script is reported and the request carries on.
--
-- Lua scripts (`# @lang=lua`) are not restricted in any way.

local M = {}

-- Values saved with client.global.set. Kept apart from vim.env, where the Lua runner keeps its own:
-- a script must not be able to set PATH and the like for Neovim and the programs it starts.
-- plugins/rest.lua makes {{name}} find them.
M.globals = {}

local MIN_NODE = 25 -- the first version whose permission mode also blocks the network
local TIMEOUT_MS = 5000

local sandbox_file = vim.fs.joinpath(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)), "javascript_sandbox.js")
local node -- path of a suitable node, once found

local function notify(message, level)
	vim.notify(message, level or vim.log.levels.ERROR, { title = "rest.nvim" })
end

local function find_node()
	if node then
		return node
	end
	local path = vim.fn.exepath("node")
	assert(path ~= "", "Node.js was not found on the PATH")
	-- the real executable, since version manager shims do not work with an empty environment
	local probe = vim.system({ path, "-p", "process.versions.node + '\\n' + process.execPath" }, { text = true }):wait(TIMEOUT_MS)
	local version, executable = vim.trim(probe.stdout or ""):match("^([^\r\n]+)\r?\n(.+)$")
	assert(probe.code == 0 and version, "could not run " .. path)
	assert(tonumber(version:match("^%d+")) >= MIN_NODE, ("Node.js %d or newer is needed, found %s"):format(MIN_NODE, version))
	node = executable
	return node
end

local function execute(payload)
	local source = table.concat(vim.fn.readfile(sandbox_file), "\n")
	-- Windows cannot start Node without SystemRoot
	local env = vim.fn.has("win32") == 1 and { SystemRoot = vim.env.SystemRoot } or {}
	local done = vim.system({
		find_node(),
		"--permission",
		"--disallow-code-generation-from-strings",
		"--max-old-space-size=256",
		"-e",
		source,
	}, { stdin = vim.json.encode(payload), text = true, clear_env = true, env = env }):wait(TIMEOUT_MS)

	assert(done.code ~= 124, "the script took too long and was stopped")
	local stderr = vim.trim(done.stderr or "")
	assert(done.signal == 0, "Node crashed, usually because the script used too much memory")
	assert(done.code == 0, "Node stopped with code " .. done.code .. (stderr ~= "" and ":\n" .. stderr:sub(-500) or ""))
	local reply = vim.json.decode(done.stdout, { luanil = { object = true, array = true } })
	return vim.json.decode(reply.result, { luanil = { object = true, array = true } }), reply.error
end

--- name/value pairs of strings only; names starting with "$" are rest.nvim's generated values
local function strings(values)
	local result = {}
	for name, value in pairs(type(values) == "table" and values or {}) do
		if type(name) == "string" and type(value) == "string" and name ~= "" and not vim.startswith(name, "$") then
			result[name] = value
		end
	end
	return result
end

local function run(script, ctx, variables, res)
	local ok, err = pcall(function()
		local out, script_error = execute({
			script = script,
			globals = M.globals,
			variables = variables,
			response = res and { status = res.status.code, headers = res.headers, body = res.body or "" },
		})

		for _, name in ipairs(out.cleared or {}) do
			M.globals[name] = nil
		end
		for name, value in pairs(strings(out.globals)) do
			M.globals[name] = value
		end
		for name, value in pairs(strings(out.locals)) do
			ctx:set_local(name, value)
		end
		if res and type(out.body) == "string" then
			res.body = out.body
		end

		for _, line in ipairs(out.logs or {}) do
			notify(tostring(line), vim.log.levels.INFO)
		end
		for _, failure in ipairs(out.failures or {}) do
			notify("Test failed: " .. tostring(failure))
		end
		if script_error then
			notify("JavaScript error: " .. tostring(script_error))
		end
	end)
	if not ok then
		-- drop the "file:line:" prefix assert adds
		notify("Could not run the JavaScript script: " .. tostring(err):gsub("^.-:%d+: ", ""))
	end
end

local function visible_variables(ctx)
	return vim.tbl_extend("force", {}, ctx.vars, ctx.lv)
end

function M.load_pre_req_hook(script, ctx)
	return function()
		run(script, ctx, visible_variables(ctx))
	end
end

function M.load_post_req_hook(script, ctx)
	-- taken now: the context forgets request variables before the response arrives
	local variables = visible_variables(ctx)
	return function(res)
		run(script, ctx, variables, res)
	end
end

return M
