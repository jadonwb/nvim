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
      watch = true,
      delete = { wipe = true, recursive = true },
      keymaps = {
        ['<C-h>'] = false,
        ['<C-j>'] = false,
        ['<C-k>'] = false,
        ['<C-l>'] = false,
        ['<C-s>'] = false,
        ['<C-t>'] = false,
        ['<C-p>'] = false,
        ['<C-c>'] = false,
        ['<CR>'] = false,
        ['-'] = false,
        ['_'] = false,
        ['`'] = false,
        ['g~'] = false,
        ['gs'] = false,
        ['gx'] = false,
        ['gy'] = false,
        ['g.'] = false,
        ['g?'] = false,
        ['q'] = false,
      },
      hidden = {
        enabled = true,
        patterns = { '^%.' },
        -- Miller has its own parent column; never render Canola's `../` row.
        always = { '^%.%.$' },
      },
      win = {
        -- Reserve the left bar for Miller selection/staging blocks.
        signcolumn = 'yes:1',
      },
    }
  end,
}
