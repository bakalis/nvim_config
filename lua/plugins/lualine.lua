return {
  'nvim-lualine/lualine.nvim',
  config = function()
    local mode = {
      'mode',
      fmt = function(str)
        return ' ' .. str
        -- return ' ' .. str:sub(1, 1) -- displays only the first character of the mode
      end,
    }

    local filename = {
      'filename',
      file_status = true, -- displays file status (readonly status, modified status)
      path = 0, -- 0 = just filename, 1 = relative path, 2 = absolute path
    }

    local hide_in_width = function()
      return vim.fn.winwidth(0) > 100
    end

    local diagnostics = {
      'diagnostics',
      sources = { 'nvim_diagnostic' },
      sections = { 'error', 'warn' },
      symbols = { error = ' ', warn = ' ', info = ' ', hint = ' ' },
      colored = false,
      update_in_insert = false,
      always_visible = false,
      cond = hide_in_width,
    }

    local diff = {
      'diff',
      colored = false,
      symbols = { added = ' ', modified = ' ', removed = ' ' }, -- changes diff symbols
      cond = hide_in_width,
    }

    require('lualine').setup {
      options = {
        icons_enabled = true,
        theme = 'auto', -- Follows the active colorscheme
        -- Some useful glyphs:
        -- https://www.nerdfonts.com/cheat-sheet
        --        
        section_separators = { left = '', right = '' },
        component_separators = { left = '', right = '' },
        disabled_filetypes = { 'alpha', 'neo-tree' },
        always_divide_middle = true,
      },
      sections = {
        lualine_a = { mode },
        lualine_b = { 'branch' },
        lualine_c = { filename },
        lualine_x = {
          diagnostics,
          diff,
          -- project JDK in Java buffers (lang/jdk.lua)
          {
            function()
              local ok, jdk = pcall(require, 'lang.jdk')
              return ok and jdk.statusline() or ''
            end,
            cond = function()
              return vim.bo.filetype == 'java'
            end,
          },
          -- Maven skip tests mode (lang/maven.lua)
          {
            function()
              local ok, maven = pcall(require, 'lang.maven')
              return ok and maven.statusline() or ''
            end,
            cond = function()
              return vim.bo.filetype == 'java'
            end,
            color = { fg = '#e5c07b' },
          },
          -- tests run with the pom's surefire configuration or neotest-java's own options (lang/surefire.lua)
          {
            function()
              local ok, surefire = pcall(require, 'lang.surefire')
              return ok and surefire.statusline() or ''
            end,
            cond = function()
              return vim.bo.filetype == 'java'
            end,
            color = { fg = '#61afef' },
          },
          -- chosen Spring profiles (lang/spring.lua)
          {
            function()
              local ok, spring = pcall(require, 'lang.spring')
              return ok and spring.statusline() or ''
            end,
            cond = function()
              return vim.bo.filetype == 'java'
            end,
            color = { fg = '#98c379' },
          },
          { 'encoding', cond = hide_in_width },
          { 'filetype', cond = hide_in_width },
        },
        lualine_y = { 'location' },
        lualine_z = { 'progress' },
      },
      inactive_sections = {
        lualine_a = {},
        lualine_b = {},
        lualine_c = { { 'filename', path = 1 } },
        lualine_x = { { 'location', padding = 0 } },
        lualine_y = {},
        lualine_z = {},
      },
      tabline = {},
      extensions = { 'fugitive' },
    }
  end,
}
