-- blink.cmp: completion in buffers and on the command line.
--
-- Look: NvChad's borderless menu — raised surface, invisible padding border,
-- kind icon + label + kind name. On the command line the menu opens below
-- the floating prompt (features/ui/ui2.lua).

local WINHL = 'Normal:NvRaised,FloatBorder:NvRaisedBorder,CursorLine:NvCursorLine,Search:None'

local NVBlink = {
  'saghen/blink.cmp',
  -- v2 needs blink.lib; stay on the stable v1 line.
  version = '1.*',
  event = { 'InsertEnter', 'CmdlineEnter' },
  cond = function()
    return require('config.profile').wants 'completion'
  end,
  dependencies = {
    { 'xzbdmw/colorful-menu.nvim', opts = {} },
  },
  opts = {
    sources = {},
    cmdline = {
      enabled = true,
      -- Explicit cmdline maps: <Left>/<Right>/<Home>/<End> stay cursor movement,
      -- <Up>/<Down> stay command history, and <CR> executes (preserving
      -- NVEditing's :q/:wq/:bd/:qa command router).
      keymap = {
        preset = 'none',
        ['<C-space>'] = { 'show', 'fallback' },
        ['<C-e>'] = { 'cancel', 'fallback' },
        ['<C-y>'] = { 'select_and_accept', 'fallback' },
        ['<Tab>'] = { 'show_and_insert_or_accept_single', 'select_next' },
        ['<S-Tab>'] = {
          function(cmp)
            return cmp.show_and_insert_or_accept_single { initial_selected_item_idx = -1 }
          end,
          'select_prev',
        },
        ['<C-n>'] = { 'select_next', 'fallback' },
        ['<C-p>'] = { 'select_prev', 'fallback' },
      },
      completion = {
        menu = {
          auto_show = function()
            return vim.fn.getcmdtype() == ':'
          end,
        },
        list = { selection = { preselect = false } },
      },
    },
    completion = {
      list = { selection = { preselect = false } },
      documentation = {
        auto_show = false,
        window = { border = 'padded', winhighlight = WINHL },
      },
      ghost_text = { enabled = false },
      menu = {
        border = 'padded',
        scrollbar = false,
        winhighlight = WINHL,
        -- Screen position of the floating command line's cursor, so the menu
        -- opens beneath the prompt.
        cmdline_position = function()
          if NVCmdlinePos then
            local pos = NVCmdlinePos()
            if pos then
              return pos
            end
          end
          return { vim.o.lines - 1, 0 }
        end,
        direction_priority = function()
          if vim.api.nvim_get_mode().mode == 'c' and NVCmdlinePos and NVCmdlinePos() then
            return { 's', 'n' }
          end
          return { 's', 'n' }
        end,
        draw = {
          padding = 1,
          columns = { { 'kind_icon' }, { 'label', gap = 1 }, { 'kind' } },
          components = {
            label = {
              -- Cap the label so long signatures read as truncated, not cut.
              width = {
                max = function()
                  local width = vim.o.columns
                  local win = vim.api.nvim_get_current_win()
                  if vim.bo[vim.api.nvim_get_current_buf()].filetype ~= 'blink-cmp-menu' then
                    width = vim.api.nvim_win_get_width(win)
                  end
                  return math.max(16, width - 30)
                end,
              },
              ellipsis = true,
              text = function(ctx)
                return require('colorful-menu').blink_components_text(ctx)
              end,
              highlight = function(ctx)
                return require('colorful-menu').blink_components_highlight(ctx)
              end,
            },
          },
        },
      },
    },
    -- Signature help while typing: the active parameter is highlighted as
    -- you fill the call in. Same surface as the completion menu.
    signature = {
      enabled = true,
      window = { border = 'padded', winhighlight = WINHL, show_documentation = false },
    },
    -- Explicit insert-mode maps (no preset). <C-k> stays free for window-up
    -- (NVKeymaps.window_move.up); signature help auto-shows while typing and
    -- K / gK cover normal mode. Doc scrolling shares NVKeymaps.scroll_ctx
    -- (<A-k> / <A-j>) with picker previews.
    keymap = {
      preset = 'none',
      ['<C-space>'] = { 'show', 'show_documentation', 'hide_documentation' },
      ['<C-e>'] = { 'cancel', 'fallback' },
      ['<CR>'] = { 'accept', 'fallback' },
      ['<C-y>'] = { 'select_and_accept', 'fallback' },
      ['<Up>'] = { 'select_prev', 'fallback' },
      ['<Down>'] = { 'select_next', 'fallback' },
      ['<C-p>'] = { 'select_prev', 'fallback_to_mappings' },
      ['<C-n>'] = { 'select_next', 'fallback_to_mappings' },
      ['<Tab>'] = { 'select_next', 'snippet_forward', 'fallback' },
      ['<S-Tab>'] = { 'select_prev', 'snippet_backward', 'fallback' },
      [NVKeymaps.scroll_ctx.up] = { 'scroll_documentation_up', 'fallback' },
      [NVKeymaps.scroll_ctx.down] = { 'scroll_documentation_down', 'fallback' },
    },
  },
}

return { NVBlink }
