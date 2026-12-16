require("core.options") -- Load general options
require("core.keymaps") -- Load general keymaps
require("core.terminal").setup() -- Floating, numbered terminals
require("core.diff_highlights") -- IntelliJ style diff colors
require("core.snippets") -- Custom code snippets
require("core.title").setup() -- terminal tab title: project · file
require("core.whitespace").setup() -- <leader>tw: color all whitespace
require("core.svn_signs").setup() -- gitsigns-like change signs and hunk keys in Subversion working copies
require("core.postman").setup() -- :PostmanImport, Postman exports to .http and .env files

require("core.platform").setup_dependency_check() -- Adds :DepsCheck to report missing external tools

-- Set up the Lazy plugin manager
local lazypath = require("core.platform").data("lazy", "lazy.nvim")
if not (vim.uv or vim.loop).fs_stat(lazypath) then
	local lazyrepo = "https://github.com/folke/lazy.nvim.git"
	local out = vim.fn.system({ "git", "clone", "--filter=blob:none", "--branch=stable", lazyrepo, lazypath })
	if vim.v.shell_error ~= 0 then
		error("Error cloning lazy.nvim:\n" .. out)
	end
end
vim.opt.rtp:prepend(lazypath)

-- Set up plugins
require("lazy").setup({
	require("plugins.neotree"),
	require("plugins.colortheme"),
	require("plugins.bufferline"),
	require("plugins.lualine"),
	require("plugins.treesitter"),
	require("plugins.telescope"),
	require("plugins.lsp"),
	require("plugins.lazygit"),
	require("plugins.debugger"),
	require("plugins.autocompletion"),
	require("plugins.copilot"),
	require("plugins.formatting"),
	require("plugins.gitsigns"),
	require("plugins.alpha"),
	require("plugins.indent-blankline"),
	require("plugins.fugitive"),
	require("plugins.flog"),
	require("plugins.merge"),
	require("plugins.misc"),
	require("plugins.comment"),
	require("plugins.database"),
	require("plugins.conjure"),
	require("plugins.neotest"),
	require("plugins.java"),
	require("plugins.harpoon"),
	require("plugins.paredit"),
	require("plugins.markdown"),
	require("plugins.better-escape"),
	require("plugins.autotag"),
	require("plugins.grug-far"),
	require("plugins.rest"),
}, {
	-- luarocks support bootstraps hererocks, which compiles Lua and needs a C compiler
	rocks = { enabled = require("core.platform").has_c_compiler() },
})
-- The line beneath this is called `modeline`. See `:help modeline`
-- vim: ts=2 sts=2 sw=2 et
