-- canola.nvim: filesystem-as-buffer engine (oil.nvim fork with built-in git status).
--
-- Used as the center column engine for the native Miller column explorer
-- (`features/miller.lua`). Standalone `-` is disabled so it never replaces
-- the main editing window accidentally.
return {
  'barrettruth/canola.nvim',
  branch = 'canola',
  dependencies = { 'nvim-mini/mini.icons' },
  cmd = 'Canola',
  cond = function()
    return require('config.profile').wants 'picker'
  end,
  init = function()
    vim.g.canola = {
      default_file_explorer = false,
      save = false,
      delete = { wipe = false, recursive = true },
      keymaps = {
        ['<C-h>'] = false,
        ['<C-j>'] = false,
        ['<C-k>'] = false,
        ['<C-l>'] = false,
        ['<C-s>'] = false,
        ['<C-t>'] = false,
        ['<C-p>'] = false,
        ['<C-c>'] = false,
        ['q'] = false,
      },
      hidden = {
        enabled = true,
        patterns = { '^%.' },
        always = {},
      },
    }
  end,
}
