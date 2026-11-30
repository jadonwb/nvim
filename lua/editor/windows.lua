NVWindows = {
  window_picker_keys = 'HJKLASDFGQWERT',
}

local fn = {}

function NVWindows.keymaps()
  K.map { NVKeymaps.window_move.left, 'Move to window on the left', '<Cmd>wincmd h<CR>', mode = { 'n', 'v', 'i', 't' } }
  K.map { NVKeymaps.window_move.down, 'Move to window below', '<Cmd>wincmd j<CR>', mode = { 'n', 'v', 'i', 't' } }
  K.map { NVKeymaps.window_move.up, 'Move to window above', '<Cmd>wincmd k<CR>', mode = { 'n', 'v', 'i', 't' } }
  K.map { NVKeymaps.window_move.right, 'Move to window on the right', '<Cmd>wincmd l<CR>', mode = { 'n', 'v', 'i', 't' } }

  -- Window move/swap (requires winshift.nvim)
  K.map {
    NVKeymaps.window_swap.left,
    'Move window to the left',
    function()
      fn.reposition_windows { action = 'move_left' }
    end,
    mode = { 'n', 'i', 'v' },
  }
  K.map {
    NVKeymaps.window_swap.right,
    'Move window to the right',
    function()
      fn.reposition_windows { action = 'move_right' }
    end,
    mode = { 'n', 'i', 'v' },
  }
  K.map {
    NVKeymaps.window_swap.up,
    'Move window up',
    function()
      fn.reposition_windows { action = 'move_up' }
    end,
    mode = { 'n', 'i', 'v' },
  }
  K.map {
    NVKeymaps.window_swap.down,
    'Move window down',
    function()
      fn.reposition_windows { action = 'move_down' }
    end,
    mode = { 'n', 'i', 'v' },
  }
  K.map {
    NVKeymaps.window_swap.swap,
    'Swap windows',
    function()
      fn.reposition_windows { action = 'swap' }
    end,
    mode = { 'n', 'i', 'v' },
  }

  K.map {
    NVKeymaps.layout_resize.up,
    'Increase window width',
    function()
      fn.change_window_width 'up'
    end,
    mode = { 'n', 'i', 'v', 't' },
  }
  K.map {
    NVKeymaps.layout_resize.down,
    'Decrease window width',
    function()
      fn.change_window_width 'down'
    end,
    mode = { 'n', 'i', 'v', 't' },
  }

  K.map {
    NVKeymaps.window_resize.up,
    'Increase window height',
    function()
      fn.change_window_height 'up'
    end,
    mode = { 'n', 'i', 'v' },
  }
  K.map {
    NVKeymaps.window_resize.down,
    'Decrease window height',
    function()
      fn.change_window_height 'down'
    end,
    mode = { 'n', 'i', 'v' },
  }

  -- Equalize layout
  K.map { NVKeymaps.layout_equalize, 'Reset layout sizes', fn.equalize_layout, mode = { 'n', 'i', 'v', 't' } }
  K.map { NVKeymaps.layout_equalize_alt, 'Reset layout sizes', fn.equalize_layout, mode = { 'n', 'i', 'v', 't' } }
end

---@param winid WinID
function NVWindows.is_window_floating(winid)
  if not (winid and vim.api.nvim_win_is_valid(winid)) then
    return false
  end
  local win = vim.api.nvim_win_get_config(winid)
  return win.relative ~= ''
end

---@param options {incl_help: boolean}?
---@return WinID[]
function NVWindows.get_tab_windows_with_managed_buffers(options)
  local opts = vim.tbl_extend('keep', options or {}, { incl_help = false })

  local result = {}

  for _, win in ipairs(fn.get_normal_tab_windows()) do
    local buf = vim.api.nvim_win_get_buf(win)
    local incl_if_help = opts.incl_help and NVHelp.is_help(buf)

    if NVBuffers.is_managed(buf) or incl_if_help then
      table.insert(result, win)
    end
  end

  return result
end

