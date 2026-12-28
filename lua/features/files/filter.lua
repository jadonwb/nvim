-- Live floating filter input (Yazi-style).
--
-- Shared by the Fyler tree sidebar (recursive tree filter) and the Miller
-- column explorer (active-column filter). Opens a small raised input box over
-- the target window, firing `on_change(query)` on every keystroke.

local M = {}

---@class NVFilterOpts
---@field win WinID?            anchor window (defaults to current window)
---@field initial? string       starting query text
---@field title? string         float title (defaults to ' Filter ')
---@field on_change fun(query: string)
---@field on_confirm? fun(query: string)
---@field on_cancel? fun()

---@param opts NVFilterOpts
function M.open(opts)
  local anchor = (opts.win and vim.api.nvim_win_is_valid(opts.win)) and opts.win or vim.api.nvim_get_current_win()
  local win_w = vim.api.nvim_win_get_width(anchor)
  local width = math.max(10, math.min(44, math.max(10, win_w - 4)))
  local col = math.max(0, math.floor((win_w - width - 2) / 2))

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = 'nvfilter'

  local initial = (opts.initial or ''):gsub('[\r\n]', '')
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { initial })

  local win = vim.api.nvim_open_win(buf, true, {
    relative = 'win',
    win = anchor,
    row = 1,
    col = col,
    width = width,
    height = 1,
    style = 'minimal',
    border = 'solid',
    title = { { opts.title or ' 󰈲 Filter ', 'NvPopupTitle' } },
    title_pos = 'center',
    zindex = 90,
  })
  vim.wo[win].winhighlight = 'Normal:NvRaised,NormalNC:NvRaised,FloatBorder:NvRaisedBorder,FloatTitle:NvPopupTitle,EndOfBuffer:NvRaised'
  vim.wo[win].wrap = false

  local group_name = 'NVFilterPopup_' .. buf
  local group = vim.api.nvim_create_augroup(group_name, { clear = true })
  local closed = false
  local function close(restore_focus)
    if closed then
      return
    end
    closed = true
    pcall(vim.api.nvim_del_augroup_by_id, group)
    vim.cmd 'stopinsert'
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if restore_focus and vim.api.nvim_win_is_valid(anchor) then
      pcall(vim.api.nvim_set_current_win, anchor)
    end
  end

  local function query()
    if not vim.api.nvim_buf_is_valid(buf) then
      return ''
    end
    return vim.trim(vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or '')
  end

  vim.api.nvim_create_autocmd({ 'TextChangedI', 'TextChanged' }, {
    group = group,
    buffer = buf,
    callback = function()
      if not closed and opts.on_change then
        opts.on_change(query())
      end
    end,
  })
  vim.api.nvim_create_autocmd('WinLeave', {
    group = group,
    buffer = buf,
    once = true,
    callback = function()
      if not closed then
        close(false)
        if opts.on_cancel then
          opts.on_cancel()
        end
      end
    end,
  })

  local function confirm()
    local q = query()
    close(true)
    if opts.on_confirm then
      opts.on_confirm(q)
    end
  end

  local function cancel()
    close(true)
    if opts.on_cancel then
      opts.on_cancel()
    end
  end

  vim.keymap.set({ 'i', 'n' }, '<CR>', confirm, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set({ 'i', 'n' }, '<Esc>', cancel, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set({ 'i', 'n' }, '<C-c>', cancel, { buffer = buf, nowait = true, silent = true })
  vim.keymap.set({ 'i', 'n' }, '<M-w>', cancel, { buffer = buf, nowait = true, silent = true })

  vim.api.nvim_win_set_cursor(win, { 1, #initial })
  vim.cmd 'startinsert!'
end

return M
