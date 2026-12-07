NVBuffers = {}

local fn = {}
local recent, clock = {}, 0

function NVBuffers.keymaps()
  K.map {
    '<M-b>',
    'Toggle most recent buffer',
    fn.toggle_recent_buf,
    mode = 'n',
  }
  K.map { '<A-t>', 'Create new buffer', '<Cmd>enew<CR>', mode = 'n' } -- TODO: just like tab make it ask for buffer name first? also prefill input with cwd path?
end

function NVBuffers.autocmds()
  vim.api.nvim_create_autocmd('BufEnter', {
    group = vim.api.nvim_create_augroup('NV buffers_recent', { clear = true }),
    callback = function(args)
      -- Recent order is what you chose to look at: not a float (previews,
      -- popups), and not the unsaved-changes review stepping through
      -- buffers.
      if not NVBuffers.is_managed(args.buf) then
        return
      end
      local win = args.win
      if win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative ~= '' then
        return
      end
      if NVQuit and NVQuit.is_reviewing and NVQuit.is_reviewing() then
        return
      end
      clock = clock + 1
      recent[args.buf] = clock
    end,
  })

  local ext_group = vim.api.nvim_create_augroup('NV buffers_external_delete', { clear = true })
  local pending_delete = {}
  vim.api.nvim_create_autocmd('BufWritePost', {
    group = ext_group,
    callback = function(ev)
      if vim.api.nvim_buf_is_valid(ev.buf) then
        vim.b[ev.buf].nv_warned_deleted = nil
      end
    end,
  })
  vim.api.nvim_create_autocmd('FileChangedShell', {
    group = ext_group,
    callback = function(ev)
      if vim.v.fcs_reason ~= 'deleted' then
        return
      end
      local buf = ev.buf
      if not NVBuffers.is_managed(buf) then
        return
      end
      -- Suppress Neovim's E211 error/prompt; handle cleanup below.
      vim.v.fcs_choice = ''
      if pending_delete[buf] then
        return
      end
      pending_delete[buf] = true
      -- Brief grace delay so atomic-save tools (unlink + rename) don't close the buffer.
      vim.defer_fn(function()
        pending_delete[buf] = nil
        if not vim.api.nvim_buf_is_valid(buf) then
          return
        end
        local name = vim.api.nvim_buf_get_name(buf)
        if name == '' or vim.uv.fs_stat(name) ~= nil then
          vim.b[buf].nv_warned_deleted = nil
          return
        end
        if vim.bo[buf].modified then
          if not vim.b[buf].nv_warned_deleted then
            vim.b[buf].nv_warned_deleted = true
            NVMessages.warn('File deleted on disk (unsaved changes kept): ' .. vim.fn.fnamemodify(name, ':~:.'))
          end
          return
        end
        for _ = 1, math.max(1, #vim.api.nvim_list_wins()) do
          if not vim.api.nvim_buf_is_valid(buf) or not vim.bo[buf].buflisted then
            break
          end
          NVBuffers.delete_buf(buf)
        end
      end, 100)
    end,
  })
end

---@param buf BufID
---@return boolean
function NVBuffers.is_managed(buf, opts)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.bo[buf].buflisted or vim.bo[buf].buftype ~= '' then
    return false
  end
  local name = vim.api.nvim_buf_get_name(buf)
  if name == '' or name:match '^%w+://' then
    return false
  end
  return not (opts and opts.loaded) or vim.api.nvim_buf_is_loaded(buf)
end

---@param opts {sort_lastused: boolean}?
---@return vim.fn.getbufinfo.ret.item[]
function NVBuffers.get_managed(opts)
  opts = opts or {}
  local result = {}
  for _, item in ipairs(vim.fn.getbufinfo { buflisted = 1 }) do
    if NVBuffers.is_managed(item.bufnr, opts) then
      result[#result + 1] = item
    end
  end
  if opts.sort_lastused then
    table.sort(result, function(a, b)
      local ar, br = recent[a.bufnr] or 0, recent[b.bufnr] or 0
      if ar ~= br then
        return ar > br
      end
      return a.lastused > b.lastused
    end)
  end
  return result
end

function NVBuffers.restore_recent(items)
  recent, clock = {}, 0
  for i = #items, 1, -1 do
    local buf = vim.fn.bufnr(items[i].name)
    if buf >= 0 and NVBuffers.is_managed(buf) then
      clock = clock + 1
      recent[buf] = clock
    end
  end
end

-- The argument list is global in this config (`:arglocal` is never used), so
-- one pass over `argv()` is enough and `argdelete` mutates that shared list.
function NVBuffers.forget_arguments(name)
  if not name or name == '' then
    return
  end
  -- Delete from the highest index down so duplicates and index shifts stay safe.
  local args = vim.fn.argv()
  for i = #args, 1, -1 do
    if vim.fn.fnamemodify(args[i], ':p') == name then
      vim.cmd(i .. 'argdelete')
    end
  end
end

function NVBuffers.prune_arguments()
  local removed = {}
  for _, arg in ipairs(vim.fn.argv()) do
    local name = vim.fn.fnamemodify(arg, ':p')
    local buf = vim.fn.bufnr(name)
    if buf < 0 or not NVBuffers.is_managed(buf) then
      removed[name] = true
    end
  end
  for name in pairs(removed) do
    NVBuffers.forget_arguments(name)
  end
end

function NVBuffers.delete_buf(buf, win, on_closed)
  -- nil or stale window id: fall back to whichever window shows `buf`, if any.
  -- A nil win afterwards means the buffer is hidden and the delete must not
  -- touch any window or split layout.
  if win == nil or not vim.api.nvim_win_is_valid(win) then
    local buf_win = vim.fn.bufwinid(buf)
    win = buf_win ~= -1 and buf_win or nil
  end

  local buf_info = fn.get_buf_info(buf)

  if buf_info == nil then
    NVMessages.error "Can't get buffer info"
    return
  end

  -- Force the delete when the file no longer exists on disk (nothing to save).
  local file_exists = buf_info.name ~= '' and vim.fn.filereadable(buf_info.name) == 1

  -- Hidden buffer (no window shows it): skip all window handling and just
  -- delete in place.
  if win == nil then
    vim.api.nvim_buf_delete(buf, { force = not file_exists })
    if on_closed then
      on_closed(not vim.api.nvim_buf_is_valid(buf) or not vim.bo[buf].buflisted)
    end
    return
  end

  if win == vim.api.nvim_get_current_win() and vim.fn.mode() ~= 'n' then
    NVKeys.send('<Esc>', { mode = 'x' })
  end

  local tab_windows = NVWindows.get_tab_windows_with_managed_buffers { incl_help = true }

  local is_opened_elsewhere = nil

  local tabs = vim.api.nvim_list_tabpages()
  local current_tab = vim.api.nvim_get_current_tabpage()

  if #tab_windows > 1 or #tabs > 1 then
    is_opened_elsewhere = fn.is_opened_elsewhere(tabs, current_tab, win, buf)
  end

  local bufs = NVBuffers.get_managed { sort_lastused = true }

  -- Searching for the next buffer to show in the current window
  local next_buf = nil

  for _, b in ipairs(bufs) do
    if b.bufnr ~= buf then
      -- If there are multiple windows opened, we don't want to show the buffer
      -- that is already opened in another window. So if it's the case,
      -- we skip it and continue searching for the next buffer.
      local is_opened_elsewhere_in_current_tab = false

      for _, w in ipairs(tab_windows) do
        local win_buf = vim.api.nvim_win_get_buf(w)
        if win_buf == b.bufnr then
          is_opened_elsewhere_in_current_tab = true
          break
        end
      end

      if not is_opened_elsewhere_in_current_tab then
        -- that's the one 🖤
        next_buf = b.bufnr
        break
      end
    end
  end

  if next_buf ~= nil then
    vim.api.nvim_win_set_buf(win, next_buf)
    if not is_opened_elsewhere then
      vim.api.nvim_buf_delete(buf, { force = not file_exists })
    end
  else
    if #tab_windows > 1 then
      vim.api.nvim_win_close(win, true)
      if not is_opened_elsewhere then
        vim.api.nvim_buf_delete(buf, { force = not file_exists })
      end
    else
      local empty_buf = vim.api.nvim_create_buf(true, false)

      if empty_buf == 0 then
        NVMessages.error 'Failed to create empty buffer'
      else
        vim.api.nvim_win_set_buf(win, empty_buf)
      end

      vim.api.nvim_buf_delete(buf, { force = not file_exists })
    end
  end
  if on_closed then
    on_closed(not vim.api.nvim_buf_is_valid(buf) or not vim.bo[buf].buflisted)
  end
end

---@param bufid BufID
function fn.get_buf_info(bufid)
  return vim.fn.getbufinfo(bufid)[1]
end

---@param tabs TabID[]
---@param current_tab TabID
---@param current_win WinID
---@param current_buf BufID
---@return "current_tab" | "other_tab" | nil
function fn.is_opened_elsewhere(tabs, current_tab, current_win, current_buf)
  local current_tab_wins = vim.api.nvim_tabpage_list_wins(current_tab)

  for _, win in ipairs(current_tab_wins) do
    if win ~= current_win then
      local win_buf = vim.api.nvim_win_get_buf(win)
      if current_buf == win_buf then
        return 'current_tab'
      end
    end
  end

  for _, tabpage in ipairs(tabs) do
    if tabpage ~= current_tab then
      local tab_wins = vim.api.nvim_tabpage_list_wins(tabpage)
      for _, win in ipairs(tab_wins) do
        local win_buf = vim.api.nvim_win_get_buf(win)
        if current_buf == win_buf then
          return 'other_tab'
        end
      end
    end
  end

  return nil
end

function fn.toggle_recent_buf()
  local current = vim.api.nvim_get_current_buf()

  -- Neovim's alternate buffer gives us the natural A <-> B toggle.
  local alternate = vim.fn.bufnr '#'

  if alternate > 0 and alternate ~= current and NVBuffers.is_managed(alternate) then
    vim.api.nvim_set_current_buf(alternate)
    return
  end

  -- Alternate buffer was deleted/unlisted/etc.; recover
  local bufs = NVBuffers.get_managed { sort_lastused = true }

  for _, buf in ipairs(bufs) do
    if buf.bufnr ~= current and vim.api.nvim_buf_is_valid(buf.bufnr) then
      vim.api.nvim_set_current_buf(buf.bufnr)
      return
    end
  end
end
