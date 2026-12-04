return {
  {
    'jadonwb/render-markdown.nvim',
    branch = 'custom',
    dev = true,
    ft = 'markdown',
    keys = {
      {
        '<leader>mt',
        function()
          require('render-markdown.table').enter_at_cursor(0, 0)
        end,
        ft = 'markdown',
        desc = 'Enter table mode',
      },
    },
    cond = function()
      return require('config.profile').wants 'markdown'
    end,
    opts = function()
      return {
        heading = {
          sign = false,
          width = 'block',
          min_width = 85,
          border = true,
          border_virtual = true,
          icons = {
            '█' .. ' ',
            '██' .. ' ',
            '███' .. ' ',
            '████' .. ' ',
            '█████' .. ' ',
            '██████' .. ' ',
          },
        },
        indent = {
          enabled = true,
          skip_level = 2,
        },
        -- checkbox = {
        --   enabled = false,
        -- },
        code = {
          sign = false,
          width = 'block',
          border = 'thick',
          language_name = false,
          language_left = '',
          language_border = ' ',
          language_right = '',
          left_pad = 2,
          right_pad = 2,
        },
        render_modes = true,
        -- Keep wrapped table rows rendered on the cursor row in normal mode;
        -- entering insert mode unwraps the row at the exact cursor position.
        win_options = {
          concealcursor = { rendered = 'n' },
        },
        anti_conceal = {
          ignore = {
            code_background = true,
            indent = true,
            sign = false,
            virtual_lines = true,
            head_background = true,
            table_border = { 'n' },
          },
        },
        dash = {
          width = 85,
        },
        pipe_table = {
          enabled = true,
          grid = true,
          interactive = true,
          cell = 'fit',
          max_table_width = 80,
          alignment_indicator = '┅',
        },
      }
    end,
    config = function(_, opts)
      require('render-markdown').setup(opts)
    end,
  },
}
