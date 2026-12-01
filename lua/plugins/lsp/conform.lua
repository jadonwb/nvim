-- Formatting. LazyVim used to declare conform and map <leader>cf; without a
-- distro both belong here.
return {
  {
    'stevearc/conform.nvim',
    cond = function()
      return require('config.profile').wants 'format'
    end,
    event = { 'BufWritePre' },
    -- Formatters are Mason tools. Mason (LSP-only) puts its bin on PATH; a
    -- host's editor without LSP still formats, so add it here too.
    init = function()
      local bin = vim.fn.stdpath 'data' .. '/mason/bin'
      local sep = vim.fn.has 'win32' == 1 and ';' or ':'
      if vim.uv.fs_stat(bin) and not vim.env.PATH:find(bin, 1, true) then
        vim.env.PATH = bin .. sep .. vim.env.PATH
      end
    end,
    keys = {
      {
        '<leader>cf',
        function()
          require('conform').format { async = true, lsp_format = 'fallback' }
        end,
        mode = { 'n', 'v' },
        desc = 'Format buffer',
      },
    },
    opts = function()
      return {
        default_format_opts = {
          lsp_format = 'fallback',
        },
        formatters = {
          prettier = {
            condition = function()
              return true
            end,
            require_cwd = false,
            prepend_args = {
              '--config',
              vim.fn.expand '~/.prettierrc.yaml',
              '--config-precedence',
              'prefer-file',
            },
          },
        },
        formatters_by_ft = require('config.extras').by_ft 'formatters',
      }
    end,
  },
}
