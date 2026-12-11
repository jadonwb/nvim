-- Native 3-column Miller file explorer built over `canola.nvim` + `NVPreview`.
--
-- Opens as a full-screen temporary tab (registered in `NVTabs`, like `NVCompare`)
-- with real split borders (`WinSeparator`) and a 20% / 30% / 50% layout:
--   Parent (20%, Normal bg) | Current canola buffer (30%, Normal bg) | Preview (50%, NvRaised)
--
-- - `<C-h>` / `<C-l>` navigate up/down directories (right column stays a preview
--   for files/images and `<C-l>` is a no-op on non-directories).
-- - `f` / `F` open/clear a Yazi-style live filter popup on the active column,
--   shown in the center winbar as `(filter: <query>)`.
-- - `<Space>` marks entries; `gy` copy-stages, `gx` cut-stages, `gp` pastes
--   into the active directory, `gX` clears staging. Normal `y`/`d`/`p` stay
--   untouched for Canola's Vim modal buffer editing.

NVMiller = {}

local PARENT_NS = vim.api.nvim_create_namespace 'nvmiller_parent'
local STAGE_NS = vim.api.nvim_create_namespace 'nvmiller_stage'
local LINK_NS = vim.api.nvim_create_namespace 'nvmiller_links'

local state = {
  open = false,
  tab = nil, ---@type integer?
  dir = nil, ---@type string?
  last_dir = nil, ---@type string?
  filter = '',
  source_tab = nil, ---@type integer?
  source_win = nil, ---@type WinID?
  parent_win = nil, ---@type WinID?
  parent_buf = nil, ---@type BufID?
  center_win = nil, ---@type WinID?
  center_buf = nil, ---@type BufID?
  preview_win = nil, ---@type WinID?
  preview_buf = nil, ---@type BufID?
  preview_timer = nil,
  stage = { mode = nil, paths = {} }, ---@type { mode: 'copy'|'cut'|nil, paths: string[] }
  tabs = {}, ---@type { dir: string, filter: string, focus_name?: string, marks: table<string, boolean> }[]
  active_tab = 1,
  hidden_hooked = false,
}

local function current_marks()
  local t = state.tabs[state.active_tab]
  if not t then
    return {}
  end
  t.marks = t.marks or {}
  return t.marks
end

