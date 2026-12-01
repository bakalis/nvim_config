-- Something like `git stash` for Subversion working copies: the local changes are saved as a patch and reverted,
-- and applied again later with `svn patch`. Stashes live in Neovim's data folder, not in the working copy, together
-- with a plain copy of every changed file in case a patch ever does not apply.
--
-- What a patch cannot bring back (conflicts, moves and copies, folder properties, empty new folders) is refused
-- before anything is touched. Stashing also moves leftover *.svnpatch.rej files into the stash.
--
-- Applying merges like git does: the stash also keeps the unmodified version of each file, and a file that changed
-- since is merged from the three versions, in the merge view where the changes overlap.
local M = {}

local function svn(root, args)
	-- no text mode: line endings in the patch must stay as they are
	return vim.system(vim.list_extend({ "svn" }, args), { cwd = root }):wait()
end

local function fail(message)
	vim.notify(message, vim.log.levels.ERROR, { title = "svn stash" })
end

local function working_copy()
	local name = vim.api.nvim_buf_get_name(0)
	local dir = (name ~= "" and vim.uv.fs_stat(name)) and vim.fs.dirname(name) or vim.fn.getcwd()
	local info = svn(dir, { "info", "--show-item", "wc-root" })
	if info.code ~= 0 then
		fail(vim.trim(info.stderr or ""))
		return nil
	end
	return vim.trim(info.stdout)
end

local function store(root)
	return require("core.platform").data("svn-stash", vim.fn.sha256(root):sub(1, 16))
end

--- svn takes "name@123" for a revision; a trailing @ stops that
local function target(path)
	return path:find("@") and (path .. "@") or path
end

