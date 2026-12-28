-- Compare mode.
--
-- Diffview is for git history; this is for the everyday "show me two things
-- side by side": two files, or a file and a man page. It opens in its own
-- tab (the tab line is hidden, so it reads as a view, not a tab), so the
-- slot layout of the editing tab is never touched. <M-w> / <leader>lx, or
-- closing either side, closes the view and returns to the layout as it was.

NVCompare = {}

local function is_compare(tab)
  return vim.t[tab or 0].nv_compare == true
end

function NVCompare.active()
  return is_compare(vim.api.nvim_get_current_tabpage())
end

---@param win integer
---@return string
local function name_of(win)
  local buf = vim.api.nvim_win_get_buf(win)
  local name = vim.api.nvim_buf_get_name(buf)
  if vim.bo[buf].filetype == 'man' then
    return name:gsub('^man://', '')
  end
  return name ~= '' and vim.fn.fnamemodify(name, ':~:.') or '[No Name]'
end

--- The shared top strip: icon, what this side shows, keys right-aligned.
local function bar(win, icon)
  if NVUi and NVUi.winbar then
    NVUi.winbar(win, {
      icon = icon,
      title = 'Compare',
      subtitle = name_of(win),
      hints = { { 'M-w', 'close' } },
    })
  end
end

--- New compare tab showing the current buffer; returns its window.
local function open_tab()
  local origin_tab = vim.api.nvim_get_current_tabpage()
  local origin_win = vim.api.nvim_get_current_win()
  local src = NVSlots and NVSlots.content_win and NVSlots.content_win() or origin_win
  local buf = vim.api.nvim_win_get_buf(src)
  vim.cmd 'tabnew'
  vim.t.nv_compare = true
  vim.t.nv_compare_origin_tab = origin_tab
  vim.t.nv_compare_origin_win = origin_win
  local scratch = vim.api.nvim_get_current_buf()
  vim.api.nvim_win_set_buf(0, buf)
  if vim.api.nvim_buf_is_valid(scratch) and scratch ~= buf then
    pcall(vim.api.nvim_buf_delete, scratch, { force = true })
  end
  local left = vim.api.nvim_get_current_win()

  -- Closing either side ends the view; also clean up augroup on external tabclose.
  local tab = vim.api.nvim_get_current_tabpage()
  local grp = vim.api.nvim_create_augroup('NV compare ' .. tab, { clear = true })
  vim.api.nvim_create_autocmd('WinClosed', {
    group = grp,
    callback = function()
      vim.schedule(function()
        if not vim.api.nvim_tabpage_is_valid(tab) then
          pcall(vim.api.nvim_del_augroup_by_id, grp)
          return
        end
        local normal_wins = vim.tbl_filter(function(w)
          return vim.api.nvim_win_get_config(w).relative == ''
        end, vim.api.nvim_tabpage_list_wins(tab))
        if #normal_wins < 2 then
          NVCompare.close(tab)
        end
      end)
    end,
  })
  return left
end

local function decorate()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_config(win).relative == '' then
      bar(win, vim.bo[vim.api.nvim_win_get_buf(win)].filetype == 'man' and '\u{f02d}' or '\u{f0e85}')
    end
  end
end

--- Open `path` beside the current file. With no path, pick one.
---@param path? string
function NVCompare.file(path)
  local function go(file)
    open_tab()
    vim.cmd('rightbelow vsplit ' .. vim.fn.fnameescape(file))
    decorate()
  end
  if path and path ~= '' then
    return go(path)
  end
  require('snacks').picker.files {
    title = 'Compare with',
    confirm = function(picker, item)
      picker:close()
      if item and item.file then
        go(item.file)
      end
    end,
  }
end

--- Open a man page beside the current file.
---@param page? string
function NVCompare.man(page)
  if not page or page == '' then
    -- The same flow as a file: pick (snacks' man page picker, with preview),
    -- then open it beside the current buffer.
    require('snacks').picker.man {
      title = 'Compare with man page',
      confirm = function(picker, item)
        picker:close()
        if item and item.ref then
          vim.schedule(function()
            NVCompare.man(item.ref)
          end)
        end
      end,
    }
    return
  end
  open_tab()
  vim.cmd('rightbelow vertical Man ' .. vim.fn.fnameescape(page))
  decorate()
end

--- Close the compare view (the current one, or `tab`) and return.
---@param tab? integer
function NVCompare.close(tab)
  tab = tab or vim.api.nvim_get_current_tabpage()
  if not (vim.api.nvim_tabpage_is_valid(tab) and is_compare(tab)) then
    return false
  end
  local origin_tab = vim.t[tab].nv_compare_origin_tab
  local origin_win = vim.t[tab].nv_compare_origin_win
  pcall(vim.api.nvim_del_augroup_by_name, 'NV compare ' .. tab)
  vim.api.nvim_set_current_tabpage(tab)
  if #vim.api.nvim_list_tabpages() == 1 then
    vim.t[tab].nv_compare = nil
    vim.cmd 'only | enew'
    return true
  end
  local ok = pcall(vim.cmd, 'tabclose')
  if not ok then
    return false
  end
  if origin_tab and vim.api.nvim_tabpage_is_valid(origin_tab) then
    pcall(vim.api.nvim_set_current_tabpage, origin_tab)
    if origin_win and vim.api.nvim_win_is_valid(origin_win) and vim.api.nvim_win_get_tabpage(origin_win) == origin_tab then
      pcall(vim.api.nvim_set_current_win, origin_win)
    end
  end
  return true
end

function NVCompare.setup()
  if NVTabs and NVTabs.register_type then
    NVTabs.register_type {
      name = 'compare',
      is_temporary = true,
      is_match = is_compare,
      close_hook = NVCompare.close,
    }
  end
  -- <M-w> in a compare view closes the view, not a buffer.
  if NVClose and NVClose.register then
    NVClose.register('compare', function()
      return NVCompare.close()
    end)
  end
  vim.api.nvim_create_user_command('NVCompare', function(args)
    local arg = vim.trim(args.args)
    if arg == 'close' then
      NVCompare.close()
    elseif arg:match '^man ' then
      NVCompare.man(arg:sub(5))
    elseif arg ~= '' then
      NVCompare.file(arg)
    else
      NVCompare.file()
    end
  end, {
    nargs = '*',
    desc = 'Compare two files, or a file and a man page',
    complete = function()
      return { 'close', 'man ' }
    end,
  })
  -- Keys: <leader>lv / lm / lx (features/layout/keymaps.lua).
end

return NVCompare
