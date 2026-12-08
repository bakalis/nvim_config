-- Env file picker for .http files (<leader>re). Paths are shown relative to the project's base folder, any path relative
-- to it can be typed (also outside it, like ../shared/dev.env), and <Tab> copies the highlighted one into the search
-- text to edit it from there.
local M = {}

local skipped = { [".git"] = true, [".svn"] = true, node_modules = true, target = true, [".venv"] = true }

--- The repository of the .http file, else the working directory
local function project_root()
	return vim.fs.root(0, { ".git", ".svn" }) or vim.uv.cwd()
end

--- The env files below root (the names rest.nvim itself looks for), relative to it
local function env_files(root)
	local pattern = require("rest-nvim.config").env.pattern
	local files = {}
	for name, kind in
		vim.fs.dir(root, {
			depth = 10,
			skip = function(directory)
				return not skipped[vim.fs.basename(directory)]
			end,
		})
	do
		if kind == "file" and vim.fs.basename(name):match(pattern) then
			table.insert(files, name)
		end
	end
	table.sort(files)
	return files
end

--- The file a typed path means, if there is one
local function resolve(root, text)
	text = vim.trim(text)
	if text == "" then
		return nil
	end
	local path = vim.fs.normalize(text)
	if not (path:match("^/") or path:match("^%a:/")) then
		path = vim.fs.normalize(vim.fs.joinpath(root, path))
	end
	local stat = vim.uv.fs_stat(path)
	return stat and stat.type == "file" and path or nil
end

function M.select()
	local pickers = require("telescope.pickers")
	local finders = require("telescope.finders")
	local actions = require("telescope.actions")
	local action_state = require("telescope.actions.state")
	local config = require("telescope.config").values

	local buffer = vim.api.nvim_get_current_buf()
	local root = project_root()

	pickers
		.new(require("telescope.themes").get_dropdown({ layout_config = { width = 0.7 } }), {
			prompt_title = "Env file (relative to " .. vim.fn.fnamemodify(root, ":~") .. ", <Tab> copies)",
			finder = finders.new_table({ results = env_files(root) }),
			sorter = config.generic_sorter({}),
			attach_mappings = function(prompt_bufnr, map)
				map({ "i", "n" }, "<Tab>", function()
					local entry = action_state.get_selected_entry()
					if entry then
						action_state.get_current_picker(prompt_bufnr):set_prompt(entry[1])
					end
				end)
				actions.select_default:replace(function()
					local typed = action_state.get_current_line()
					local entry = action_state.get_selected_entry()
					-- a typed path that exists wins over the highlighted match
					local path = resolve(root, typed) or (entry and resolve(root, entry[1]))
					if not path then
						vim.notify("No such file: " .. typed, vim.log.levels.WARN)
						return
					end
					actions.close(prompt_bufnr)
					require("rest-nvim.dotenv").register_file(path, buffer)
				end)
				return true
			end,
		})
		:find()
end

return M