local function unescape(text)
	return (text:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"'):gsub("&apos;", "'"):gsub("&amp;", "&"))
end

--- Every entry of `svn status`: { path, item, props, copied, tree_conflict }
local function status(root)
	local result = svn(root, { "status", "--xml", "--no-ignore" })
	if result.code ~= 0 then
		fail(vim.trim(result.stderr or ""))
		return nil
	end
	local entries = {}
	for path, body in result.stdout:gmatch('<entry%s+path="(.-)">(.-)</entry>') do
		local attributes = body:match("<wc%-status(.-)>") or ""
		table.insert(entries, {
			path = (unescape(path):gsub("\\", "/")),
			item = attributes:match('item="(.-)"'),
			props = attributes:match('props="(.-)"'),
			copied = attributes:match('copied="true"') or attributes:match("moved%-"),
			tree_conflict = attributes:match('tree%-conflicted="true"'),
			switched = attributes:match('switched="true"'),
		})
	end
	return entries
end

local function inside(path, folder)
	return vim.startswith(path, folder .. "/")
end

--- The entries to stash, the new folders among them and the *.svnpatch.rej files lying around. Or nil and why the
--- changes cannot be stashed
local function stashable(root, entries)
	local changes, added_folders, left_alone, rejects = {}, {}, {}, {}
	for _, entry in ipairs(entries) do
		local item, path = entry.item, entry.path
		local is_folder = vim.fn.isdirectory(vim.fs.joinpath(root, path)) == 1
		if item == "unversioned" or item == "ignored" then
			-- what an apply that did not fit leaves behind; Subversion ignores them, so they pile up unnoticed
			table.insert(path:match("%.svnpatch%.rej$") and rejects or left_alone, path)
		elseif entry.tree_conflict or item == "conflicted" or entry.props == "conflicted" then
			return nil, path .. " has a conflict, resolve it first"
		elseif entry.copied then
			return nil, path .. " was moved or copied, which a patch cannot restore"
		elseif vim.tbl_contains({ "missing", "obstructed", "incomplete", "replaced", "merged" }, item) then
			return nil, path .. " is " .. item .. ", which a patch cannot restore"
		elseif item ~= "external" and (item ~= "normal" or entry.props == "modified") then
			if is_folder and entry.props == "modified" then
				return nil, "The folder " .. path .. " has property changes (svn:ignore, svn:mergeinfo…), commit them first"
			end
			table.insert(changes, entry)
			if is_folder and item == "added" then
				table.insert(added_folders, path)
			end
		end
	end
	-- the patch names files by their place in the repository, which is different under a switched folder
	for _, entry in ipairs(entries) do
		for _, change in ipairs(entry.switched and changes or {}) do
			if change.path == entry.path or inside(change.path, entry.path) then
				return nil, change.path .. " is in a part switched to another branch (" .. entry.path .. ")"
			end
		end
	end
	for _, folder in ipairs(added_folders) do
		-- reverting a new folder deletes everything in it, also what is not in the stash
		for _, path in ipairs(left_alone) do
			if inside(path, folder) then
				return nil, path .. " is not added to Subversion and would be deleted with the new folder " .. folder
			end
		end
		local has_content = vim.iter(changes):any(function(change)
			return inside(change.path, folder)
		end)
		if not has_content then
			return nil, "The new folder " .. folder .. " is empty, which a patch cannot restore"
		end
	end
	return changes, added_folders, rejects
end

local function unsaved_buffer(root)
	local real_root = vim.uv.fs_realpath(root) or root
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		local name = vim.api.nvim_buf_get_name(buf)
		if vim.bo[buf].modified and vim.bo[buf].buftype == "" and name ~= "" then
			local real = (vim.uv.fs_realpath(name) or name):gsub("\\", "/")
			if inside(real, (real_root:gsub("\\", "/"))) then
				return vim.fn.fnamemodify(name, ":t")
			end
		end
	end
end

local function write(path, content)
	local handle = assert(io.open(path, "wb"))
	assert(handle:write(content))
	assert(handle:close())
end

--- The unmodified version of a modified or deleted file, kept for the three-way merge; nil for folders
local function pristine(root, path)
	local kind = svn(root, { "info", "--show-item", "kind", "--", target(path) })
	assert(kind.code == 0, kind.stderr)
	if vim.trim(kind.stdout) ~= "file" then
		return nil
	end
	local cat = svn(root, { "cat", "-r", "BASE", "--", target(path) })
	assert(cat.code == 0, cat.stderr)
	return cat.stdout
end

local function save(root, changes, added_folders, rejects, message)
	local base = vim.fs.joinpath(store(root), os.date("%Y%m%d-%H%M%S"))
	local folder, n = base, 1
	while vim.uv.fs_stat(folder) do
		n = n + 1
		folder = base .. "-" .. n
	end

	local diff = svn(root, { "diff", "--git", "--internal-diff" })
	if diff.code ~= 0 or diff.stdout == "" then
		return fail("Nothing was changed, svn diff failed: " .. vim.trim(diff.stderr or ""))
	end
	local ok, err = pcall(function()
		vim.fn.mkdir(vim.fs.joinpath(folder, "files"), "p")
		write(vim.fs.joinpath(folder, "changes.patch"), diff.stdout)
		for _, change in ipairs(changes) do
			local source = vim.fs.joinpath(root, change.path)
			if vim.fn.filereadable(source) == 1 and vim.fn.isdirectory(source) == 0 then
				local copy = vim.fs.joinpath(folder, "files", change.path)
				vim.fn.mkdir(vim.fs.dirname(copy), "p")
				assert(vim.uv.fs_copyfile(source, copy))
			end
		end
		for _, change in ipairs(changes) do
			local base = (change.item == "modified" or change.item == "deleted") and pristine(root, change.path)
			if base then
				local copy = vim.fs.joinpath(folder, "base", change.path)
				vim.fn.mkdir(vim.fs.dirname(copy), "p")
				write(copy, base)
			end
		end
		for _, path in ipairs(rejects) do
			local copy = vim.fs.joinpath(folder, "rejects", path)
			vim.fn.mkdir(vim.fs.dirname(copy), "p")
			assert(vim.uv.fs_copyfile(vim.fs.joinpath(root, path), copy))
		end
		local url = svn(root, { "info", "--show-item", "relative-url" })
		assert(url.code == 0, url.stderr)
		write(
			vim.fs.joinpath(folder, "info.json"),
			vim.json.encode({
				message = message,
				branch = vim.trim(url.stdout),
				date = os.date("%Y-%m-%d %H:%M"),
				root = root,
				files = #changes,
				merge = true, -- has the base/ versions
				added = vim.tbl_map(
					function(change)
						return change.path
					end,
					vim.tbl_filter(function(change)
						return change.item == "added"
					end, changes)
				),
			})
		)
	end)
	if not ok then
		vim.fn.delete(folder, "rf")
		return fail("Nothing was changed, the stash could not be written: " .. tostring(err))
	end

	-- only now that the copies are safe
	for _, path in ipairs(rejects) do
		vim.fn.delete(vim.fs.joinpath(root, path))
	end

	-- every path is named: `svn revert -R .` would leave added files behind
	local command = { "revert", "--remove-added", "--depth", "infinity", "--" }
	for _, change in ipairs(changes) do
		-- what is in a new folder goes with the folder, and naming it again makes svn stop with an error
		local covered = vim.iter(added_folders):any(function(folder)
			return inside(change.path, folder)
		end)
		if not covered then
			table.insert(command, target(change.path))
		end
	end
	local reverted = svn(root, command)
	vim.cmd("checktime")
	if reverted.code ~= 0 then
		return fail("svn revert failed, the changes are saved in " .. folder .. "\n" .. vim.trim(reverted.stderr or ""))
	end
	local left = stashable(root, status(root) or {})
	if left and #left > 0 then
		return fail(("%d change(s) are still in the working copy, all of them are saved in %s"):format(#left, folder))
	end
	local moved = #rejects > 0 and ("\nMoved %d .svnpatch.rej file(s) into the stash"):format(#rejects) or ""
	vim.notify(
		("Stashed %d change(s): %s%s"):format(#changes, message, moved),
		vim.log.levels.INFO,
		{ title = "svn stash" }
	)
end

--- <leader>gzs: put the local changes of the whole working copy away
function M.push()
	local root = working_copy()
	if not root then
		return
	end
	local unsaved = unsaved_buffer(root)
	if unsaved then
		return fail("Save or discard the changes in " .. unsaved .. " first")
	end
	local entries = status(root)
	if not entries then
		return
	end
	local changes, detail, rejects = stashable(root, entries) -- detail: the new folders, or why not
	if not changes then
		return fail("Cannot stash. " .. detail)
	end
	if #changes == 0 then
		return vim.notify("No local changes to stash", vim.log.levels.INFO, { title = "svn stash" })
	end
	vim.ui.input({ prompt = ("Stash %d change(s), message (empty cancels): "):format(#changes) }, function(message)
		if message and vim.trim(message) ~= "" then
			save(root, changes, detail, rejects, vim.trim(message))
		else
			vim.notify("Nothing was stashed", vim.log.levels.INFO, { title = "svn stash" })
		end
	end)
end

local function list(root)
	local stashes = {}
	for name, kind in vim.fs.dir(store(root)) do
		local folder = vim.fs.joinpath(store(root), name)
		local ok, info = pcall(function()
			return vim.json.decode(table.concat(vim.fn.readfile(vim.fs.joinpath(folder, "info.json")), "\n"))
		end)
		if kind == "directory" and ok then
			info.name, info.folder, info.patch = name, folder, vim.fs.joinpath(folder, "changes.patch")
			table.insert(stashes, info)
		end
	end
	table.sort(stashes, function(a, b)
		return a.name > b.name -- newest first
	end)
	return stashes
end

--- `svn diff --git` names files from the top of the repository ("branches/x/main.c" for ^/branches/x), so as many
--- folders as the stashed working copy was deep have to be stripped
local function patch_command(stash, dry_run)
	local depth = select(2, stash.branch:gsub("[^/^]+", ""))
	local command = { "patch", "--strip", tostring(depth), stash.patch }
	if dry_run then
		table.insert(command, "--dry-run")
	end
	return command
end

--- The lines of `svn patch` output about what it cannot apply cleanly, leaving out the files in handled
local function problems(output, handled)
	local found, reporting = {}, false
	for line in vim.gsplit(output, "\r?\n") do
		local skipped = line:match("^Skipped '(.-)'")
		local flags, path = line:match("^([ ADUGCB][ CUGB])        (.+)$")
		if skipped then
			reporting = not handled[(skipped:gsub("\\", "/"))]
		elseif flags then
			-- a property conflict is always one: only contents are merged here
			reporting = flags:sub(2) == "C" or (flags:sub(1, 1) == "C" and not handled[(path:gsub("\\", "/"))])
		end
		if reporting and (skipped or flags or line:match("^>")) then
			table.insert(found, line)
		end
	end
	return found
end

local function read(path)
	local stat = vim.uv.fs_stat(path)
	if not stat or stat.type ~= "file" then
		return nil
	end
	local handle = assert(io.open(path, "rb"))
	local content = handle:read("*a")
	handle:close()
	return content
end

local function put(path, content)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	write(path, content)
end

--- git's three-way merge: the merged text (with markers where changes overlap) and whether any do
local function three_way(base, mine, theirs)
	local files = {}
	for i, content in ipairs({ mine, base, theirs }) do
		files[i] = vim.fn.tempname()
		write(files[i], content)
	end
	local result = vim.system(
		{ "git", "merge-file", "-p", "-L", "working copy", "-L", "base", "-L", "stash", files[1], files[2], files[3] }
	):wait()
	for _, file in ipairs(files) do
		vim.fn.delete(file)
	end
	assert(result.code >= 0 and result.code < 128, "git merge-file failed: " .. tostring(result.stderr))
	return result.stdout or "", result.code > 0
end

--- The files that changed since they were stashed, and what to do with each. Asks where no merge is possible,
--- nil when that is cancelled.
local function plan(root, stash)
	local paths = {}
	for _, side in ipairs({ "base", "files" }) do
		local folder = vim.fs.joinpath(stash.folder, side)
		if vim.uv.fs_stat(folder) then
			for name, kind in vim.fs.dir(folder, { depth = math.huge }) do
				if kind == "file" then
					paths[(name:gsub("\\", "/"))] = true
				end
			end
		end
	end

	local added = {}
	for _, path in ipairs(stash.added or {}) do
		added[path] = true
	end

	local actions = {}
	local names = vim.tbl_keys(paths)
	table.sort(names)
	for _, path in ipairs(names) do
		local base = read(vim.fs.joinpath(stash.folder, "base", path))
		local theirs = read(vim.fs.joinpath(stash.folder, "files", path))
		local mine = read(vim.fs.joinpath(root, path))
		local action = { path = path, base = base, mine = mine, theirs = theirs }

		local function ask(question, choices)
			local choice = vim.fn.confirm(path .. " " .. question, choices .. "\n&Cancel", 0)
			return (choice == 1 or choice == 2) and choice or nil
		end

		-- not for us: only properties were stashed (base == theirs, or no base and not a new file), or nothing has
		-- happened to the file since, so that svn patch can do it
		local ours_to_do = (base ~= nil or added[path]) and base ~= theirs and mine ~= base
		if ours_to_do then
			if mine == theirs then -- already as stashed: svn patch must not get in the way
				action.kind = theirs and "write" or "delete"
				action.result = mine
			elseif theirs == nil then -- deleted in the stash, changed here since
				local choice = mine and ask("was deleted in the stash but has changed since.", "&Keep it\n&Delete it")
				if mine and not choice then
					return nil
				end
				action.kind = choice == 1 and "write" or choice == 2 and "delete" or nil
				action.result = mine
			elseif mine == nil then
				if base then -- changed in the stash, gone here
					local choice = ask("is gone but the stash changes it.", "&Restore stashed\n&Leave deleted")
					if not choice then
						return nil
					end
					action.kind = choice == 1 and "write" or "delete"
					action.result = theirs
				end
			elseif mine:find("\0") or theirs:find("\0") or (base or "") == "" then
				-- binary, or added on both sides: the merge view finds no conflict without a common version and would
				-- leave the file empty
				local why = (base or "") == "" and "was added or filled on both sides, differently." or "is binary and has changed since."
				local choice = ask(why, "Keep &mine\nTake &stashed")
				if not choice then
					return nil
				end
				action.kind = "write"
				action.result = choice == 1 and mine or theirs
			else
				local merged, conflicted = three_way(base, mine, theirs)
				action.kind = conflicted and "conflict" or "write"
				action.marked = conflicted and merged or nil
				-- until the conflict is resolved the file stays as it is, without markers
				action.result = conflicted and mine or merged
			end
			if action.kind then
				table.insert(actions, action)
			end
		end
	end
	return actions
end

--- Puts the planned contents in place after `svn patch` had its go
local function carry_out(root, action)
	local file = vim.fs.joinpath(root, action.path)
	local named = target(action.path)
	if action.kind == "delete" then
		if vim.uv.fs_stat(file) then
			local removed = svn(root, { "rm", "--force", "--", named })
			assert(removed.code == 0, removed.stderr)
		end
		return
	end
	local info = svn(root, { "status", "--xml", "--depth", "empty", "--", named })
	if info.stdout:match('item="deleted"') then
		svn(root, { "revert", "--", named }) -- scheduled for deletion: take that back before writing
	end
	put(file, action.result)
	local versioned = svn(root, { "info", "--", named })
	if versioned.code ~= 0 then
		local added = svn(root, { "add", "--force", "--parents", "--", named })
		assert(added.code == 0, added.stderr)
	end
end

--- Opens the merge view for one conflicted file after the other; done(resolved_all) runs at the end
local function resolve(root, stash, conflicts, index, unresolved, done)
	local action = conflicts[index]
	if not action then
		return done(unresolved == 0)
	end
	require("core.vcs").open_three_way({
		name = vim.fs.basename(action.path),
		base = action.base or "",
		mine = action.mine,
		theirs = action.theirs,
		marked = action.marked,
		ours_label = "working copy",
		theirs_label = "stash: " .. stash.message,
		finish = function(result, resolved)
			local content = read(result)
			-- the editor ends the file with a newline, which neither side had
			if action.mine:sub(-1) ~= "\n" and action.theirs:sub(-1) ~= "\n" then
				content = content:gsub("\r?\n$", "")
			end
			put(vim.fs.joinpath(root, action.path), content)
			-- after the view has closed
			vim.defer_fn(function()
				vim.cmd("checktime")
				resolve(root, stash, conflicts, index + 1, unresolved + (resolved and 0 or 1), done)
			end, 200)
		end,
		discard = function()
			vim.notify(
				("%d file(s) of the stash are not merged yet, starting with %s. The stash is kept, apply it again to continue."):format(
					#conflicts - index + 1,
					action.path
				),
				vim.log.levels.WARN,
				{ title = "svn stash" }
			)
		end,
	})
end

local function apply(root, stash, drop)
	local unsaved = unsaved_buffer(root)
	if unsaved then
		return fail("Save or discard the changes in " .. unsaved .. " first")
	end
	-- stashes from before the merge support have nothing to merge from
	local actions = {}
	if stash.merge and vim.fn.executable("git") == 1 then
		actions = plan(root, stash)
		if not actions then
			return
		end
	end
	local handled, conflicts = {}, {}
	for _, action in ipairs(actions) do
		handled[action.path] = true
		if action.kind == "conflict" then
			table.insert(conflicts, action)
		end
	end

	local trial = svn(root, patch_command(stash, true))
	if trial.code ~= 0 then
		return fail("svn patch failed: " .. vim.trim(trial.stderr or ""))
	end
	local expected = problems(trial.stdout, handled)
	if #expected > 0 then
		local question = "The stash does not apply cleanly:\n" .. table.concat(expected, "\n", 1, math.min(#expected, 10))
		if vim.fn.confirm(question .. "\nApply anyway? The stash is kept.", "&Yes\n&No", 2) ~= 1 then
			return
		end
	end
	-- the files about to be merged, as they were
	for _, action in ipairs(actions) do
		if action.mine then
			put(vim.fs.joinpath(stash.folder, "before-apply", action.path), action.mine)
		end
	end
	local result = svn(root, patch_command(stash))
	vim.cmd("checktime")
	if result.code ~= 0 then
		return fail("svn patch failed, the stash is kept: " .. vim.trim(result.stderr or ""))
	end
	local found = problems(result.stdout, handled)

	for _, action in ipairs(actions) do
		local ok, err = pcall(carry_out, root, action)
		if not ok then
			return fail(
				("Could not merge %s, the stash is kept in %s\n%s"):format(action.path, stash.folder, tostring(err))
			)
		end
		-- what svn patch rejected is merged now; a rejected property is still worth keeping
		if not table.concat(found, "\n"):find(action.path, 1, true) then
			local file = vim.fs.joinpath(root, action.path)
			for _, reject in ipairs(vim.fn.glob(vim.fn.escape(file, "[]*?{}\\") .. "*.svnpatch.rej", true, true)) do
				vim.fn.delete(reject)
			end
		end
	end
	vim.cmd("checktime")

	local function done(resolved_all)
		if #found > 0 or not resolved_all then
			local reason = #found > 0
					and ("Applied with problems. Look for *.svnpatch.rej files; full copies of your files are in " .. vim.fs.joinpath(
						stash.folder,
						"files"
					) .. "\n" .. table.concat(found, "\n"))
				or "Applied, with conflicts left unresolved"
			return vim.notify(reason .. "\nThe stash is kept.", vim.log.levels.WARN, { title = "svn stash" })
		end
		if drop then
			vim.fn.delete(stash.folder, "rf")
		end
		vim.notify(
			(drop and "Popped: " or "Applied: ") .. stash.message,
			vim.log.levels.INFO,
			{ title = "svn stash" }
		)
	end

	if #conflicts > 0 then
		vim.notify(
			("%d file(s) to merge. <leader>ma applies a file, <leader>mc stops."):format(#conflicts),
			vim.log.levels.INFO,
			{ title = "svn stash" }
		)
	end
	resolve(root, stash, conflicts, 1, 0, done)
end

--- <leader>gzl: the stashes of this working copy. <CR> applies one and keeps it, p applies and removes it (pop),
--- d deletes it.
function M.list()
	local root = working_copy()
	if not root then
		return
	end
	local stashes = list(root)
	if #stashes == 0 then
		return vim.notify("No stashes for " .. root, vim.log.levels.INFO, { title = "svn stash" })
	end

	local actions = require("telescope.actions")
	local action_state = require("telescope.actions.state")
	local function finder()
		return require("telescope.finders").new_table({
			results = list(root),
			entry_maker = function(stash)
				local text = ("%s  %s  (%d, %s)"):format(stash.date, stash.message, stash.files, stash.branch)
				return { value = stash, display = text, ordinal = text }
			end,
		})
	end

	require("telescope.pickers")
		.new({}, {
			prompt_title = "SVN stashes  (<CR> apply, p pop, d drop)",
			sorting_strategy = "ascending",
			layout_config = { prompt_position = "top" },
			finder = finder(),
			sorter = require("telescope.config").values.generic_sorter({}),
			previewer = require("telescope.previewers").new_buffer_previewer({
				title = "patch",
				define_preview = function(self, entry)
					vim.api.nvim_buf_set_lines(self.state.bufnr, 0, -1, false, vim.fn.readfile(entry.value.patch))
					vim.bo[self.state.bufnr].filetype = "diff"
				end,
			}),
			attach_mappings = function(prompt_bufnr, map)
				local function use(drop)
					return function()
						local entry = action_state.get_selected_entry()
						actions.close(prompt_bufnr)
						if entry then
							apply(root, entry.value, drop)
						end
					end
				end
				actions.select_default:replace(use(false))
				map("n", "p", use(true))
				map("n", "d", function()
					local entry = action_state.get_selected_entry()
					if not entry then
						return
					end
					if vim.fn.confirm("Delete the stash '" .. entry.value.message .. "'?", "&Yes\n&No", 2) == 1 then
						vim.fn.delete(entry.value.folder, "rf")
						action_state.get_current_picker(prompt_bufnr):refresh(finder(), { reset_prompt = false })
					end
				end)
				return true
			end,
		})
		:find()
end

return M
