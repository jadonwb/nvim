return {
  {
    'folke/snacks.nvim',
    init = function()
      NVSnacksDashboard.setup()
      NVSLazygit.setup()
    end,
    opts = {
      explorer = { enabled = false },
      scroll = { enabled = false },
      notifier = { enabled = false },
      indent = {
        indent = { enabled = false },
        scope = { only_current = true },
        chunk = { enabled = true, only_current = true, char = { corner_top = '╭', corner_bottom = '╰' } },
      },
      input = { enabled = false },
      -- One modal dim everywhere: black at winblend 70 (NVUi.BACKDROP_BLEND;
      -- Lazy and Mason use the same).
      win = { backdrop = 70 },
      styles = {
        float = { backdrop = 70 },
        terminal = {
          wo = {
            winhighlight = 'Normal:Normal,WinBar:SnacksWinBar,WinBarNC:SnacksWinBarNC,FloatTitle:SnacksTitle,FloatFooter:SnacksFooter,WinSeparator:SnacksWinSeparator,FloatBorder:Border',
          },
        },
        notification = { border = NVBorders.padded },
        notification_history = {
          border = NVBorders.padded,
          keys = { [NVKeymaps.close] = 'close', ['<Esc>'] = 'close' },
        },
      },
    },
  },
}