---@param opts {action: "swap" | "move_left" | "move_right" | "move_up" | "move_down"}
--- With the layout on, panels keep their geometry: moving or swapping a
--- panel exchanges its contents with the panel in that direction (or the one
--- picked), never the windows themselves. Returns true when handled.
function fn.slot_reposition(action)
  if not (NVSlots and NVSlots.is_applied()) then
    return false
  end
  local cur = vim.api.nvim_get_current_win()
  local from = NVSlots.slot_of_win(cur)
  if not from then
    return false
  end
  local target
  if action == 'swap' then
    target = NVWinshift and NVWinshift.pick_window and NVWinshift.pick_window()
  else
    local dir = ({ move_left = 'h', move_right = 'l', move_up = 'k', move_down = 'j' })[action]
    target = vim.fn.win_getid(vim.fn.winnr(dir))
  end
  local to = target and NVSlots.slot_of_win(target)
  if not to or to == from then
    NVMessages.info 'Panels swap with panels; no panel there'
    return true
  end
  NVSlots.swap(from, to)
  local win = NVSlots.win(to)
  if win then
    vim.api.nvim_set_current_win(win)
  end
  return true
end

--- Public: move/swap the current window (panels swap contents instead).
---@param action 'move_left'|'move_right'|'move_up'|'move_down'|'swap'
function NVWindows.reposition(action)
  return fn.reposition_windows { action = action }
end

function fn.reposition_windows(opts)
  local action = opts.action
  if fn.slot_reposition(action) then
    return
  end

  local windows = fn.get_normal_tab_windows()

  if #windows == 2 and action == 'swap' then
    vim.cmd 'wincmd r'
  elseif #windows > 1 then
    if not NVWinshift then
      return
    end
    if action == 'swap' then
      NVWinshift.swap()
    elseif action == 'move_left' then
      NVWinshift.move_left()
    elseif action == 'move_right' then
      NVWinshift.move_right()
    elseif action == 'move_up' then
      NVWinshift.move_up()
    elseif action == 'move_down' then
      NVWinshift.move_down()
    else
      NVMessages.error 'Unexpected windows action'
    end
  else
    NVMessages.info 'No windows to rotate'
    return
  end
end

---@param direction "up"|"down"
function fn.change_window_width(direction)
  if direction ~= 'up' and direction ~= 'down' then
    NVMessages.error('Window Width Change: Unexpected direction: ' .. direction)
    return
  end
  if NVSlots and NVSlots.resize_width then
    NVSlots.resize_width(direction == 'up' and 2 or -2)
  else
    vim.cmd(direction == 'up' and 'vertical resize +2' or 'vertical resize -2')
  end
end

---@param direction "up"|"down"
function fn.change_window_height(direction)
  if direction ~= 'up' and direction ~= 'down' then
    NVMessages.error('Window Height Change: Unexpected direction: ' .. direction)
    return
  end
  -- With the layout applied, the grid owns the vertical space; grow the bottom
  -- panel instead of asking Neovim to resize a window whose height is derived.
  if NVSlots and NVSlots.is_applied() and NVSlots.resize_height(direction == 'up' and 2 or -2) then
    return
  end
  vim.cmd(direction == 'up' and 'resize +3' or 'resize -3')
end

--- Restore sizes: the layout's default geometry when it is applied (the
--- content area may still hold user splits, which are equalised among
--- themselves), plain `wincmd =` otherwise.
function fn.equalize_layout()
  if NVSlots and NVSlots.is_applied() then
    NVSlots.reset_sizes()
    vim.cmd 'wincmd ='
    NVSlots.enforce()
  else
    vim.cmd 'wincmd ='
  end
end

---@return WinID[]
function fn.get_normal_tab_windows()
  -- Returns the current tab's windows (floats included) and never nil, so the
  -- caller filters floats and sidepads from a consistent list result.
  local result = {}

  for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if not NVWindows.is_window_floating(winid) then
      table.insert(result, winid)
    end
  end

  return result
end
