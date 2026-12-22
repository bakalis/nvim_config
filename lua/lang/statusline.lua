-- The Java segments of the statusline (core/statusline.lua joins them into one component, and only the ones that have
-- something to show appear). All of them are for Java buffers; each module keeps its own text:
--   JDK of the project            lang/jdk.lua
--   chosen Spring profiles        lang/spring.lua
--   Maven skip tests mode         lang/maven.lua       (only while skipping)
--   tests with neotest-java's     lang/surefire.lua    (only when the pom's configuration is switched off)
--   own options
local M = {}

local function is_java()
	return vim.bo.filetype == "java"
end

--- A segment that asks `module.statusline()` of a lang module. The module is only loaded when it is needed.
local function segment(module, order)
	return {
		order = order,
		cond = is_java,
		text = function()
			local ok, loaded = pcall(require, module)
			return ok and loaded.statusline() or nil
		end,
	}
end

function M.setup()
	local statusline = require("core.statusline")
	statusline.register("jdk", segment("lang.jdk", 30))
	statusline.register("spring", segment("lang.spring", 31))
	statusline.register("maven-skip", segment("lang.maven", 32))
	statusline.register("test-mode", segment("lang.surefire", 33))
end

return M
