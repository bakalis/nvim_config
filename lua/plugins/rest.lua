-- HTTP client for .http files: `:Rest run` sends the request under the cursor and shows the response in
-- a split (H / L switch between response, request, headers, cookies and statistics). Options go in vim.g.rest_nvim.
-- Scripts are JavaScript, run sandboxed by lua/rest-nvim/script/javascript.lua, or unrestricted Lua
-- when marked `# @lang=lua`.
--
-- Upstream installs the dependencies with luarocks, which fails to build the "http" treesitter grammar
-- here (and needs Python and a C toolchain on Windows). They are plain plugins instead, and the grammar
-- is installed by nvim-treesitter (see plugins/treesitter.lua).

-- A pure Lua library whose modules sit in the repository root rather than under lua/
local function lua_library(repo)
	return {
		repo,
		lazy = true,
		build = false,
		init = function(plugin)
			package.path = package.path .. ";" .. plugin.dir .. "/?.lua"
		end,
	}
end

return {
	"rest-nvim/rest.nvim",
	build = false, -- no luarocks
	ft = "http",
	cmd = "Rest",
	dependencies = {
		"nvim-neotest/nvim-nio",
		"j-hui/fidget.nvim",
		lua_library("lunarmodules/lua-mimetypes"),
		lua_library("manoelcampos/xml2lua"),
	},
	config = function()
		-- a "Request" tab in the result pane; first, before rest-nvim.request creates the pane
		require("rest-nvim.request_pane").setup()

		-- rest.nvim cannot send multipart/form-data (file uploads) itself
		require("rest-nvim.multipart").setup()

		-- upstream bug: `:Rest last` sends the request but never shows the response, because unlike
		-- `:Rest run` it does not run it inside an async task
		local request = require("rest-nvim.request")
		local run_last = request.run_last
		request.run_last = function()
			require("nio").run(run_last)
		end

		-- upstream bug: `:Rest curl yank` parses the request without the env file, so its {{variables}}
		-- come out empty. Load the file when the caller has not prepared the variables itself
		local parser = require("rest-nvim.parser")
		local parse = parser.parse
		parser.parse = function(node, source, ctx)
			if not ctx then
				ctx = require("rest-nvim.context").Context:new()
				if vim.b._rest_nvim_env_file then
					ctx:load_file(vim.b._rest_nvim_env_file)
				end
			end
			return parse(node, source, ctx)
		end

		-- {{name}} also finds what JavaScript scripts saved (rest-nvim/script/javascript.lua). Variables of
		-- the request, the .http file and the env file win over those, so a script cannot replace them
		local Context = require("rest-nvim.context").Context
		local resolve = Context.resolve
		Context.resolve = function(self, key)
			local saved = require("rest-nvim.script.javascript").globals[key]
			if saved and self.lv[key] == nil and self.vars[key] == nil then
				return saved
			end
			return resolve(self, key)
		end
	end,
	init = function()
		vim.api.nvim_create_autocmd("FileType", {
			group = vim.api.nvim_create_augroup("rest-keymaps", { clear = true }),
			pattern = "http",
			callback = function(ev)
				local function map(lhs, command, desc)
					vim.keymap.set("n", lhs, "<cmd>" .. command .. "<cr>", { buffer = ev.buf, desc = desc })
				end
				map("<leader>rr", "Rest run", "[R]est [R]un request under cursor")
				map("<leader>rl", "Rest last", "[R]est run [L]ast request")
				map("<leader>ro", "Rest open", "[R]est [O]pen result pane")
				map("<leader>rc", "Rest curl yank", "[R]est copy as [C]url")
				map("<leader>re", "lua require('rest-nvim.env_picker').select()", "[R]est select [E]nv file")
				map("<leader>th", "lua require('rest-nvim.values').toggle()", "[T]oggle variable values ([H]ints)")
			end,
		})

		-- response bodies are formatted with `gq`, which needs a formatter for their filetype
		vim.api.nvim_create_autocmd("FileType", {
			group = vim.api.nvim_create_augroup("rest-formatters", { clear = true }),
			pattern = "json",
			callback = function(ev)
				if require("core.platform").has("jq") then
					vim.bo[ev.buf].formatexpr = ""
					vim.bo[ev.buf].formatprg = "jq ."
				end
			end,
		})
	end,
}
