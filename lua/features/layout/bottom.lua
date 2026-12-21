-- Bottom slot views: terminal and quickfix.
--
-- Terminal and quickfix occupy the same bottom slot space (one at a time),
-- but each is its own independent view with its own winbar and toggle:
--   `<C-/>`       toggle bottom terminal
--   `<leader>xx`  toggle quickfix list (features/quickfix.lua)
--
-- Closing either hides the bottom slot cleanly. The OpenCode prompt lives in
-- its own floating popup window (`features/opencode/prompt.lua`).

NVBottom = {}

require 'features.layout.terminals'

NVBottom.modes = { 'terminal', 'quickfix' }

local ICONS = { terminal = '\u{f018d}', quickfix = '\u{f0279}' }

local function count(mode)
  if mode == 'quickfix' then
    return vim.fn.getqflist({ size = 0 }).size
  elseif mode == 'terminal' and NVTerminals then
    return NVTerminals.count()
  end
  return 0
end

--- Single-purpose winbar for the active bottom view (no shared tab strip).
---@param win WinID
---@param mode string
function NVBottom.winbar(win, mode)
  local parts = { '%#NvTabStrip# ' }
  local label = mode:sub(1, 1):upper() .. mode:sub(2)
  local icon = ICONS[mode] or ''
  local n = count(mode)
  parts[#parts + 1] = ('%%#NvTabActive#%s %s%%#NvTabStrip#'):format(icon, label)
  if n > 0 then
    parts[#parts + 1] = ('%%#NvTabCount# %d%%#NvTabStrip#'):format(n)
  end
  parts[#parts + 1] = '  %='
  if mode == 'terminal' then
    if NVTerminals and NVTerminals.active then
      for _, t in ipairs(NVTerminals.list) do
        if t.buf == NVTerminals.active then
          parts[#parts + 1] = '%#NvDim#' .. NVTerminals.title(t):gsub('%%', '%%%%') .. '   '
        end
      end
    end
    parts[#parts + 1] = '%#NvKey# SPC tt %#NvMuted# pick  %#NvKey# SPC tn %#NvMuted# new  %#NvKey# C-/ %#NvMuted# hide '
  elseif mode == 'quickfix' then
    local title = vim.fn.getqflist({ title = 0 }).title or ''
    if title ~= '' then
      parts[#parts + 1] = '%#NvDim#' .. vim.fn.strcharpart(title, 0, 40):gsub('%%', '%%%%') .. '   '
    end
    parts[#parts + 1] = '%#NvKey# ]q [q %#NvMuted# next / prev  %#NvKey# < > %#NvMuted# older / newer  %#NvKey# SPC xx %#NvMuted# hide '
  end
  pcall(function()
    vim.wo[win].winbar = table.concat(parts)
  end)
end

-- Opened while the layout was off (focus mode, dashboard): closing it again
-- must not be remembered as "the user hid the bottom panel".
local transient = false

--- Show `mode` (`terminal` or `quickfix`) in the bottom slot.
---@param mode string
---@return boolean
function NVBottom.set(mode)
  if not vim.tbl_contains(NVBottom.modes, mode) then
    NVMessages.warn('NVBottom: unknown mode ' .. tostring(mode))
    return false
  end

  if not NVSlots.is_applied() then
    transient = true
  end
  NVSlots.ensure 'bottom'
  if not NVSlots.win 'bottom' then
    return false
  end

  return NVSlots.set_provider('bottom', mode)
end

--- Hide the bottom slot cleanly, returning focus to the editing area if inside it.
function NVBottom.hide()
  local win = NVSlots.win 'bottom'
  if not win then
    return
  end
  if vim.api.nvim_get_current_win() == win then
    vim.cmd 'stopinsert'
    local content = NVSlots.content_win()
    if content and vim.api.nvim_win_is_valid(content) then
      vim.api.nvim_set_current_win(content)
    end
  end
  if transient then
    transient = false
    NVSlots.remove 'bottom'
  else
    NVSlots.hide 'bottom'
  end
end

-- Quickfix and location lists belong in the bottom slot. A list window opened
-- anywhere else (`:copen`, `gO`'s table of contents, plugins) is closed and
-- its list shown in the bottom slot's quickfix view; a location list is copied
-- to the quickfix list so its entries still jump into the content window.
vim.api.nvim_create_autocmd('FileType', {
  pattern = 'qf',
  group = vim.api.nvim_create_augroup('NV bottom qf', { clear = true }),
  callback = function(ev)
    vim.schedule(function()
      if not (NVSlots and NVSlots.is_applied()) then
        return
      end
      local win = vim.fn.bufwinid(ev.buf)
      if win == -1 or NVSlots.slot_of_win(win) then
        return
      end
      local info = vim.fn.getwininfo(win)[1] or {}
      if info.loclist == 1 then
        local list = vim.fn.getloclist(win, { items = 0, title = 0 })
        vim.fn.setqflist({}, ' ', { items = list.items, title = list.title })
      end
      pcall(vim.api.nvim_win_close, win, false)
      NVBottom.set 'quickfix'
    end)
  end,
})

--- Redraw the bottom winbar (counts and titles change outside a mode switch).
function NVBottom.refresh_winbar()
  local win = NVSlots.win 'bottom'
  if win then
    NVBottom.winbar(win, NVSlots.provider_of 'bottom')
  end
end

--- `<C-/>`: toggle the bottom terminal. If quickfix is currently occupying the
--- bottom slot, switches the space to the terminal and focuses it.
function NVBottom.toggle()
  local win = NVSlots.win 'bottom'
  if win and NVSlots.provider_of 'bottom' == 'terminal' then
    NVBottom.hide()
    return
  end
  NVBottom.set 'terminal'
  win = NVSlots.win 'bottom'
  if win and vim.api.nvim_win_is_valid(win) then
    vim.api.nvim_set_current_win(win)
    vim.cmd 'startinsert'
  end
end

function NVBottom.setup()
  vim.api.nvim_create_user_command('NVBottom', function(args)
    local mode = vim.trim(args.args)
    if mode == '' then
      NVBottom.toggle()
    elseif mode == 'hide' or mode == 'close' then
      NVBottom.hide()
    else
      NVBottom.set(mode)
    end
  end, {
    nargs = '?',
    desc = 'Show terminal or quickfix in the bottom slot, or hide it',
    complete = function()
      return { 'terminal', 'quickfix', 'hide' }
    end,
  })

  for _, lhs in ipairs { '<C-/>', '<C-_>' } do
    K.map { lhs, 'Toggle bottom terminal', NVBottom.toggle, mode = { 'n', 'v', 'i', 't' } }
  end

  -- Terminal titles change as commands run; keep the winbar current.
  vim.api.nvim_create_autocmd({ 'TermRequest', 'TermOpen', 'BufEnter' }, {
    group = vim.api.nvim_create_augroup('NV bottom strip', { clear = true }),
    callback = function()
      if NVSlots.provider_of 'bottom' == 'terminal' then
        vim.schedule(NVBottom.refresh_winbar)
      end
    end,
  })
end

return NVBottom
