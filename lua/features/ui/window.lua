-- Volt window plumbing.
--
-- Volt draws into a buffer; it does not create windows. This module owns the
-- parts every volt surface needs: a float (optionally with a dim backdrop), a
-- highlight namespace per window, and the render cycle (gen_data, size the
-- buffer, redraw).
--
-- Slot panels reuse `panel()`: they already own a window, so only the namespace
-- and the render cycle apply.

NVUi = {}

---@class NVUiHandle
---@field buf BufID
---@field win WinID
---@field ns integer
---@field xpad integer
---@field backdrop? WinID
---@field source? WinID

--- Render a volt layout into a handle. Returns the height in rows.
---@param handle NVUiHandle
---@param layout table
---@param width integer
---@return integer height
function NVUi.render(handle, layout, width)
  local volt = require 'volt'
  local volt_state = require 'volt.state'

  pcall(require, 'volt.highlights')
  volt.gen_data { { buf = handle.buf, layout = layout, xpad = handle.xpad, ns = handle.ns } }

  local height = math.max(1, volt_state[handle.buf].h)
  vim.bo[handle.buf].modifiable = true
  volt.set_empty_lines(handle.buf, height, width)
  vim.bo[handle.buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(handle.buf, handle.ns, 0, -1)
  volt.redraw(handle.buf, 'all')

  return height
end

--- Backdrop opacity shared by our floats, snacks, Lazy and Mason: black at
--- this winblend (higher is lighter).
NVUi.BACKDROP_BLEND = 70

--- Render a standard top strip (`NvTabStrip`) with an optional icon, title,
--- dimmed subtitle, and right-aligned key hints that drop from the right when
--- the window is narrow.
---@param win WinID
---@param opts { icon?: string, title?: string, subtitle?: string, hints?: { [1]: string, [2]: string }[], title_hl?: string }
---@return string
function NVUi.winbar(win, opts)
  opts = opts or {}
  local function esc(s)
    return tostring(s):gsub('%%', '%%%%')
  end
  local function width(str)
    if not (win and vim.api.nvim_win_is_valid(win)) then
      return #str
    end
    return vim.api.nvim_eval_statusline(str, { winid = win, maxwidth = 1000 }).width
  end
  local left = { '%#NvTabStrip# ' }
  if opts.icon and opts.icon ~= '' then
    left[#left + 1] = '%#NvIcon#' .. opts.icon .. ' '
  end
  if opts.title and opts.title ~= '' then
    left[#left + 1] = ('%%#%s#%s%%#NvTabStrip#'):format(opts.title_hl or 'NvTabActive', esc(opts.title))
  end
  local left_str = table.concat(left)
  local hints = {}
  for _, h in ipairs(opts.hints or {}) do
    hints[#hints + 1] = (' %%#NvKey# %s %%#NvMuted# %s '):format(esc(h[1]), esc(h[2]))
  end
  local win_w = (win and vim.api.nvim_win_is_valid(win)) and vim.api.nvim_win_get_width(win) or 120
  local room = win_w - width(left_str) - 1
  local sub = opts.subtitle and opts.subtitle ~= '' and opts.subtitle or nil
  local keep = sub and (math.min(16, vim.fn.strchars(sub)) + 3) or 0
  while #hints > 1 and width(table.concat(hints)) + keep > room do
    hints[#hints] = nil
  end
  local sub_str = ''
  if sub then
    local max = math.max(0, math.min(40, room - width(table.concat(hints)) - 3))
    if vim.fn.strchars(sub) > max then
      sub = max > 1 and (vim.fn.strcharpart(sub, 0, max - 1) .. '…') or ''
    end
    if sub ~= '' then
      sub_str = '  %#NvDim#' .. esc(sub)
    end
  end
  local bar = left_str .. sub_str .. '%#NvTabStrip#%=' .. table.concat(hints)
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_set_option_value, 'winbar', bar, { win = win })
  end
  return bar
end

--- Open floats by window, so the close key can close any of them through
--- its owner (`handle.on_close`, e.g. a dashboard stopping its timer).
---@type table<integer, NVUiHandle>
NVUi.handles = NVUi.handles or {}

--- Close the float `win` if it is one of ours. True when handled.
---@param win integer
function NVUi.close_win(win)
  local handle = NVUi.handles[win]
  if not handle then
    return false
  end
  if handle.on_close then
    handle.on_close()
  else
    NVUi.close(handle)
  end
  return true
end

--- Create a float that volt can draw into.
---@param opts? { border?: string, zindex?: integer, xpad?: integer, backdrop?: boolean, source?: WinID, enter?: boolean }
---@return NVUiHandle
function NVUi.float(opts)
  opts = opts or {}
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = 'nofile'
  vim.bo[buf].bufhidden = 'wipe'
  vim.bo[buf].swapfile = false

  local ns = vim.api.nvim_create_namespace 'nvui-float'
  local handle = { buf = buf, ns = ns, xpad = opts.xpad or 2, source = opts.source }

  if opts.backdrop ~= false then
    local dim = vim.api.nvim_create_buf(false, true)
    vim.bo[dim].bufhidden = 'wipe'
    handle.backdrop = vim.api.nvim_open_win(dim, false, {
      relative = 'editor',
      row = 0,
      col = 0,
      width = vim.o.columns,
      -- Everything above the statusline ('cmdheight' is 0).
      height = vim.o.lines - 1 - vim.o.cmdheight,
      focusable = false,
      style = 'minimal',
      border = 'none',
      zindex = (opts.zindex or 60) - 10,
    })
    -- One dim for every modal surface (snacks, Lazy, Mason use the same).
    vim.wo[handle.backdrop].winblend = NVUi.BACKDROP_BLEND
    vim.wo[handle.backdrop].winhighlight = 'Normal:NvBackdrop'
  end

  handle.win = vim.api.nvim_open_win(buf, opts.enter or false, {
    relative = 'editor',
    row = 0,
    col = 0,
    width = 1,
    height = 1,
    style = 'minimal',
    border = opts.border or 'solid',
    zindex = opts.zindex or 60,
  })
  -- No window-local highlight namespace: an empty namespace leaves `Normal`
  -- undefined for the window, so floats paint no background and whatever is
  -- behind them (a dimmed backdrop) shows through.
  -- Raised surface; the border is the surface colour, so it only pads.
  vim.wo[handle.win].winhighlight = 'Normal:NvRaised,NormalNC:NvRaised,FloatBorder:NvRaisedBorder,EndOfBuffer:NvRaised'
  NVUi.handles[handle.win] = handle

  if opts.enter then
    -- Opening from insert mode (a prompt, a grug-far field) must not leave the
    -- float in insert mode, where its normal-mode keys do nothing.
    vim.cmd 'stopinsert'
  end

  -- A float closed outside this module (`:q`, `<C-w>c`, a plugin) must take its
  -- backdrop with it, or the editor stays dimmed with nothing on top.
  local group = vim.api.nvim_create_augroup('nvui-float-' .. handle.win, { clear = true })
  vim.api.nvim_create_autocmd('WinClosed', {
    group = group,
    callback = function(ev)
      if ev.win ~= handle.win then
        return
      end
      if handle.backdrop and vim.api.nvim_win_is_valid(handle.backdrop) then
        pcall(vim.api.nvim_win_close, handle.backdrop, true)
      end
      handle.backdrop = nil
      NVUi.handles[handle.win] = nil
      pcall(vim.api.nvim_del_augroup_by_id, group)
    end,
  })

  return handle
end

--- Place and size a float after rendering.
---@param handle NVUiHandle
---@param width integer
---@param height integer
---@param pos { row: integer, col: integer, relative?: string, win?: WinID }
function NVUi.resize(handle, width, height, pos)
  vim.api.nvim_win_set_config(handle.win, {
    relative = pos.relative or 'editor',
    win = pos.win,
    row = pos.row,
    col = pos.col,
    width = width,
    height = height,
  })
end

--- Adopt an existing window (a slot) for volt drawing.
---@param win WinID
---@param opts? { xpad?: integer }
---@return NVUiHandle
function NVUi.panel(win, opts)
  opts = opts or {}
  local buf = vim.api.nvim_win_get_buf(win)
  local ns = vim.api.nvim_create_namespace 'nvui-panel'
  vim.wo[win].list = false
  return { buf = buf, win = win, ns = ns, xpad = opts.xpad or 1 }
end

--- Close a float and its backdrop. Panels are left alone: the window belongs to
--- the slot manager.
---@param handle NVUiHandle
function NVUi.close(handle)
  if handle.win and vim.api.nvim_win_is_valid(handle.win) then
    pcall(vim.api.nvim_win_close, handle.win, true)
  end
  if handle.backdrop and vim.api.nvim_win_is_valid(handle.backdrop) then
    pcall(vim.api.nvim_win_close, handle.backdrop, true)
  end
end

return NVUi