local function valid(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function is_miller_tab(tab)
  return vim.t[tab or 0].nv_miller == true
end

local function norm_dir(path)
  if not path or path == '' then
    return vim.fn.getcwd()
  end
  local p = vim.fn.fnamemodify(path, ':p')
  if #p > 1 then
    p = p:gsub('/+$', '')
  end
  return p
end

-- ── canola hidden/filter hook ──────────────────────────────────────────────

local function ensure_canola_hooks()
  if state.hidden_hooked then
    return
  end
  local canola = require 'canola'
  local config = require 'canola.config'
  canola.set_is_hidden_file(function(name, bufnr)
    if state.open and state.filter ~= '' and bufnr == state.center_buf then
      return name:lower():find(state.filter:lower(), 1, true) == nil
    end
    if config.hidden and config.hidden.enabled then
      for _, pat in ipairs(config.hidden.patterns or { '^%.' }) do
        if name:match(pat) then
          return true
        end
      end
    end
    return false
  end)

  -- Route canola's `:w` / save confirmation through our own `NVDialogs.select`.
  local ok_conf, confirmation = pcall(require, 'canola.mutator.confirmation')
  if ok_conf and type(confirmation.show) == 'function' then
    local columns = require 'canola.columns'
    local util = require 'canola.util'
    confirmation.show = vim.schedule_wrap(function(actions, should_confirm, cb)
      if should_confirm == false or #actions == 0 then
        cb(true)
        return
      end
      if should_confirm == nil and config.confirm == false then
        cb(true)
        return
      end
      local action_hl = {
        CREATE = 'NvChipGreenSoft',
        DELETE = 'NvChipRedSoft',
        MOVE = 'NvChipYellowSoft',
        COPY = 'NvChipBlueSoft',
        CHANGE = 'NvChipPurpleSoft',
      }
      local items = {}
      local max_show = 14
      for i, action in ipairs(actions) do
        if i > max_show then
          items[#items + 1] = { text = ('… and %d more'):format(#actions - max_show), text_hl = 'NvMuted' }
          break
        end
        local adapter = util.get_adapter_for_action(action)
        local line
        if action.type == 'change' then
          line = columns.render_change_action(adapter, action)
        else
          line = adapter.render_action(action)
        end
        local clean = vim.trim((line or ''):gsub('\n', '')):gsub(' %-> ', ' → ')
        local verb, rest = clean:match '^(%u+)%s+(.+)$'
        if verb and rest then
          items[#items + 1] = {
            badge = verb,
            badge_hl = action_hl[verb] or 'NvChipMutedSoft',
            text = rest,
            text_hl = 'NvTitle',
          }
        else
          items[#items + 1] = { text = clean, text_hl = 'NvTitle' }
        end
      end
      NVDialogs.select({
        title = ('Apply %d filesystem change%s?'):format(#actions, #actions == 1 and '' or 's'),
        title_icon = '󰉋',
        items = items,
        center = true,
        options = { 'Apply', 'Cancel' },
        shortcuts = { y = 'Apply', a = 'Apply', n = 'Cancel', c = 'Cancel' },
        initial_index = 1,
        min_width = 52,
      }, function(choice)
        cb(choice == 'Apply')
      end)
    end)
  end

  state.hidden_hooked = true
end

-- ── column sizing (10% / 40% / 50%) ────────────────────────────────────────

local function resize_columns()
  if not (state.open and valid(state.parent_win) and valid(state.center_win) and valid(state.preview_win)) then
    return
  end
  local total = vim.o.columns - 2 -- two vertical WinSeparators
  local w_left = math.max(12, math.floor(total * 0.10))
  local w_center = math.max(24, math.floor(total * 0.40))
  pcall(vim.api.nvim_win_set_width, state.parent_win, w_left)
  pcall(vim.api.nvim_win_set_width, state.center_win, w_center)
end

-- ── winbars & staging badges ───────────────────────────────────────────────

local function count_marks()
  local n = 0
  for _ in pairs(current_marks()) do
    n = n + 1
  end
  return n
end

local function show_top_bar()
  if state.prev_showtabline == nil then
    state.prev_showtabline = vim.o.showtabline
    state.prev_tabline = vim.o.tabline
  end
  vim.o.showtabline = 2
  vim.o.tabline = '%!v:lua.NVMiller.top_bar()'
end

local function restore_top_bar()
  if state.prev_showtabline ~= nil then
    vim.o.showtabline = state.prev_showtabline
    vim.o.tabline = state.prev_tabline or ''
    state.prev_showtabline = nil
    state.prev_tabline = nil
  end
end

--- Single full-width top bar (rendered via Neovim's tabline while Miller is active).
---@return string
function NVMiller.top_bar()
  if not NVMiller.is_open() then
    return ''
  end
  local dir = vim.fn.fnamemodify(state.dir or '', ':~'):gsub('%%', '%%%%')
  local left = ('%%#NvTabStrip# %%#NvIcon#󰉋 %%#NvTabActive#%s%%#NvTabStrip#'):format(dir)
  local hint_spec = {
    { 'C-h/l', 'dir' },
    { 'f', 'filter' },
    { 'SPC', 'mark' },
    { 'gy/gx/gp', 'stage' },
    { 'gt/]t', 'tabs' },
    { '?', 'help' },
    { 'M-w', 'close' },
  }
  local hints = {}
  for _, h in ipairs(hint_spec) do
    hints[#hints + 1] = (' %%#NvKey# %s %%#NvMuted# %s '):format(h[1]:gsub('%%', '%%%%'), h[2]:gsub('%%', '%%%%'))
  end
  local function width(str)
    return vim.api.nvim_eval_statusline(str, { use_tabline = true, maxwidth = 1000 }).width
  end
  local room = vim.o.columns - width(left) - 2
  while #hints > 1 and width(table.concat(hints)) > room do
    hints[#hints] = nil
  end
  return left .. '%#NvTabStrip#%=' .. table.concat(hints) .. '%#NvTabStrip#'
end

local function refresh_winbars(preview_name)
  if not state.open then
    return
  end
  if valid(state.parent_win) then
    pcall(vim.api.nvim_set_option_value, 'winbar', '', { win = state.parent_win })
  end
  if valid(state.center_win) then
    pcall(vim.api.nvim_set_option_value, 'winbar', '', { win = state.center_win })
  end
  if is_miller_tab(vim.api.nvim_get_current_tabpage()) then
    show_top_bar()
  end
  pcall(vim.cmd, 'redrawtabline')
  pcall(vim.cmd, 'redrawstatus')
  if valid(state.preview_win) and preview_name ~= nil then
    local label = (preview_name ~= '' and preview_name or 'preview'):gsub('%%', '%%%%')
    local hl = vim.fn.hlexists 'SnacksPickerPreviewTitle' == 1 and 'SnacksPickerPreviewTitle' or 'NvChipGreen'
    pcall(
      vim.api.nvim_set_option_value,
      'winbar',
      ('%%#Normal#%%=%%#%s# %s %%#Normal#%%='):format(hl, label),
      { win = state.preview_win }
    )
  end
end

local function refresh_stage_marks()
  local buf = state.center_buf
  if not (buf and vim.api.nvim_buf_is_valid(buf) and state.dir) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, STAGE_NS, 0, -1)
  vim.api.nvim_buf_clear_namespace(buf, LINK_NS, 0, -1)
  local canola = require 'canola'
  local staged = {}
  for _, p in ipairs(state.stage.paths) do
    staged[p] = state.stage.mode
  end
  local marks = current_marks()
  local line_count = vim.api.nvim_buf_line_count(buf)
  for lnum = 1, line_count do
    local entry = canola.get_entry_on_line(buf, lnum)
    if entry and entry.name then
      local full = state.dir .. '/' .. entry.name
      -- Fix canola.nvim's upstream 3-byte highlight offset bug on symlink lines
      -- by painting exact byte ranges at higher priority.
      if entry.type == 'link' then
        local raw = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ''
        local name_s, name_e = raw:find(entry.name, 1, true)
        if name_s and name_e then
          local broken = vim.uv.fs_stat(full) == nil
          pcall(vim.api.nvim_buf_set_extmark, buf, LINK_NS, lnum - 1, name_s - 1, {
            end_col = name_e,
            hl_group = broken and 'CanolaOrphanLink' or 'CanolaLink',
            priority = 5000,
          })
          if name_e < #raw then
            pcall(vim.api.nvim_buf_set_extmark, buf, LINK_NS, lnum - 1, name_e, {
              end_col = #raw,
              hl_group = broken and 'CanolaOrphanLinkTarget' or 'CanolaLinkTarget',
              priority = 5000,
            })
          end
        end
      end
      local hl
      if staged[full] == 'cut' then
        hl = 'NvRed'
      elseif staged[full] == 'copy' then
        hl = 'NvGreen'
      elseif marks[full] then
        hl = 'NvYellow'
      end
      if hl then
        pcall(vim.api.nvim_buf_set_extmark, buf, STAGE_NS, lnum - 1, 0, {
          virt_text = { { ' ●', hl } },
          virt_text_pos = 'eol',
        })
      end
    end
  end
end

-- ── parent column rendering ────────────────────────────────────────────────

local function render_parent()
  local buf, win = state.parent_buf, state.parent_win
  if not (buf and vim.api.nvim_buf_is_valid(buf) and valid(win) and state.dir) then
    return
  end
  local parent = vim.fs.dirname(state.dir)
  local current_name = vim.fs.basename(state.dir)
  if not parent or parent == state.dir then
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '  /' })
    vim.bo[buf].modifiable = false
    return
  end

  local entries = {}
  local iter = vim.fs.dir(parent)
  if iter then
    for name, ftype in iter do
      if name:sub(1, 1) ~= '.' or name == current_name then
        entries[#entries + 1] = { name = name, is_dir = ftype == 'directory' }
      end
    end
  end
  table.sort(entries, function(a, b)
    if a.is_dir ~= b.is_dir then
      return a.is_dir
    end
    return a.name:lower() < b.name:lower()
  end)

  local ok_icons, mini_icons = pcall(require, 'mini.icons')
  local lines, hls = {}, {}
  local active_row = 1
  for i, e in ipairs(entries) do
    local icon, hl = e.is_dir and '󰉋' or '󰈔', e.is_dir and 'Directory' or 'Normal'
    if ok_icons then
      local ic, ihl = mini_icons.get(e.is_dir and 'directory' or 'file', e.name)
      if ic then
        icon, hl = ic, ihl or hl
      end
    end
    local line = (' %s  %s'):format(icon, e.name)
    lines[#lines + 1] = line
    local row = i - 1
    -- Include 1 trailing space in the icon hl so Nerd Font PUA glyphs expand to 2 cells.
    hls[#hls + 1] = { row, 1, 1 + #icon + 1, hl }
    if e.is_dir then
      hls[#hls + 1] = { row, 3 + #icon, #line, 'CanolaDir' }
    end
    if e.name == current_name then
      active_row = i
    end
  end
  if #lines == 0 then
    lines = { '  (empty)' }
  end

  vim.api.nvim_buf_clear_namespace(buf, PARENT_NS, 0, -1)
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  for _, h in ipairs(hls) do
    pcall(vim.api.nvim_buf_set_extmark, buf, PARENT_NS, h[1], h[2], { end_col = h[3], hl_group = h[4] })
  end
  pcall(vim.api.nvim_win_set_cursor, win, { active_row, 0 })
  pcall(vim.api.nvim_win_call, win, function()
    vim.cmd 'normal! zz'
  end)
end

-- ── right preview column ───────────────────────────────────────────────────

local function update_preview_now()
  if not (state.open and valid(state.center_win) and valid(state.preview_win) and state.dir) then
    return
  end
  local canola = require 'canola'
  local entry
  vim.api.nvim_win_call(state.center_win, function()
    entry = canola.get_cursor_entry()
  end)
  if not entry or not entry.name then
    state.preview_key = nil
    NVPreview.clear_image(state.preview_win)
    if state.preview_buf and vim.api.nvim_buf_is_valid(state.preview_buf) then
      vim.bo[state.preview_buf].modifiable = true
      vim.api.nvim_buf_set_lines(state.preview_buf, 0, -1, false, { '' })
      vim.bo[state.preview_buf].modifiable = false
    end
    refresh_winbars ''
    return
  end
  local full = state.dir .. '/' .. entry.name
  local st = vim.uv.fs_stat(full)
  local key = st and ('%s:%d:%d:%d'):format(full, st.mtime and st.mtime.sec or 0, st.mtime and st.mtime.nsec or 0, st.size or 0) or full
  if state.preview_key == key then
    return
  end
  state.preview_key = key
  NVPreview.render_into(state.preview_buf, state.preview_win, full, { zindex = 70 })
  refresh_winbars(entry.name)
end

local function schedule_preview()
  if state.preview_timer then
    state.preview_timer:stop()
    state.preview_timer:close()
    state.preview_timer = nil
  end
  state.preview_timer = vim.uv.new_timer()
  state.preview_timer:start(
    25,
    0,
    vim.schedule_wrap(function()
      if state.preview_timer then
        state.preview_timer:close()
        state.preview_timer = nil
      end
      update_preview_now()
    end)
  )
end

-- ── navigation & center canola buffer ──────────────────────────────────────

local attach_center_keymaps

local function select_entry_by_name(name)
  if not (name and valid(state.center_win) and state.center_buf and vim.api.nvim_buf_is_valid(state.center_buf)) then
    return
  end
  local canola = require 'canola'
  local count = vim.api.nvim_buf_line_count(state.center_buf)
  for lnum = 1, count do
    local entry = canola.get_entry_on_line(state.center_buf, lnum)
    if entry and entry.name == name then
      pcall(vim.api.nvim_win_set_cursor, state.center_win, { lnum, 0 })
      return
    end
  end
end

local function load_dir(dir, focus_name)
  if not (state.open and valid(state.center_win)) then
    return
  end
  dir = norm_dir(dir)
  state.dir = dir
  state.last_dir = dir
  state.filter = ''
  if state.tabs[state.active_tab] then
    state.tabs[state.active_tab].dir = dir
    state.tabs[state.active_tab].filter = ''
  end
  pcall(vim.cmd, 'redrawstatus')

  ensure_canola_hooks()
  local canola = require 'canola'
  vim.api.nvim_set_current_win(state.center_win)
  canola.open(dir, nil, function()
    if not (state.open and valid(state.center_win)) then
      return
    end
    state.center_buf = vim.api.nvim_win_get_buf(state.center_win)
    vim.wo[state.center_win].number = false
    vim.wo[state.center_win].relativenumber = false
    vim.wo[state.center_win].signcolumn = 'no'
    vim.wo[state.center_win].cursorline = true
    vim.wo[state.center_win].wrap = false
    attach_center_keymaps(state.center_buf)
    if focus_name then
      select_entry_by_name(focus_name)
    end
    resize_columns()
    render_parent()
    refresh_winbars()
    refresh_stage_marks()
    update_preview_now()
  end)
end

local function go_parent()
  if not state.dir then
    return
  end
  local parent = vim.fs.dirname(state.dir)
  if not parent or parent == state.dir then
    return
  end
  local prev_name = vim.fs.basename(state.dir)
  load_dir(parent, prev_name)
end

local function cursor_entry_abs()
  if not (valid(state.center_win) and state.dir) then
    return nil, nil
  end
  local canola = require 'canola'
  local entry
  vim.api.nvim_win_call(state.center_win, function()
    entry = canola.get_cursor_entry()
  end)
  if not entry or not entry.name then
    return nil, nil
  end
  return entry, state.dir .. '/' .. entry.name
end

local function enter_dir_only()
  local entry, full = cursor_entry_abs()
  if not (entry and full) then
    return
  end
  local is_dir = entry.type == 'directory'
  if not is_dir and entry.type == 'link' then
    local st = vim.uv.fs_stat(full)
    is_dir = st ~= nil and st.type == 'directory'
  end
  if is_dir then
    load_dir(full)
  end
  -- On files/images, `<C-l>` deliberately does nothing.
end

local function open_or_enter()
  local entry, full = cursor_entry_abs()
  if not (entry and full) then
    return
  end
  local st = vim.uv.fs_stat(full)
  if entry.type == 'directory' or (st and st.type == 'directory') then
    load_dir(full)
    return
  end
  if NVFS and NVFS.is_external_file and NVFS.is_external_file(full) then
    NVFS.open_external(full)
    return
  end
  NVMiller.close()
  if NVSlots and NVSlots.open_file then
    NVSlots.open_file(full)
  else
    vim.cmd.edit(vim.fn.fnameescape(full))
  end
end

-- ── live column filter ─────────────────────────────────────────────────────

local function apply_filter(q)
  state.filter = vim.trim(q or '')
  refresh_winbars()
  if state.center_buf and vim.api.nvim_buf_is_valid(state.center_buf) then
    local view = require 'canola.view'
    view.render_buffer_async(state.center_buf, {}, function()
      if state.open then
        refresh_stage_marks()
        update_preview_now()
      end
    end)
  end
end

local function open_filter()
  if not (state.open and valid(state.center_win)) then
    return
  end
  local prev = state.filter
  require('features.files.filter').open {
    win = state.center_win,
    initial = prev,
    title = ' 󰈲 Filter ',
    on_change = function(q)
      apply_filter(q)
    end,
    on_confirm = function(q)
      apply_filter(q)
    end,
    on_cancel = function()
      if prev == '' then
        apply_filter ''
      else
        apply_filter(prev)
      end
    end,
  }
end

-- ── Yazi-style selection & cut/copy/paste staging ──────────────────────────

local function toggle_mark_lines(l1, l2)
  local buf = state.center_buf
  if not (buf and vim.api.nvim_buf_is_valid(buf) and state.dir) then
    return
  end
  local marks = current_marks()
  local canola = require 'canola'
  for lnum = l1, l2 do
    local entry = canola.get_entry_on_line(buf, lnum)
    if entry and entry.name then
      local full = state.dir .. '/' .. entry.name
      if marks[full] then
        marks[full] = nil
      else
        marks[full] = true
      end
    end
  end
  refresh_winbars()
  refresh_stage_marks()
end

local function stage_paths(mode)
  local marks = current_marks()
  local paths = {}
  for p in pairs(marks) do
    paths[#paths + 1] = p
  end
  if #paths == 0 then
    local _, full = cursor_entry_abs()
    if full then
      -- Toggle off if the cursor item is already staged in this mode.
      if state.stage.mode == mode then
        local remaining = {}
        local removed = false
        for _, p in ipairs(state.stage.paths) do
          if p == full then
            removed = true
          else
            remaining[#remaining + 1] = p
          end
        end
        if removed then
          state.stage = { mode = #remaining > 0 and mode or nil, paths = remaining }
          refresh_winbars()
          refresh_stage_marks()
          return
        end
      end
      paths[1] = full
    end
  end
  if #paths == 0 then
    return
  end
  table.sort(paths)
  state.stage = { mode = mode, paths = paths }
  if state.tabs[state.active_tab] then
    state.tabs[state.active_tab].marks = {}
  end
  refresh_winbars()
  refresh_stage_marks()
  NVMessages.debug(('Miller: staged %d item%s to %s'):format(#paths, #paths == 1 and '' or 's', mode))
end

local function clear_staging()
  if state.tabs[state.active_tab] then
    state.tabs[state.active_tab].marks = {}
  end
  state.stage = { mode = nil, paths = {} }
  refresh_winbars()
  refresh_stage_marks()
end

local function unique_copy_dest(dest)
  local dir = vim.fs.dirname(dest)
  local base = vim.fs.basename(dest)
  local stem, ext = base:match '^(.-)(%.[^.]+)$'
  if not stem or stem == '' then
    stem, ext = base, ''
  end
  local n = 1
  while true do
    local cand = ('%s/%s_copy%s%s'):format(dir, stem, n == 1 and '' or tostring(n), ext)
    if not vim.uv.fs_stat(cand) then
      return cand
    end
    n = n + 1
  end
end

local function perform_single_paste(src, dest, mode)
  if mode == 'cut' then
    local ok = vim.uv.fs_rename(src, dest)
    if not ok then
      local r = vim.system({ 'mv', '-f', src, dest }):wait()
      if r.code ~= 0 then
        return false, r.stderr or 'mv failed'
      end
    end
    return true
  else
    local r = vim.system({ 'cp', '-a', src, dest }):wait()
    if r.code ~= 0 then
      return false, r.stderr or 'cp failed'
    end
    return true
  end
end

local function paste_staged()
  if not (state.stage.mode and #state.stage.paths > 0 and state.dir) then
    NVMessages.info 'Nothing staged to paste'
    return
  end
  local mode = state.stage.mode
  local queue = vim.deepcopy(state.stage.paths)
  local target_dir = state.dir
  local pasted = 0

  local function finish()
    if mode == 'cut' then
      state.stage = { mode = nil, paths = {} }
    end
    if state.open and state.center_buf and vim.api.nvim_buf_is_valid(state.center_buf) then
      require('canola.view').render_buffer_async(state.center_buf, {}, function()
        if state.open then
          refresh_winbars()
          refresh_stage_marks()
          update_preview_now()
        end
      end)
    end
    if pasted > 0 then
      NVMessages.info(('%s %d item%s'):format(mode == 'cut' and 'Moved' or 'Copied', pasted, pasted == 1 and '' or 's'))
    end
  end

  local function next_item(idx)
    if idx > #queue then
      finish()
      return
    end
    local src = queue[idx]
    if not vim.uv.fs_stat(src) then
      next_item(idx + 1)
      return
    end
    local name = vim.fs.basename(src)
    local dest = target_dir .. '/' .. name
    if src == dest then
      if mode == 'copy' then
        dest = unique_copy_dest(dest)
      else
        next_item(idx + 1)
        return
      end
    end
    if vim.uv.fs_stat(dest) then
      NVDialogs.select({
        title = ('%s already exists'):format(name),
        message = vim.fn.fnamemodify(dest, ':~:.'),
        options = { 'Rename copy', 'Overwrite', 'Skip' },
        shortcuts = { r = 'Rename copy', o = 'Overwrite', s = 'Skip' },
        initial_index = 1,
      }, function(choice)
        if choice == 'Rename copy' then
          local ok, err = perform_single_paste(src, unique_copy_dest(dest), mode)
          if ok then
            pasted = pasted + 1
          else
            NVMessages.error(tostring(err))
          end
        elseif choice == 'Overwrite' then
          vim.fn.delete(dest, 'rf')
          local ok, err = perform_single_paste(src, dest, mode)
          if ok then
            pasted = pasted + 1
          else
            NVMessages.error(tostring(err))
          end
        end
        next_item(idx + 1)
      end)
      return
    end
    local ok, err = perform_single_paste(src, dest, mode)
    if ok then
      pasted = pasted + 1
    else
      NVMessages.error(tostring(err))
    end
    next_item(idx + 1)
  end

  next_item(1)
end

local function save_active_tab()
  if not state.dir then
    return
  end
  local entry = select(1, cursor_entry_abs())
  local prev = state.tabs[state.active_tab]
  state.tabs[state.active_tab] = {
    dir = state.dir,
    filter = state.filter or '',
    focus_name = entry and entry.name or nil,
    marks = prev and prev.marks or {},
  }
end

local function switch_miller_tab(idx)
  if #state.tabs == 0 then
    return
  end
  save_active_tab()
  if idx < 1 then
    idx = #state.tabs
  elseif idx > #state.tabs then
    idx = 1
  end
  state.active_tab = idx
  local t = state.tabs[idx]
  if t.dir == state.dir and valid(state.center_win) and state.center_buf and vim.api.nvim_buf_is_valid(state.center_buf) then
    if t.focus_name then
      select_entry_by_name(t.focus_name)
    end
    state.filter = t.filter or ''
    refresh_winbars()
    refresh_stage_marks()
    update_preview_now()
    pcall(vim.cmd, 'redrawstatus')
    return
  end
  load_dir(t.dir, t.focus_name)
  if t.filter and t.filter ~= '' then
    apply_filter(t.filter)
  end
  pcall(vim.cmd, 'redrawstatus')
end

local function new_miller_tab()
  save_active_tab()
  local cur_dir = state.dir or vim.fn.getcwd()
  local entry = select(1, cursor_entry_abs())
  table.insert(state.tabs, state.active_tab + 1, {
    dir = cur_dir,
    filter = '',
    focus_name = entry and entry.name or nil,
    marks = {},
  })
  state.active_tab = state.active_tab + 1
  refresh_winbars()
  refresh_stage_marks()
  pcall(vim.cmd, 'redrawstatus')
end

local function close_miller_tab()
  if #state.tabs <= 1 then
    NVMiller.close()
    return
  end
  table.remove(state.tabs, state.active_tab)
  if state.active_tab > #state.tabs then
    state.active_tab = #state.tabs
  end
  local t = state.tabs[state.active_tab]
  if t.dir == state.dir and valid(state.center_win) and state.center_buf and vim.api.nvim_buf_is_valid(state.center_buf) then
    if t.focus_name then
      select_entry_by_name(t.focus_name)
    end
    state.filter = t.filter or ''
    refresh_winbars()
    refresh_stage_marks()
    update_preview_now()
    pcall(vim.cmd, 'redrawstatus')
    return
  end
  load_dir(t.dir, t.focus_name)
  if t.filter and t.filter ~= '' then
    apply_filter(t.filter)
  end
  pcall(vim.cmd, 'redrawstatus')
end

-- ── cheatsheet float (`?` / `g?`) ──────────────────────────────────────────

local function open_cheatsheet()
  local sections = {
    {
      title = 'Navigation',
      rows = {
        { '<C-h> / -', 'Parent directory' },
        { '<C-l>', 'Enter hovered directory (no-op on files)' },
        { '<CR>', 'Open file in editor / enter directory' },
        { '<M-j> / <M-k>', 'Scroll preview pane down / up' },
        { '<A-e> / <M-w>', 'Toggle / close Miller (persists state)' },
        { '<A-E>', 'Jump to active editor file directory' },
      },
    },
    {
      title = 'Quick Jumps & View',
      rows = {
        { 'gh', 'Go to home directory (~)' },
        { 'gc', 'Go to ~/.config' },
        { 'gr', 'Go to git root / project cwd' },
        { 'g.', 'Toggle hidden dotfiles' },
        { 'f / F', 'Live filter active column / clear filter' },
        { '? / g?', 'Toggle this cheatsheet' },
      },
    },
    {
      title = 'Selection & Staging',
      rows = {
        { '<Space>', 'Mark / unmark entry (yellow ●, per tab)' },
        { 'gy', 'Stage copy (green ●, shared across tabs)' },
        { 'gx', 'Stage cut (red ●, shared across tabs)' },
        { 'gp', 'Paste staged into current directory' },
        { 'gu / gX', 'Unstage & clear marks' },
      },
    },
    {
      title = 'Tabs & Modal Editing',
      rows = {
        { 'gt / gT', 'New / close Miller tab' },
        { ']t / [t', 'Next / previous Miller tab' },
        { 'g1 – g9', 'Jump to Miller tab 1–9' },
        { '<C-s> / :w', 'Save modal edits (rename / create / delete)' },
      },
    },
  }

  local lines, hls = {}, {}
  local max_w = 48
  for si, sec in ipairs(sections) do
    if si > 1 then
      lines[#lines + 1] = ''
    end
    local hdr = '  ' .. sec.title
    lines[#lines + 1] = hdr
    hls[#hls + 1] = { #lines - 1, 2, #hdr, 'NvTitle' }
    for _, r in ipairs(sec.rows) do
      local key_pad = ('  %-15s  %s'):format(r[1], r[2])
      lines[#lines + 1] = key_pad
      local row = #lines - 1
      hls[#hls + 1] = { row, 2, 2 + #r[1], 'NvKey' }
      hls[#hls + 1] = { row, 19, #key_pad, 'Normal' }
      max_w = math.max(max_w, vim.fn.strdisplaywidth(key_pad) + 2)
    end
  end

  local handle = NVUi.float { enter = true, border = 'solid', zindex = 95, backdrop = true }
  local w = math.min(max_w, vim.o.columns - 6)
  local h = math.min(#lines, vim.o.lines - 6)
  local row = math.max(1, math.floor((vim.o.lines - 1 - h) / 2))
  local col = math.max(1, math.floor((vim.o.columns - w) / 2))

  vim.bo[handle.buf].modifiable = true
  vim.api.nvim_buf_set_lines(handle.buf, 0, -1, false, lines)
  vim.bo[handle.buf].modifiable = false
  for _, hl in ipairs(hls) do
    pcall(vim.api.nvim_buf_set_extmark, handle.buf, handle.ns, hl[1], hl[2], { end_col = hl[3], hl_group = hl[4] })
  end

  vim.api.nvim_win_set_config(handle.win, {
    relative = 'editor',
    row = row,
    col = col,
    width = w,
    height = h,
    title = { { ' 󰉋 Miller Keymaps ', 'NvPopupTitle' } },
    title_pos = 'center',
    footer = { { ' q / Esc close ', 'NvMuted' } },
    footer_pos = 'center',
  })
  vim.wo[handle.win].winhighlight = 'Normal:NvRaised,NormalNC:NvRaised,FloatBorder:NvRaisedBorder,FloatTitle:NvPopupTitle,FloatFooter:NvMuted,EndOfBuffer:NvRaised'
  vim.wo[handle.win].cursorline = false

  local function close_help()
    NVUi.close(handle)
    if valid(state.center_win) then
      pcall(vim.api.nvim_set_current_win, state.center_win)
    end
  end
  handle.on_close = close_help
  for _, lhs in ipairs { 'q', '<Esc>', '?', 'g?' } do
    vim.keymap.set('n', lhs, close_help, { buffer = handle.buf, nowait = true, silent = true })
  end
end

-- ── center buffer keymaps & autocmds ───────────────────────────────────────

attach_center_keymaps = function(buf)
  local function map(mode, lhs, rhs, desc)
    vim.keymap.set(mode, lhs, rhs, { buffer = buf, nowait = true, silent = true, desc = 'Miller: ' .. desc })
  end

  -- Directory navigation using your same window-navigation chords
  map('n', '<C-h>', go_parent, 'Parent directory')
  map('n', '<C-l>', enter_dir_only, 'Enter directory')
  map('n', '<CR>', open_or_enter, 'Open file / enter directory')
  map('n', '-', go_parent, 'Parent directory')

  -- Scroll the preview pane with Alt+j / Alt+k (and scroll_ctx keys)
  local function scroll_preview(key, count)
    return function()
      if valid(state.preview_win) then
        local cur = vim.api.nvim_get_current_win()
        vim.api.nvim_win_call(state.preview_win, function()
          pcall(vim.cmd, ('normal! %d%s'):format(count, key))
        end)
        if valid(cur) and vim.api.nvim_get_current_win() ~= cur then
          pcall(vim.api.nvim_set_current_win, cur)
        end
      end
    end
  end
  map({ 'n', 'v' }, NVKeymaps.scroll.down, scroll_preview('\x05', 5), 'Scroll preview down')
  map({ 'n', 'v' }, NVKeymaps.scroll.up, scroll_preview('\x19', 5), 'Scroll preview up')
  map({ 'n', 'v' }, NVKeymaps.scroll_ctx.down, scroll_preview('\x05', 2), 'Scroll preview down a bit')
  map({ 'n', 'v' }, NVKeymaps.scroll_ctx.up, scroll_preview('\x19', 2), 'Scroll preview up a bit')

  -- Live Yazi-style column filter
  map('n', 'f', open_filter, 'Filter column')
  map('n', 'F', function()
    apply_filter ''
  end, 'Clear filter')

  -- Yazi-style selection & cut/copy/paste staging (keeps y/d/p for modal edit)
  map('n', '<Space>', function()
    local row = vim.api.nvim_win_get_cursor(0)[1]
    toggle_mark_lines(row, row)
    local total = vim.api.nvim_buf_line_count(buf)
    if row < total then
      pcall(vim.api.nvim_win_set_cursor, 0, { row + 1, 0 })
    end
  end, 'Toggle mark')
  map('x', '<Space>', function()
    local a, b = vim.fn.line 'v', vim.fn.line '.'
    if a > b then
      a, b = b, a
    end
    toggle_mark_lines(a, b)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'n', false)
  end, 'Toggle mark on selection')
  map('n', 'gy', function()
    stage_paths 'copy'
  end, 'Stage copy')
  map('n', 'gx', function()
    stage_paths 'cut'
  end, 'Stage cut')
  map('n', 'gp', paste_staged, 'Paste staged')
  map('n', 'gX', clear_staging, 'Clear marks & staging')
  map('n', 'gu', clear_staging, 'Unstage & clear marks')
  map('n', '<Esc>', function()
    if count_marks() > 0 then
      if state.tabs[state.active_tab] then
        state.tabs[state.active_tab].marks = {}
      end
      refresh_winbars()
      refresh_stage_marks()
      return
    end
    if NVEditing and NVEditing.esc then
      NVEditing.esc()
    end
  end, 'Clear selection marks')

  -- Yazi-style virtual tabs inside Miller (g1-g9 keeps 1-9 free for Vim counts)
  map('n', 'gt', new_miller_tab, 'New Miller tab')
  map('n', 'gT', close_miller_tab, 'Close Miller tab')
  map('n', ']t', function()
    switch_miller_tab(state.active_tab + 1)
  end, 'Next Miller tab')
  map('n', '[t', function()
    switch_miller_tab(state.active_tab - 1)
  end, 'Previous Miller tab')
  for i = 1, 9 do
    map('n', 'g' .. i, function()
      if i <= #state.tabs then
        switch_miller_tab(i)
      end
    end, 'Go to Miller tab ' .. i)
  end

  -- Quick jumps & cheatsheet
  map('n', 'gh', function()
    load_dir(vim.env.HOME or '~')
  end, 'Go to home directory')
  map('n', 'gc', function()
    load_dir((vim.env.XDG_CONFIG_HOME or ((vim.env.HOME or '~') .. '/.config')))
  end, 'Go to ~/.config')
  map('n', 'gr', function()
    local git_dir = vim.fs.find('.git', { upward = true, path = state.dir or vim.fn.getcwd() })[1]
    load_dir(git_dir and vim.fs.dirname(git_dir) or vim.fn.getcwd())
  end, 'Go to git root / cwd')
  map('n', 'g.', function()
    require('canola').toggle_hidden()
  end, 'Toggle hidden dotfiles')
  map('n', '?', open_cheatsheet, 'Show Miller keymaps')
  map('n', 'g?', open_cheatsheet, 'Show Miller keymaps')

  -- Save edits in Miller without triggering canola's default <C-s> vsplit
  local function save_edits()
    if vim.fn.mode():sub(1, 1) == 'i' then
      vim.cmd 'stopinsert'
    end
    require('canola').save(nil, function(err)
      if err then
        NVMessages.error('Save failed: ' .. tostring(err))
      else
        NVBuffers.prune_deleted()
      end
      if state.open then
        vim.schedule(function()
          render_parent()
          refresh_winbars()
          refresh_stage_marks()
          update_preview_now()
        end)
      end
    end)
  end
  map({ 'n', 'i' }, '<C-s>', save_edits, 'Save changes')

  local group = vim.api.nvim_create_augroup('NVMillerCenter_' .. buf, { clear = true })
  vim.api.nvim_create_autocmd('CursorMoved', {
    group = group,
    buffer = buf,
    callback = function()
      if state.open then
        schedule_preview()
        pcall(vim.cmd, 'redrawstatus')
      end
    end,
  })
  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'BufWinEnter', 'BufWritePost' }, {
    group = group,
    buffer = buf,
    callback = function()
      if state.open then
        vim.schedule(function()
          refresh_stage_marks()
        end)
      end
    end,
  })
  vim.api.nvim_create_autocmd('BufWritePost', {
    group = group,
    buffer = buf,
    callback = function()
      NVBuffers.prune_deleted()
      if state.open then
        vim.schedule(function()
          render_parent()
          refresh_winbars()
          refresh_stage_marks()
          update_preview_now()
        end)
      end
    end,
  })
end

-- ── open / close / resize ──────────────────────────────────────────────────

function NVMiller.is_open()
  return state.open and state.tab ~= nil and vim.api.nvim_tabpage_is_valid(state.tab) and valid(state.center_win)
end

---@param tab? integer
---@param opts? { force?: boolean, reset?: boolean }
---@return boolean
function NVMiller.close(tab, opts)
  local target_tab = tab or state.tab
  if not state.open and not is_miller_tab(target_tab) then
    return false
  end
  local force = opts and opts.force
  local reset = opts and opts.reset
  if not force and state.center_buf and vim.api.nvim_buf_is_valid(state.center_buf) and vim.bo[state.center_buf].modified then
    NVDialogs.select({
      title = 'Unsaved directory changes',
      message = vim.fn.fnamemodify(state.dir or '', ':~'),
      options = { 'Save', 'Discard', 'Cancel' },
      shortcuts = { s = 'Save', y = 'Save', d = 'Discard', n = 'Discard', c = 'Cancel' },
      initial_index = 1,
      min_width = 42,
    }, function(choice)
      if choice == 'Save' then
        require('canola').save(nil, function(err)
          if not err then
            NVBuffers.prune_deleted()
            NVMiller.close(target_tab, { force = true, reset = reset })
          end
        end)
      elseif choice == 'Discard' then
        pcall(function()
          require('canola').discard_all_changes()
        end)
        NVMiller.close(target_tab, { force = true, reset = reset })
      end
    end)
    return true
  end
  if reset then
    state.tabs = {}
    state.active_tab = 1
    state.last_dir = nil
    state.dir = nil
    state.stage = { mode = nil, paths = {} }
  else
    save_active_tab()
  end
  state.open = false
  state.preview_key = nil
  state.filter = ''
  restore_top_bar()
  if state.preview_timer then
    state.preview_timer:stop()
    state.preview_timer:close()
    state.preview_timer = nil
  end
  if state.preview_win then
    NVPreview.clear_image(state.preview_win)
  end
  if target_tab and vim.api.nvim_tabpage_is_valid(target_tab) then
    pcall(vim.api.nvim_set_current_tabpage, target_tab)
    pcall(vim.cmd, 'tabclose')
  end
  state.tab = nil
  state.parent_win = nil
  state.parent_buf = nil
  state.center_win = nil
  state.center_buf = nil
  state.preview_win = nil
  state.preview_buf = nil
  if state.source_tab and vim.api.nvim_tabpage_is_valid(state.source_tab) then
    pcall(vim.api.nvim_set_current_tabpage, state.source_tab)
  end
  if valid(state.source_win) then
    pcall(vim.api.nvim_set_current_win, state.source_win)
  end
  state.source_tab = nil
  state.source_win = nil
  return true
end

---@param dir? string
---@param focus_name? string
function NVMiller.open(dir, focus_name)
  if NVMiller.is_open() then
    vim.api.nvim_set_current_tabpage(state.tab)
    if dir then
      load_dir(dir, focus_name)
    else
      vim.api.nvim_set_current_win(state.center_win)
    end
    return
  end

  if not dir then
    local saved = state.tabs[state.active_tab]
    if saved and saved.dir and vim.uv.fs_stat(saved.dir) then
      dir = saved.dir
      focus_name = focus_name or saved.focus_name
    elseif state.last_dir and vim.uv.fs_stat(state.last_dir) then
      dir = state.last_dir
    else
      local content_win = (NVSlots and NVSlots.content_win and NVSlots.content_win()) or vim.api.nvim_get_current_win()
      local cur_buf = valid(content_win) and vim.api.nvim_win_get_buf(content_win) or vim.api.nvim_get_current_buf()
      local cur_name = vim.api.nvim_buf_get_name(cur_buf)
      if vim.bo[cur_buf].buftype == '' and cur_name ~= '' then
        dir = vim.fs.dirname(cur_name)
        focus_name = vim.fs.basename(cur_name)
      else
        dir = vim.fn.getcwd()
      end
    end
  end
  if #state.tabs == 0 then
    state.tabs = { { dir = norm_dir(dir), filter = '', focus_name = focus_name, marks = {} } }
    state.active_tab = 1
  else
    state.tabs[state.active_tab].dir = norm_dir(dir)
    state.tabs[state.active_tab].focus_name = focus_name
    state.tabs[state.active_tab].marks = state.tabs[state.active_tab].marks or {}
  end

  state.source_tab = vim.api.nvim_get_current_tabpage()
  state.source_win = vim.api.nvim_get_current_win()

  vim.cmd 'tabnew'
  state.tab = vim.api.nvim_get_current_tabpage()
  vim.t[state.tab].nv_miller = true
  state.open = true

  -- Left: parent column (20%, regular Normal background)
  state.parent_win = vim.api.nvim_get_current_win()
  state.parent_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[state.parent_buf].buftype = 'nofile'
  vim.bo[state.parent_buf].bufhidden = 'wipe'
  vim.bo[state.parent_buf].swapfile = false
  local scratch = vim.api.nvim_win_get_buf(state.parent_win)
  vim.api.nvim_win_set_buf(state.parent_win, state.parent_buf)
  if vim.api.nvim_buf_is_valid(scratch) and scratch ~= state.parent_buf then
    pcall(vim.api.nvim_buf_delete, scratch, { force = true })
  end
  vim.wo[state.parent_win].number = false
  vim.wo[state.parent_win].relativenumber = false
  vim.wo[state.parent_win].signcolumn = 'no'
  vim.wo[state.parent_win].foldcolumn = '0'
  vim.wo[state.parent_win].cursorline = true
  vim.wo[state.parent_win].wrap = false
  vim.wo[state.parent_win].winfixwidth = true

  -- Center: canola editable buffer (30%, regular Normal background)
  vim.cmd 'rightbelow vsplit'
  state.center_win = vim.api.nvim_get_current_win()
  local placeholder = vim.api.nvim_create_buf(false, true)
  vim.bo[placeholder].bufhidden = 'wipe'
  vim.api.nvim_win_set_buf(state.center_win, placeholder)
  vim.wo[state.center_win].number = false
  vim.wo[state.center_win].relativenumber = false
  vim.wo[state.center_win].signcolumn = 'no'
  vim.wo[state.center_win].foldcolumn = '0'
  vim.wo[state.center_win].cursorline = true
  vim.wo[state.center_win].wrap = false
  vim.wo[state.center_win].winfixwidth = true

  -- Right: preview column (50%, same Normal background + centered pill title)
  vim.cmd 'rightbelow vsplit'
  state.preview_win = vim.api.nvim_get_current_win()
  state.preview_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[state.preview_buf].buftype = 'nofile'
  vim.bo[state.preview_buf].bufhidden = 'wipe'
  vim.bo[state.preview_buf].swapfile = false
  vim.api.nvim_win_set_buf(state.preview_win, state.preview_buf)
  vim.wo[state.preview_win].number = true
  vim.wo[state.preview_win].relativenumber = false
  vim.wo[state.preview_win].signcolumn = 'no'
  vim.wo[state.preview_win].foldcolumn = '0'
  vim.wo[state.preview_win].wrap = false
  vim.wo[state.preview_win].spell = false
  vim.wo[state.preview_win].winhighlight = 'WinBar:Normal,WinBarNC:Normal'

  resize_columns()
  load_dir(dir, focus_name)
end

function NVMiller.toggle()
  if NVMiller.is_open() then
    NVMiller.close()
  else
    NVMiller.open()
  end
end

--- Open Miller directly at the active editor buffer's directory (focused on it).
function NVMiller.open_current_file()
  local win = (NVMiller.is_open() and valid(state.source_win)) and state.source_win
    or (NVSlots and NVSlots.content_win and NVSlots.content_win())
    or vim.api.nvim_get_current_win()
  local dir, focus_name = vim.fn.getcwd(), nil
  if valid(win) then
    local buf = vim.api.nvim_win_get_buf(win)
    local name = vim.api.nvim_buf_get_name(buf)
    if vim.bo[buf].buftype == '' and name ~= '' then
      dir = vim.fs.dirname(name)
      focus_name = vim.fs.basename(name)
    end
  end
  NVMiller.open(dir, focus_name)
end

function NVMiller.tab_count()
  return #state.tabs
end

local uid_cache, gid_cache = {}, {}

local function lookup_passwd(file, id)
  local fd = io.open(file, 'r')
  if not fd then
    return nil
  end
  for line in fd:lines() do
    local name, num = line:match '^([^:]+):[^:]*:(%d+):'
    if num and tonumber(num) == id then
      fd:close()
      return name
    end
  end
  fd:close()
  return nil
end

local function uid_name(uid)
  if uid_cache[uid] == nil then
    uid_cache[uid] = lookup_passwd('/etc/passwd', uid) or tostring(uid)
  end
  return uid_cache[uid]
end

local function gid_name(gid)
  if gid_cache[gid] == nil then
    gid_cache[gid] = lookup_passwd('/etc/group', gid) or tostring(gid)
  end
  return gid_cache[gid]
end

local function format_perms_statusline(mode, ftype)
  local bit = require 'bit'
  local perms = bit.band(mode, 0x1ff)
  local first_ch, first_hl = '.', 'NvStMuted'
  if ftype == 'directory' then
    first_ch, first_hl = 'd', 'NvBlue'
  elseif ftype == 'link' then
    first_ch, first_hl = 'l', 'NvCyan'
  end
  local out = { ('%%#%s#%s'):format(first_hl, first_ch) }
  local bits = {
    { 0x100, 'r', 'NvYellow' },
    { 0x080, 'w', 'NvRed' },
    { 0x040, 'x', 'NvGreen' },
    { 0x020, 'r', 'NvYellow' },
    { 0x010, 'w', 'NvRed' },
    { 0x008, 'x', 'NvGreen' },
    { 0x004, 'r', 'NvYellow' },
    { 0x002, 'w', 'NvRed' },
    { 0x001, 'x', 'NvGreen' },
  }
  for _, b in ipairs(bits) do
    if bit.band(perms, b[1]) ~= 0 then
      out[#out + 1] = ('%%#%s#%s'):format(b[3], b[2])
    else
      out[#out + 1] = '%#NvStMuted#-'
    end
  end
  local octal = ('%04o'):format(perms)
  return table.concat(out) .. ' %#NvStMuted#' .. octal .. '%#NvSt#'
end

--- Right-side lualine metadata for the hovered entry: `user:group drwxrwx--- 0770`.
---@return string
function NVMiller.entry_meta_statusline()
  if not NVMiller.is_open() then
    return ''
  end
  local _, full = cursor_entry_abs()
  if not full then
    return ''
  end
  local st = vim.uv.fs_lstat(full)
  if not st then
    return ''
  end
  local user = uid_name(st.uid):gsub('%%', '%%%%')
  local group = gid_name(st.gid):gsub('%%', '%%%%')
  local perms = format_perms_statusline(st.mode or 0, st.type)
  return ('%%#NvMagenta#%s%%#NvStMuted#:%%#NvMagenta#%s %s'):format(user, group, perms)
end

--- Formatted Miller left statusline: tabs, active filter, and mark/stage badges.
---@return string
function NVMiller.left_statusline()
  if not NVMiller.is_open() then
    return ''
  end
  local parts = {}
  if #state.tabs > 1 then
    local chips = {}
    for i, t in ipairs(state.tabs) do
      local d = (i == state.active_tab and state.dir) or t.dir or ''
      local name = d == '/' and '/' or vim.fn.fnamemodify(d, ':t')
      name = name:gsub('%%', '%%%%')
      if i == state.active_tab then
        chips[#chips + 1] = ('%%#NvChipPurple# %d:%s %%#NvSt#'):format(i, name)
      else
        chips[#chips + 1] = ('%%#NvStMuted# %d:%s %%#NvSt#'):format(i, name)
      end
    end
    parts[#parts + 1] = table.concat(chips, ' ')
  end
  if state.filter and state.filter ~= '' then
    parts[#parts + 1] = ('%%#NvMagenta#(filter: %s)%%#NvSt#'):format(state.filter:gsub('%%', '%%%%'))
  end
  local m = count_marks()
  if m > 0 then
    parts[#parts + 1] = ('%%#NvYellow#● %d%%#NvSt#'):format(m)
  end
  if state.stage.mode and #state.stage.paths > 0 then
    local hl = state.stage.mode == 'cut' and 'NvRed' or 'NvGreen'
    parts[#parts + 1] = ('%%#%s#● %d %s%%#NvSt#'):format(hl, #state.stage.paths, state.stage.mode)
  end
  return table.concat(parts, '  ')
end

function NVMiller.setup()
  if NVTabs and NVTabs.register_type then
    NVTabs.register_type {
      name = 'miller',
      is_temporary = true,
      is_match = is_miller_tab,
      close_hook = function(tab)
        return NVMiller.close(tab, { force = true })
      end,
      user_close_hook = function(tab)
        return NVMiller.close(tab, { reset = true })
      end,
    }
  end
  if NVClose and NVClose.register then
    NVClose.register('miller', function()
      if is_miller_tab(vim.api.nvim_get_current_tabpage()) then
        return NVMiller.close(nil, { reset = true })
      end
      return false
    end)
  end

  K.map {
    '<A-e>',
    'Toggle Miller file explorer (persists dir & tabs)',
    function()
      NVMiller.toggle()
    end,
    mode = { 'n', 'v' },
  }
  K.map {
    '<A-E>',
    'Miller file explorer at current file dir',
    function()
      NVMiller.open_current_file()
    end,
    mode = { 'n', 'v' },
  }

  local group = vim.api.nvim_create_augroup('NVMiller', { clear = true })
  vim.api.nvim_create_autocmd('VimResized', {
    group = group,
    callback = function()
      if NVMiller.is_open() then
        resize_columns()
        refresh_winbars()
        update_preview_now()
      end
    end,
  })
  vim.api.nvim_create_autocmd('TabEnter', {
    group = group,
    callback = function()
      if NVMiller.is_open() and is_miller_tab(vim.api.nvim_get_current_tabpage()) then
        show_top_bar()
      else
        restore_top_bar()
      end
    end,
  })
  vim.api.nvim_create_autocmd('TabClosed', {
    group = group,
    callback = function()
      if state.open and not (state.tab and vim.api.nvim_tabpage_is_valid(state.tab)) then
        state.open = false
  state.preview_key = nil
        state.tab = nil
        state.filter = ''
        restore_top_bar()
        if state.preview_win then
          NVPreview.clear_image(state.preview_win)
        end
      end
    end,
  })
end

return NVMiller
