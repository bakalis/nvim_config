-- Gives the terminal window or tab a title for the project you are in: the Maven artifact name of the working
-- directory (when it has a pom.xml), otherwise the directory's name, after "Nvim - ". It stays the same whatever file is open and
-- changes only when you :cd elsewhere. Neovim sends the title itself with the standard escape sequence, which
-- iTerm2, Terminal.app, Windows Terminal, WezTerm, kitty, Alacritty, GNOME Terminal and tmux (with set-titles on)
-- all understand, so there is nothing per platform. When Neovim quits the old title returns.
local M = {}

local poms = {} -- pom path -> { mtime, artifact }

--- The artifactId of the pom.xml in `folder` (the project's own, not its parent's or a dependency's), or nil
local function maven_artifact(folder)
	local pom = vim.fs.joinpath(folder, "pom.xml")
	local stat = vim.uv.fs_stat(pom)
	if not stat then
		return nil
	end
	local cached = poms[pom]
	if cached and cached.mtime == stat.mtime.sec then
		return cached.artifact
	end
	local ok, lines = pcall(vim.fn.readfile, pom)
	local artifact
	if ok then
		local text = table.concat(lines, "\n")
		text = text:gsub("<!%-%-.-%-%->", ""):gsub("<parent>.-</parent>", "")
		artifact = vim.trim(text:match("<artifactId>%s*(.-)%s*</artifactId>") or "")
		if artifact == "" or artifact:find("${", 1, true) then
			artifact = nil
		end
	end
	poms[pom] = { mtime = stat.mtime.sec, artifact = artifact }
	return artifact
end

--- The title: "Nvim - " and the Maven artifact of the working directory when it has a pom.xml, otherwise its name.
--- It does not depend on the file being edited, only on the directory Neovim is in (it follows :cd).
function M.get()
	local dir = vim.fn.getcwd()
	return "Nvim - " .. (maven_artifact(dir) or vim.fs.basename(dir))
end

function M.setup()
	vim.o.title = true
	vim.o.titlestring = "%{v:lua.require'core.title'.get()}"
	vim.o.titlelen = 0 -- never cut it
	-- the title is evaluated on its own when the directory changes, nothing to refresh
end

return M
