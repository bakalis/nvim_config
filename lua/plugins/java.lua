return {
	{
		-- Started from ftplugin/java.lua, see lua/lang/java.lua
		"mfussenegger/nvim-jdtls",
		lazy = true,
		dependencies = { "mfussenegger/nvim-dap" },
		init = function()
			-- JAVA_HOME follows the project of the current buffer / working directory
			require("lang.jdk").setup()
			-- JDK, skip tests, Spring profiles and test mode as segments of the statusline (core/statusline.lua)
			require("lang.statusline").setup()
			require("lang.spring").setup()
			-- decompiled classes link back to their dependency in pom.xml (<leader>Ja)
			require("lang.dependency").setup()
			-- start jdtls when Neovim is opened in a Java project, before any Java file
			require("lang.autostart").setup()
			vim.api.nvim_create_user_command("MavenReload", function()
				require("lang.maven").reload()
			end, { desc = "Reload all Maven / Gradle projects in jdtls" })
		end,
		keys = {
			{
				"<leader>Mr",
				function()
					require("lang.maven").reload()
				end,
				desc = "Maven: Reload all projects",
			},
			{
				"<leader>Jj",
				function()
					require("lang.jdk").select()
				end,
				desc = "Java: Select JDK",
			},
			{
				"<leader>JS",
				function()
					require("lang.spring").select()
				end,
				desc = "Java: Spring profiles",
			},
			{
				"<leader>JL",
				function()
					require("lang.libraries").open()
				end,
				desc = "Java: External Libraries",
			},
			{
				"<leader>Jp",
				function()
					require("lang.services").toggle()
				end,
				desc = "Java: Services Panel",
			},
		},
	},
	{
		-- Spring Boot language server: beans, endpoints, application.yml completion
		"JavaHello/spring-boot.nvim",
		ft = { "java", "yaml", "jproperties" },
		dependencies = { "mfussenegger/nvim-jdtls" },
		opts = function()
			local platform = require("core.platform")
			-- The server needs Java 17 or newer. Without java_cmd it would start with $JAVA_HOME, the JDK picked for
			-- the project, so choosing JDK 8 or 11 left it unable to start ("Spring Boot LS is not ready")
			local runner = platform.runner_jdk(17)
			return {
				java_cmd = runner and platform.java_executable(runner.path) or nil,
				-- Only start in projects that actually depend on Spring Boot
				project_filter = function(root_dir)
					return require("spring_boot.util").has_spring_boot_dependency(root_dir)
				end,
			}
		end,
	},
	{
		-- Project explorer, goals, dependency analysis, archetypes
		"oclay1st/maven.nvim",
		cmd = { "Maven", "MavenInit", "MavenExec", "MavenFavorites" },
		dependencies = { "MunifTanjim/nui.nvim" },
		config = function()
			require("lang.jdk").apply()
			require("maven").setup({
				mvn_executable = require("core.platform").maven_executable(),
				default_arguments_view = { arguments = require("lang.maven").default_arguments() },
				projects_view = {
					custom_commands = {
						{
							name = "test-debug",
							description = "Run tests, waiting for a debugger on port 5005",
							cmd_args = { "-Dmaven.surefire.debug", "test" },
						},
					},
				},
			})
			require("lang.maven").setup()
		end,
		keys = {
			{
				"<leader>Ms",
				function()
					require("lang.maven").toggle("tests")
				end,
				desc = "Maven: Toggle skip tests (-DskipTests)",
			},
			{
				"<leader>MS",
				function()
					require("lang.maven").toggle("compile")
				end,
				desc = "Maven: Toggle skip test compilation (-Dmaven.test.skip)",
			},
			{
				"<leader>Mm",
				function()
					require("lang.jdk").apply()
					vim.cmd("Maven")
				end,
				desc = "Maven: Projects",
			},
			{
				"<leader>Mx",
				function()
					require("lang.jdk").apply()
					vim.cmd("MavenExec")
				end,
				desc = "Maven: Execute Goals",
			},
			{
				"<leader>Mf",
				function()
					require("lang.jdk").apply()
					vim.cmd("MavenFavorites")
				end,
				desc = "Maven: Favorites",
			},
			{
				"<leader>Mi",
				function()
					require("lang.jdk").apply()
					vim.cmd("MavenInit")
				end,
				desc = "Maven: New Project",
			},
			{
				"<leader>Mc",
				function()
					require("lang.maven").open_settings()
				end,
				desc = "Maven: Open user settings.xml (~/.m2)",
			},
			{
				"<leader>MC",
				function()
					require("lang.maven").open_settings(true)
				end,
				desc = "Maven: Open global settings.xml (installation)",
			},
		},
	},
}
