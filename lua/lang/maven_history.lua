-- History for maven.nvim's "Execute Maven Command" panel (<leader>Mx), which has none of its own. The commands typed
-- there are listed above the options, newest first and per working directory. Enter on one puts it in the input line,
-- ready to edit or run with another Enter.
local platform = require("core.platform")

local M = {}

local LIMIT = 20

local function file()
	return platform.data("maven-history.json")
end

local function read()
	local ok, history = pcall(function()
		return vim.json.decode(table.concat(vim.fn.readfile(file()), "\n"))
	end)
	return ok and type(history) == "table" and history or {}
end

local function commands()
	return read()[vim.fn.getcwd()] or {}
end

--- Remember a command run by maven.nvim. Only typed ones: those started from the project view and the favorites (and
--- the plugin's own lookups) name their pom with --file.
function M.record(args)
	for _, argument in ipairs(args) do
		if vim.startswith(argument, "--file") then
			return
		end
	end
	local command = table.concat(args, " ")
	if command == "" then
		return
	end
	local history = read()
	local list = vim.tbl_filter(function(item)
		return item ~= command
	end, history[vim.fn.getcwd()] or {})
	table.insert(list, 1, command)
	history[vim.fn.getcwd()] = vim.list_slice(list, 1, LIMIT)
	vim.fn.writefile({ vim.json.encode(history) }, file())
end

--- Forget one command of the current working directory
function M.remove(command)
	local history = read()
	history[vim.fn.getcwd()] = vim.tbl_filter(function(item)
		return item ~= command
	end, history[vim.fn.getcwd()] or {})
	vim.fn.writefile({ vim.json.encode(history) }, file())
end

--- Forget all commands of the current working directory
function M.clear()
	local history = read()
	history[vim.fn.getcwd()] = nil
	vim.fn.writefile({ vim.json.encode(history) }, file())
end

--- Adds the history to the panel (patches maven.nvim's view once)
function M.setup()
	local View = require("maven.ui.execution_view")
	if View.history_added then
		return
	end
	View.history_added = true

	-- every refresh of the options list gets the matching history on top
	local create_list = View._create_options_tree_list
	View._create_options_tree_list = function(self)
		self._history_query = nil -- the plugin reuses the view object when the panel is opened again
		create_list(self)
		local tree = self._options_tree
		local set_nodes = tree.set_nodes
		tree.set_nodes = function(_, nodes, parent)
			if not parent then
				local Tree = require("nui.tree")
				local matching = {}
				for index, command in ipairs(commands()) do
					if command:find(self._history_query or "", 1, true) then
						local node = Tree.Node({ id = "history-" .. index, text = command, name = command, description = "history", history = true })
						table.insert(matching, node)
					end
				end
				nodes = vim.list_extend(matching, nodes)
			end
			return set_nodes(tree, nodes, parent)
		end
	end

	local on_change = View._on_input_change
	View._on_input_change = function(self, query)
		self._history_query = vim.trim(query)
		return on_change(self, query)
	end

	-- the plugin's Enter replaces the last word with the option; a history entry replaces the whole line
	local mount = View.mount
	View.mount = function(self)
		mount(self)
		local buf = self._options_component.bufnr
		local original
		for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
			if map.lhs == "<CR>" then
				original = map.callback
			end
		end
		vim.keymap.set("n", "<CR>", function()
			local node = self._options_tree:get_node()
			if not (node and node.history) then
				return original and original()
			end
			vim.schedule(function()
				local line = self._input_prompt:content() .. node.name
				vim.api.nvim_buf_set_lines(self._input_component.bufnr, 0, 1, false, { line })
				self._input_prompt:highlight(self._input_component.bufnr, require("maven.config").namespace, 1, 0)
				vim.api.nvim_set_current_win(self._input_component.winid)
				vim.api.nvim_win_set_cursor(self._input_component.winid, { 1, #line })
				vim.cmd("startinsert!")
			end)
		end, { buffer = buf, nowait = true })

		-- redraw the list with the history as it is now
		local function refresh()
			self:_on_input_change(self._history_query or "")
		end

		-- dd forgets the history entry under the cursor
		vim.keymap.set("n", "dd", function()
			local node = self._options_tree:get_node()
			if not (node and node.history) then
				vim.notify("Not a history entry", vim.log.levels.INFO, { title = "Maven" })
				return
			end
			M.remove(node.name)
			refresh()
		end, { buffer = buf, nowait = true, desc = "Delete from maven history" })

		-- D clears the whole history of this project
		vim.keymap.set("n", "D", function()
			if #commands() == 0 then
				vim.notify("The history is empty", vim.log.levels.INFO, { title = "Maven" })
				return
			end
			if vim.fn.confirm("Clear the maven history of this project?", "&Yes\n&No", 2) == 1 then
				M.clear()
				refresh()
			end
		end, { buffer = buf, nowait = true, desc = "Clear maven history" })
	end
end

return M
