-- Native 3-column Miller file explorer built over `canola.nvim` + `NVPreview`.
--
-- Opens as a full-screen temporary tab (registered in `NVTabs`, like `NVCompare`)
-- with real split borders (`WinSeparator`) and a 15% / 38% / 47% layout:
--   Parent | Current editable Canola buffer | Live Preview
--
-- Combines Canola's Vim modal directory editing (`i/a/o/dd/cw/yy/p/u/<C-s>/:w`)
-- with Yazi-grade navigation, jumping, completion, git status, trash, and sudo:
--   Navigation:  <C-h>/<C-l>/-/<CR>, H/L history, Z zoxide, g/ path jump (Tab completion),
--                m/' persistent bookmarks, gh/gc/gn/gr/gd/g~ quick jumps, s/S find & grep
--   View:        f/F live filter, g. hidden toggle, ,/gs sort menu, K detailed info
--   Selection:   <Space> mark (n/x), <C-a> select all, gy/gx/gp/gu/gX async safe staging
--   Quick ops:   ga create (Tab completion), gR rename/move (Tab completion), gD trash,
--                g! permanent delete, gm chmod, gl symlink, go open menu, gS edit as root,
--                Y copy path menu, ! shell command, $ terminal in dir
--   Tabs:        gt/gT/]t/[t/g1-9 virtual tabs with independent history, filter & marks

NVMiller = {}

local sudo = require 'features.files.sudo'

local PARENT_NS = vim.api.nvim_create_namespace 'nvmiller_parent'
local STAGE_NS = vim.api.nvim_create_namespace 'nvmiller_stage'
local LINK_NS = vim.api.nvim_create_namespace 'nvmiller_links'
local GIT_NS = vim.api.nvim_create_namespace 'nvmiller_git'

local BOOKMARKS_PATH = vim.fn.stdpath 'state' .. '/miller-bookmarks.json'

local state = {
  open = false,
  tab = nil, ---@type integer?
  dir = nil, ---@type string?
  last_dir = nil, ---@type string?
  filter = '',
  sort_label = 'name',
  sort_desc = false,
  root_mode = false,
  source_tab = nil, ---@type integer?
  source_win = nil, ---@type WinID?
  parent_win = nil, ---@type WinID?
  parent_buf = nil, ---@type BufID?
  center_win = nil, ---@type WinID?
  center_buf = nil, ---@type BufID?
  preview_win = nil, ---@type WinID?
  preview_buf = nil, ---@type BufID?
  preview_timer = nil,
  preview_key = nil,
  load_gen = 0,
  filter_gen = 0,
  git_gen = 0,
  git = { root = nil, branch = nil, files = {}, dirs = {} },
  stage = { mode = nil, paths = {} }, ---@type { mode: 'copy'|'cut'|nil, paths: string[] }
  tabs = {}, ---@type { dir: string, filter: string, focus_name?: string, marks: table<string, boolean>, history: { dir: string, focus_name?: string }[], hist_idx: integer }[]
  active_tab = 1,
  hidden_hooked = false,
  confirm_hooked = false,
  prev_showtabline = nil,
  prev_tabline = nil,
}

-- ── small helpers ──────────────────────────────────────────────────────────

local function valid(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

local function is_miller_tab(tab)
  local t = tab or 0
  if t ~= 0 and not vim.api.nvim_tabpage_is_valid(t) then
    return false
  end
  return vim.t[t].nv_miller == true
end

local function norm_dir(path)
  if not path or path == '' then
    return vim.fn.getcwd()
  end
  local p = vim.fs.normalize(vim.fn.fnamemodify(path, ':p'))
  if #p > 1 then
    p = p:gsub('/+$', '')
  end
  return p
end

local function join_path(dir, name)
  if not dir or dir == '' then
    return name or ''
  end
  if not name or name == '' then
    return dir
  end
  return vim.fs.joinpath(dir, name)
end

local function is_synthetic_entry(entry)
  return not entry or not entry.name or entry.name == '' or entry.name == '..' or entry.id == 0
end

local function active_tab_obj()
  local t = state.tabs[state.active_tab]
  if not t then
    return nil
  end
  t.marks = t.marks or {}
  t.history = t.history or {}
  t.hist_idx = t.hist_idx or 0
  return t
end

local function current_marks()
  local t = active_tab_obj()
  return t and t.marks or {}
end

local function count_marks()
  local n = 0
  for _ in pairs(current_marks()) do
    n = n + 1
  end
  return n
end

local function is_subpath(parent, child)
  local p = vim.uv.fs_realpath(parent) or norm_dir(parent)
  local c = vim.uv.fs_realpath(child) or norm_dir(child)
  if p == c then
    return true
  end
  if p == '/' then
    return c:sub(1, 1) == '/'
  end
  return c:sub(1, #p + 1) == p .. '/'
end

local function same_fs_path(a, b)
  local ra = vim.uv.fs_realpath(a) or norm_dir(a)
  local rb = vim.uv.fs_realpath(b) or norm_dir(b)
  return ra == rb
end

local function show_hidden_dotfiles()
  local ok, cfg = pcall(require, 'canola.config')
  if ok and cfg and cfg.hidden then
    return not cfg.hidden.enabled
  end
  return false
end

local function is_hidden_name(name)
  local ok, cfg = pcall(require, 'canola.config')
  if not (ok and cfg and cfg.hidden) then
    return name:sub(1, 1) == '.'
  end
  for _, pat in ipairs(cfg.hidden.always or {}) do
    if name:match(pat) then
      return true
    end
  end
  if cfg.hidden.enabled then
    for _, pat in ipairs(cfg.hidden.patterns or { '^%.' }) do
      if name:match(pat) then
        return true
      end
    end
  end
  return false
end

local function has_modified_canola_bufs()
  local ok, view = pcall(require, 'canola.view')
  if ok and view and type(view.get_all_buffers) == 'function' then
    for _, b in ipairs(view.get_all_buffers()) do
      if vim.api.nvim_buf_is_valid(b) and vim.bo[b].modified then
        return true
      end
    end
  end
  return state.center_buf ~= nil and vim.api.nvim_buf_is_valid(state.center_buf) and vim.bo[state.center_buf].modified
end

local function guard_unsaved(action_cb)
  if not has_modified_canola_bufs() then
    return action_cb()
  end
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
        if err then
          if tostring(err) ~= 'Canceled' then
            NVMessages.error('Save failed: ' .. tostring(err))
          end
          return
        end
        NVBuffers.prune_deleted()
        action_cb()
      end)
    elseif choice == 'Discard' then
      pcall(function()
        require('canola').discard_all_changes()
      end)
      vim.schedule(action_cb)
    end
  end)
end

-- ── canola hooks (filter + confirmation docket) ────────────────────────────

local function ensure_canola_hooks()
  local canola = require 'canola'
  local config = require 'canola.config'

  if not state.hidden_hooked and not has_modified_canola_bufs() then
    canola.set_is_hidden_file(function(name, bufnr)
      -- `..` is hidden permanently via hidden.always; Miller has a parent column.
      if name == '..' then
        return true
      end
      if is_hidden_name(name) then
        -- While filtering, only reveal dotfiles if the query explicitly starts with `.`.
        if not (state.open and state.filter ~= '' and state.filter:sub(1, 1) == '.' and bufnr == state.center_buf) then
          return true
        end
      end
      if state.open and state.filter ~= '' and bufnr == state.center_buf then
        return name:lower():find(state.filter:lower(), 1, true) == nil
      end
      return false
    end)
    state.hidden_hooked = true
  end

  if not state.confirm_hooked then
    local ok_conf, confirmation = pcall(require, 'canola.mutator.confirmation')
    if ok_conf and type(confirmation.show) == 'function' then
      local columns = require 'canola.columns'
      local util = require 'canola.util'
      confirmation.show = vim.schedule_wrap(function(actions, should_confirm, cb)
        if should_confirm == false or #actions == 0 then
          cb(true)
          return
        end
        if should_confirm == nil then
          if config.confirm == false then
            cb(true)
            return
          end
          if config.confirm == 'delete' then
            local has_del = false
            for _, a in ipairs(actions) do
              if a.type == 'delete' then
                has_del = true
                break
              end
            end
            if not has_del then
              cb(true)
              return
            end
          end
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
          local ok_line, line = pcall(function()
            local adapter = util.get_adapter_for_action(action)
            if action.type == 'change' then
              return columns.render_change_action(adapter, action)
            end
            return adapter.render_action(action)
          end)
          local clean = ok_line and vim.trim((line or ''):gsub('\n', '')):gsub(' %-> ', ' → ') or tostring(action.type or 'CHANGE')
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
      state.confirm_hooked = true
    end
  end
end

-- ── column sizing (15% / 38% / 47%) ────────────────────────────────────────

local function resize_columns()
  if not (state.open and valid(state.parent_win) and valid(state.center_win) and valid(state.preview_win)) then
    return
  end
  local total = math.max(36, vim.o.columns - 2)
  local w_left = math.max(12, math.min(28, math.floor(total * 0.15)))
  local w_center = math.max(22, math.floor(total * 0.38))
  if w_left + w_center > total - 16 then
    w_center = math.max(16, total - w_left - 16)
  end
  pcall(vim.api.nvim_win_resize, state.parent_win, w_left, -1)
  pcall(vim.api.nvim_win_resize, state.center_win, w_center, -1)
end

-- ── top bar & winbars ──────────────────────────────────────────────────────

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
  if not NVMiller.is_active_tab() then
    return ''
  end
  local dir = vim.fn.fnamemodify(state.dir or '', ':~'):gsub('%%', '%%%%')
  local badges = {}
  if state.root_mode then
    badges[#badges + 1] = '%#NvChipRed# ROOT %#NvTabStrip#'
  end
  if has_modified_canola_bufs() then
    badges[#badges + 1] = '%#NvChipYellow# MOD %#NvTabStrip#'
  end
  if state.git.branch and state.git.branch ~= '' then
    badges[#badges + 1] = ('%%#NvChipBlue# 󰊢 %s %%#NvTabStrip#'):format(state.git.branch:gsub('%%', '%%%%'))
  end
  if show_hidden_dotfiles() then
    badges[#badges + 1] = '%#NvMuted# .all %#NvTabStrip#'
  end
  if state.sort_label ~= 'name' or state.sort_desc then
    badges[#badges + 1] = ('%%#NvMuted# sort:%s%s %%#NvTabStrip#'):format(state.sort_label, state.sort_desc and '↓' or '↑')
  end
  local badge_str = #badges > 0 and ('  ' .. table.concat(badges, ' ')) or ''
  local left = ('%%#NvTabStrip# %%#NvIcon#󰉋 %%#NvTabActive#%s%%#NvTabStrip#%s'):format(dir, badge_str)
  local hint_spec = {
    { 'C-h/l', 'dir' },
    { 'H/L', 'hist' },
    { 'Z/g/', 'jump' },
    { 'ga/gR', 'edit' },
    { 'f', 'filter' },
    { 'SPC', 'mark' },
    { '?', 'help' },
    { 'A-e', 'hide' },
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

-- ── git status overlay for Miller ──────────────────────────────────────────

-- Git status letters sit at end-of-line; selection/staging uses the left
-- sign column block, so the two never look alike.
local GIT_BADGE = {
  M = { ' M', 'NvYellow' },
  A = { ' A', 'NvGreen' },
  D = { ' D', 'NvRed' },
  R = { ' R', 'NvYellow' },
  C = { ' C', 'NvYellow' },
  U = { ' U', 'NvRed' },
  ['?'] = { ' ?', 'NvCyan' },
}

local STAGE_BLOCK = '█' -- solid left-bar block in the sign column

local refresh_stage_marks

local function refresh_git_status()
  if not (state.open and state.dir) then
    return
  end
  state.git_gen = state.git_gen + 1
  local gen = state.git_gen
  local dir = state.dir
  local in_repo, branch = NVFS.git_branch(dir)
  if not in_repo then
    state.git = { root = nil, branch = nil, files = {}, dirs = {} }
    refresh_winbars()
    if state.center_buf and vim.api.nvim_buf_is_valid(state.center_buf) then
      vim.api.nvim_buf_clear_namespace(state.center_buf, GIT_NS, 0, -1)
    end
    return
  end
  state.git.branch = branch
  refresh_winbars()

  local env = vim.tbl_extend('force', vim.fn.environ(), { GIT_OPTIONAL_LOCKS = '0' })
  vim.system({ 'git', '-C', dir, 'rev-parse', '--show-toplevel' }, { text = true, timeout = 3000, env = env }, function(top)
    if gen ~= state.git_gen or not top or top.code ~= 0 then
      return
    end
    local root = norm_dir(vim.trim(top.stdout or ''))
    vim.system(
      { 'git', '-C', root, 'status', '--porcelain=v1', '-z', '--untracked-files=normal' },
      { text = true, timeout = 4000, env = env },
      function(res)
        if gen ~= state.git_gen or not res or res.code ~= 0 then
          return
        end
        local files, dirs = {}, {}
        local recs = vim.split(res.stdout or '', '\0', { plain = true })
        local i = 1
        while i <= #recs do
          local rec = recs[i]
          if #rec >= 4 then
            local x, y, rel = rec:sub(1, 1), rec:sub(2, 2), rec:sub(4)
            if x == 'R' or x == 'C' or y == 'R' or y == 'C' then
              i = i + 1
            end
            local abs = norm_dir(vim.fs.joinpath(root, rel))
            local code = (y ~= ' ' and y ~= '?') and y or (x ~= ' ' and x or '?')
            files[abs] = code
            local cur = vim.fs.dirname(abs)
            while cur and #cur >= #root do
              dirs[cur] = dirs[cur] or code
              if cur == root then
                break
              end
              local next_cur = vim.fs.dirname(cur)
              if not next_cur or next_cur == cur then
                break
              end
              cur = next_cur
            end
          end
          i = i + 1
        end
        vim.schedule(function()
          if gen ~= state.git_gen or not state.open then
            return
          end
          state.git = { root = root, branch = branch, files = files, dirs = dirs }
          refresh_winbars()
          refresh_stage_marks()
        end)
      end
    )
  end)
end

-- ── marks, staging, symlink & git extmarks ─────────────────────────────────

local function cursor_entry_abs()
  if not (valid(state.center_win) and state.dir) then
    return nil, nil
  end
  if state.root_mode then
    local row = vim.api.nvim_win_get_cursor(state.center_win)[1]
    local entries = state.center_buf and vim.b[state.center_buf].nv_root_entries or nil
    local entry = entries and entries[row] or nil
    if is_synthetic_entry(entry) then
      return nil, nil
    end
    return entry, join_path(state.dir, entry.name)
  end
  local canola = require 'canola'
  local entry
  vim.api.nvim_win_call(state.center_win, function()
    entry = canola.get_cursor_entry()
  end)
  if is_synthetic_entry(entry) then
    return nil, nil
  end
  return entry, join_path(state.dir, entry.name)
end

local function entry_on_line(buf, lnum)
  if state.root_mode then
    local entries = vim.b[buf].nv_root_entries
    local entry = entries and entries[lnum] or nil
    return not is_synthetic_entry(entry) and entry or nil
  end
  local entry = require('canola').get_entry_on_line(buf, lnum)
  return not is_synthetic_entry(entry) and entry or nil
end

refresh_stage_marks = function()
  local buf = state.center_buf
  if not (buf and vim.api.nvim_buf_is_valid(buf) and state.dir) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, STAGE_NS, 0, -1)
  vim.api.nvim_buf_clear_namespace(buf, LINK_NS, 0, -1)
  vim.api.nvim_buf_clear_namespace(buf, GIT_NS, 0, -1)

  local staged = {}
  for _, p in ipairs(state.stage.paths) do
    staged[p] = state.stage.mode
  end
  local marks = current_marks()
  local line_count = vim.api.nvim_buf_line_count(buf)
  for lnum = 1, line_count do
    local entry = entry_on_line(buf, lnum)
    if entry then
      local full = join_path(state.dir, entry.name)
      -- Fix canola.nvim's upstream 3-byte highlight offset bug on symlink lines.
      if not state.root_mode and entry.type == 'link' then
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

      local gcode = state.git.files[full] or (entry.type == 'directory' and state.git.dirs[full] or nil)
      if gcode then
        local gb = GIT_BADGE[gcode] or GIT_BADGE.M
        pcall(vim.api.nvim_buf_set_extmark, buf, GIT_NS, lnum - 1, 0, {
          virt_text = { { gb[1], gb[2] } },
          virt_text_pos = 'eol',
        })
      end
      local stage_hl
      if staged[full] == 'cut' then
        stage_hl = 'NvRed'
      elseif staged[full] == 'copy' then
        stage_hl = 'NvGreen'
      elseif marks[full] then
        stage_hl = 'NvYellow'
      end
      if stage_hl then
        pcall(vim.api.nvim_buf_set_extmark, buf, STAGE_NS, lnum - 1, 0, {
          sign_text = STAGE_BLOCK,
          sign_hl_group = stage_hl,
          priority = 5000,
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
  vim.api.nvim_buf_clear_namespace(buf, PARENT_NS, 0, -1)
  local parent = vim.fs.dirname(state.dir)
  local current_name = vim.fs.basename(state.dir)
  if not parent or parent == state.dir then
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '  /' })
    vim.bo[buf].modifiable = false
    pcall(vim.api.nvim_buf_set_extmark, buf, PARENT_NS, 0, 0, { line_hl_group = 'NvCursorLine' })
    pcall(vim.api.nvim_win_set_cursor, win, { 1, 0 })
    return
  end

  local entries = {}
  local ok_dir, iter = pcall(vim.fs.dir, parent)
  if ok_dir and iter then
    for name, ftype in iter do
      if name == current_name or not is_hidden_name(name) then
        local is_dir = ftype == 'directory'
        if not is_dir and (ftype == 'link' or ftype == nil) then
          local st = vim.uv.fs_stat(join_path(parent, name))
          is_dir = st ~= nil and st.type == 'directory'
        end
        entries[#entries + 1] = { name = name, is_dir = is_dir }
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

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  for _, h in ipairs(hls) do
    pcall(vim.api.nvim_buf_set_extmark, buf, PARENT_NS, h[1], h[2], { end_col = h[3], hl_group = h[4] })
  end
  if active_row <= #lines then
    pcall(vim.api.nvim_buf_set_extmark, buf, PARENT_NS, active_row - 1, 0, { line_hl_group = 'NvCursorLine' })
  end
  pcall(vim.api.nvim_win_set_cursor, win, { active_row, 0 })
  pcall(vim.api.nvim_win_call, win, function()
    vim.cmd 'normal! zz'
  end)
end

-- ── right preview column ───────────────────────────────────────────────────

local function update_preview_now(force)
  if not (state.open and valid(state.center_win) and valid(state.preview_win) and state.dir) then
    return
  end
  local entry, full = cursor_entry_abs()
  if not entry or not full then
    state.preview_key = nil
    NVPreview.clear_buffer(state.preview_buf, state.preview_win, { '' })
    refresh_winbars ''
    return
  end
  local lst = vim.uv.fs_lstat(full)
  local st = vim.uv.fs_stat(full)
  local pw = vim.api.nvim_win_get_width(state.preview_win)
  local ph = vim.api.nvim_win_get_height(state.preview_win)
  local key = ('%s:%d:%d:%d:%dx%d:%s'):format(
    full,
    st and st.mtime and st.mtime.sec or (lst and lst.mtime and lst.mtime.sec or 0),
    st and st.mtime and st.mtime.nsec or (lst and lst.mtime and lst.mtime.nsec or 0),
    st and st.size or 0,
    pw,
    ph,
    tostring(show_hidden_dotfiles())
  )
  if not force and state.preview_key == key then
    return
  end
  state.preview_key = key
  if state.root_mode and not st and sudo.is_unreadable(state.dir) then
    NVPreview.clear_buffer(state.preview_buf, state.preview_win, {
      '  Root-owned entry',
      '',
      '  ' .. vim.fn.fnamemodify(full, ':~'),
      '',
      '  Press gS to edit with sudo, or <CR> to enter directory.',
    })
  else
    pcall(NVPreview.render_into, state.preview_buf, state.preview_win, full, { zindex = 70 })
  end
  refresh_winbars(entry.name)
end

local function schedule_preview()
  if not state.preview_timer then
    state.preview_timer = vim.uv.new_timer()
  end
  if not state.preview_timer then
    return update_preview_now()
  end
  state.preview_timer:stop()
  state.preview_timer:start(25, 0, vim.schedule_wrap(function()
    update_preview_now(false)
  end))
end

-- ── navigation, history & center canola/root buffer ────────────────────────

local attach_center_keymaps
local load_dir

local function select_entry_by_name(name)
  if not (name and valid(state.center_win) and state.center_buf and vim.api.nvim_buf_is_valid(state.center_buf)) then
    return
  end
  local count = vim.api.nvim_buf_line_count(state.center_buf)
  for lnum = 1, count do
    local entry = entry_on_line(state.center_buf, lnum)
    if entry and entry.name == name then
      pcall(vim.api.nvim_win_set_cursor, state.center_win, { lnum, 0 })
      return
    end
  end
end

local function push_history(dir, focus_name)
  local t = active_tab_obj()
  if not t then
    return
  end
  local cur = t.history[t.hist_idx]
  if cur and cur.dir == dir then
    cur.focus_name = focus_name or cur.focus_name
    return
  end
  -- Drop forward history when navigating to a new branch.
  while #t.history > t.hist_idx do
    table.remove(t.history)
  end
  t.history[#t.history + 1] = { dir = dir, focus_name = focus_name }
  if #t.history > 60 then
    table.remove(t.history, 1)
  end
  t.hist_idx = #t.history
end

local function history_step(delta)
  local t = active_tab_obj()
  if not t or #t.history == 0 then
    return
  end
  local target_idx = t.hist_idx + delta
  if target_idx < 1 or target_idx > #t.history then
    return
  end
  -- Save current cursor focus before stepping.
  local cur = t.history[t.hist_idx]
  local entry = select(1, cursor_entry_abs())
  if cur and entry then
    cur.focus_name = entry.name
  end
  t.hist_idx = target_idx
  local dest = t.history[target_idx]
  load_dir(dest.dir, dest.focus_name, { skip_history = true })
end

local function open_root_dir(dir, focus_name, gen)
  sudo.list_dir(dir, function(ok, entries, err)
    if gen ~= state.load_gen or not (state.open and valid(state.center_win)) then
      return
    end
    if not ok then
      NVMessages.error('Could not list root dir: ' .. tostring(err or 'permission denied'))
      return
    end
    table.sort(entries, function(a, b)
      local ad, bd = a.type == 'directory', b.type == 'directory'
      if ad ~= bd then
        return ad
      end
      return a.name:lower() < b.name:lower()
    end)

    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].buftype = 'nofile'
    vim.bo[buf].bufhidden = 'wipe'
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = 'nvrootdir'

    local ok_icons, mini_icons = pcall(require, 'mini.icons')
    local lines, hls = {}, {}
    local visible_entries = {}
    for _, e in ipairs(entries) do
      if not is_hidden_name(e.name) then
        visible_entries[#visible_entries + 1] = e
        local is_dir = e.type == 'directory'
        local icon, hl = is_dir and '󰉋' or '󰈔', is_dir and 'Directory' or 'Normal'
        if ok_icons then
          local ic, ihl = mini_icons.get(is_dir and 'directory' or 'file', e.name)
          if ic then
            icon, hl = ic, ihl or hl
          end
        end
        local suffix = is_dir and '/' or (e.link and (' → ' .. e.link) or '')
        local line = (' %s  %s%s'):format(icon, e.name, suffix)
        lines[#lines + 1] = line
        local row = #lines - 1
        hls[#hls + 1] = { row, 1, 1 + #icon + 1, hl }
        if is_dir then
          hls[#hls + 1] = { row, 3 + #icon, #line, 'CanolaDir' }
        end
      end
    end
    if #lines == 0 then
      lines = { '  (empty root directory)' }
    end

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.b[buf].nv_root_entries = visible_entries
    local root_ns = vim.api.nvim_create_namespace 'nvmiller_root_icons'
    for _, h in ipairs(hls) do
      pcall(vim.api.nvim_buf_set_extmark, buf, root_ns, h[1], h[2], { end_col = h[3], hl_group = h[4] })
    end

    state.root_mode = true
    state.center_buf = buf
    vim.api.nvim_win_set_buf(state.center_win, buf)
    vim.api.nvim_set_current_win(state.center_win)
    attach_center_keymaps(buf)
    if focus_name then
      select_entry_by_name(focus_name)
    end
    resize_columns()
    render_parent()
    refresh_winbars()
    refresh_stage_marks()
    update_preview_now(true)
  end)
end

local apply_filter

---@param dir string
---@param focus_name? string
---@param opts? { skip_history?: boolean, keep_filter?: string, force_nav?: boolean }
load_dir = function(dir, focus_name, opts)
  opts = opts or {}
  if not (state.open and valid(state.center_win)) then
    return
  end

  local function perform()
    if not (state.open and valid(state.center_win)) then
      return
    end
    local target = norm_dir(dir)
    if not vim.uv.fs_stat(target) and not sudo.is_unreadable(target) then
      NVMessages.warn('Directory does not exist: ' .. target)
      return
    end

    state.load_gen = state.load_gen + 1
    local gen = state.load_gen

    local prev_dir = state.dir
    if prev_dir and prev_dir ~= target then
      state.last_dir = prev_dir
    end
    state.dir = target
    state.filter = opts.keep_filter or ''
    state.preview_key = nil
    local t = active_tab_obj()
    if t then
      t.dir = target
      t.filter = state.filter
    end
    if not opts.skip_history then
      push_history(target, focus_name)
    end

    -- Root-owned unreadable directory: offer elevated listing automatically.
    if sudo.is_unreadable(target) then
      NVDialogs.select({
        title = 'Root directory',
        message = ('Permission denied: %s\nList with elevated privileges?'):format(vim.fn.fnamemodify(target, ':~')),
        options = { 'List as root', 'Cancel' },
        shortcuts = { y = 'List as root', r = 'List as root', n = 'Cancel', c = 'Cancel' },
        initial_index = 1,
      }, function(choice)
        if choice == 'List as root' then
          open_root_dir(target, focus_name, gen)
        elseif prev_dir and prev_dir ~= target then
          state.dir = prev_dir
        end
      end)
      return
    end

    state.root_mode = false
    ensure_canola_hooks()
    local canola = require 'canola'
    vim.api.nvim_set_current_win(state.center_win)

    local function after_ready()
      if gen ~= state.load_gen or not (state.open and valid(state.center_win)) then
        return
      end
      state.center_buf = vim.api.nvim_win_get_buf(state.center_win)
      local canonical = canola.get_current_dir and canola.get_current_dir(state.center_buf)
      if canonical and canonical ~= '' then
        state.dir = norm_dir(canonical)
        local cur_tab = active_tab_obj()
        if cur_tab then
          cur_tab.dir = state.dir
        end
      end
      vim.wo[state.center_win].number = false
      vim.wo[state.center_win].relativenumber = false
      vim.wo[state.center_win].signcolumn = 'yes:1'
      vim.wo[state.center_win].cursorline = true
      vim.wo[state.center_win].wrap = false
      attach_center_keymaps(state.center_buf)
      if opts.keep_filter and opts.keep_filter ~= '' then
        apply_filter(opts.keep_filter, function()
          if focus_name then
            select_entry_by_name(focus_name)
          end
          update_preview_now(true)
        end)
      else
        if focus_name then
          select_entry_by_name(focus_name)
        end
      end
      resize_columns()
      render_parent()
      refresh_winbars()
      refresh_stage_marks()
      update_preview_now(true)
      refresh_git_status()
    end

    -- Same-URL fast path: canola.open() returns early without calling its
    -- callback when the target URL is already the current buffer.
    local cur_buf = vim.api.nvim_win_get_buf(state.center_win)
    local cur_canola_dir = (vim.bo[cur_buf].filetype == 'canola' and canola.get_current_dir) and canola.get_current_dir(cur_buf) or nil
    if cur_canola_dir and norm_dir(cur_canola_dir) == target then
      require('canola.view').render_buffer_async(cur_buf, { refetch = true }, function()
        after_ready()
      end)
      return
    end

    canola.open(target, nil, after_ready)
  end

  if opts.force_nav then
    perform()
  else
    guard_unsaved(perform)
  end
end

local function reload_current(focus_name)
  if not (state.open and state.dir) then
    return
  end
  if state.root_mode then
    state.load_gen = state.load_gen + 1
    open_root_dir(state.dir, focus_name, state.load_gen)
    return
  end
  if state.center_buf and vim.api.nvim_buf_is_valid(state.center_buf) then
    require('canola.view').render_buffer_async(state.center_buf, { refetch = true }, function()
      if state.open then
        if focus_name then
          select_entry_by_name(focus_name)
        end
        render_parent()
        refresh_winbars()
        refresh_stage_marks()
        update_preview_now(true)
        refresh_git_status()
      end
    end)
  end
end

local function go_parent()
  if not state.dir then
    return
  end
  local parent = vim.fs.dirname(state.dir)
  if not parent or parent == state.dir then
    return
  end
  load_dir(parent, vim.fs.basename(state.dir))
end

local function is_entry_dir(entry, full)
  if entry.type == 'directory' then
    return true
  end
  if entry.type == 'link' then
    local st = vim.uv.fs_stat(full)
    return st ~= nil and st.type == 'directory'
  end
  return false
end

local function enter_dir_only()
  local entry, full = cursor_entry_abs()
  if not (entry and full) then
    return
  end
  if is_entry_dir(entry, full) then
    load_dir(full)
  end
end

local function open_file_in_editor(full, open_cmd)
  local lst = vim.uv.fs_lstat(full)
  local st = vim.uv.fs_stat(full)
  if not st then
    if lst and lst.type == 'link' then
      return NVMessages.warn 'Broken symlink — target does not exist'
    end
    if sudo.is_unreadable(full) then
      return NVDialogs.select({
        title = 'Root-owned file',
        message = vim.fn.fnamemodify(full, ':~'),
        options = { 'Edit as root', 'Cancel' },
        shortcuts = { y = 'Edit as root', e = 'Edit as root', n = 'Cancel', c = 'Cancel' },
        initial_index = 1,
      }, function(choice)
        if choice == 'Edit as root' then
          NVMiller.close(nil, { force = true })
          sudo.edit_file(full)
        end
      end)
    end
    return NVMessages.warn 'File no longer exists on disk'
  end
  if st.type ~= 'file' then
    return NVMessages.warn(('Cannot edit special file (%s)'):format(st.type))
  end
  if NVFS and NVFS.is_external_file and NVFS.is_external_file(full) then
    NVFS.open_external(full)
    return
  end
  guard_unsaved(function()
    NVMiller.close(nil, { force = true })
    if open_cmd then
      vim.cmd(open_cmd .. ' ' .. vim.fn.fnameescape(full))
    elseif NVSlots and NVSlots.open_file then
      NVSlots.open_file(full)
    else
      vim.cmd.edit(vim.fn.fnameescape(full))
    end
  end)
end

local function open_or_enter()
  local entry, full = cursor_entry_abs()
  if not (entry and full) then
    return
  end
  if is_entry_dir(entry, full) then
    load_dir(full)
    return
  end
  open_file_in_editor(full)
end

local function open_with_menu()
  local entry, full = cursor_entry_abs()
  if not (entry and full) then
    return
  end
  if is_entry_dir(entry, full) then
    NVDialogs.select({
      title = entry.name,
      options = { 'Enter directory', 'Open in new Miller tab', 'Open terminal here', 'Open externally' },
      shortcuts = { e = 'Enter directory', t = 'Open in new Miller tab', ['$'] = 'Open terminal here', x = 'Open externally' },
      initial_index = 1,
    }, function(choice)
      if choice == 'Enter directory' then
        load_dir(full)
      elseif choice == 'Open in new Miller tab' then
        table.insert(state.tabs, state.active_tab + 1, {
          dir = full,
          filter = '',
          marks = {},
          history = { { dir = full } },
          hist_idx = 1,
        })
        state.active_tab = state.active_tab + 1
        load_dir(full, nil, { skip_history = true })
      elseif choice == 'Open terminal here' then
        NVMiller.close(nil, { force = true })
        vim.cmd('tabnew | terminal')
        vim.fn.chansend(vim.b.terminal_job_id, 'cd ' .. vim.fn.shellescape(full) .. '\n')
      elseif choice == 'Open externally' then
        NVFS.open_external(full)
      end
    end)
    return
  end

  NVDialogs.select({
    title = entry.name,
    options = { 'Open', 'Vertical split', 'Horizontal split', 'New tab', 'Open externally', 'Edit as root (sudo)' },
    shortcuts = {
      o = 'Open',
      v = 'Vertical split',
      s = 'Horizontal split',
      t = 'New tab',
      x = 'Open externally',
      r = 'Edit as root (sudo)',
    },
    initial_index = 1,
  }, function(choice)
    if choice == 'Open' then
      open_file_in_editor(full)
    elseif choice == 'Vertical split' then
      open_file_in_editor(full, 'vsplit')
    elseif choice == 'Horizontal split' then
      open_file_in_editor(full, 'split')
    elseif choice == 'New tab' then
      open_file_in_editor(full, 'tabedit')
    elseif choice == 'Open externally' then
      NVFS.open_external(full)
    elseif choice == 'Edit as root (sudo)' then
      guard_unsaved(function()
        NVMiller.close(nil, { force = true })
        sudo.edit_file(full)
      end)
    end
  end)
end

-- ── live column filter ─────────────────────────────────────────────────────

apply_filter = function(q, on_done)
  local next_q = vim.trim(q or '')
  if next_q == state.filter and not on_done then
    return
  end
  if has_modified_canola_bufs() then
    NVMessages.warn 'Save or discard modal edits before filtering'
    return
  end
  state.filter = next_q
  local t = active_tab_obj()
  if t then
    t.filter = next_q
  end
  refresh_winbars()
  if state.root_mode then
    reload_current()
    if on_done then
      on_done()
    end
    return
  end
  if state.center_buf and vim.api.nvim_buf_is_valid(state.center_buf) then
    ensure_canola_hooks()
    state.filter_gen = state.filter_gen + 1
    local gen = state.filter_gen
    local view = require 'canola.view'
    -- refetch = false: instant in-memory filtering with zero disk rescans.
    view.render_buffer_async(state.center_buf, { refetch = false }, function()
      if gen ~= state.filter_gen or not state.open then
        return
      end
      refresh_stage_marks()
      update_preview_now(true)
      if on_done then
        on_done()
      end
    end)
  end
end

local function open_filter()
  if not (state.open and valid(state.center_win)) then
    return
  end
  if has_modified_canola_bufs() then
    NVMessages.warn 'Save or discard modal edits before filtering'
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
      if state.filter ~= prev then
        apply_filter(prev)
      end
    end,
  }
end

-- ── bookmarks, zoxide, path jump & search ──────────────────────────────────

local function read_bookmarks()
  local fd = io.open(BOOKMARKS_PATH, 'r')
  if not fd then
    return {}
  end
  local raw = fd:read '*a'
  fd:close()
  local ok, data = pcall(vim.json.decode, raw)
  return (ok and type(data) == 'table') and data or {}
end

local function write_bookmarks(list)
  vim.fn.mkdir(vim.fs.dirname(BOOKMARKS_PATH), 'p')
  local ok, encoded = pcall(vim.json.encode, list)
  if not ok then
    return
  end
  local tmp = BOOKMARKS_PATH .. '.tmp'
  local fd = io.open(tmp, 'w')
  if fd then
    fd:write(encoded)
    fd:close()
    vim.uv.fs_rename(tmp, BOOKMARKS_PATH)
  end
end

local function open_bookmarks_jump()
  local list = read_bookmarks()
  if #list == 0 then
    NVMessages.info 'No Miller bookmarks yet (press m to bookmark this directory)'
    return
  end
  local opts, map_by_text = {}, {}
  for _, bm in ipairs(list) do
    local label = ('%s  (%s)'):format(bm.label or vim.fs.basename(bm.path), vim.fn.fnamemodify(bm.path, ':~'))
    opts[#opts + 1] = label
    map_by_text[label] = bm.path
  end
  NVDialogs.select({
    title = 'Jump to bookmark',
    title_icon = '󰃀',
    options = opts,
    center = true,
    min_width = 48,
  }, function(choice)
    local dest = choice and map_by_text[choice] or nil
    if dest then
      load_dir(dest)
    end
  end)
end

local function manage_bookmarks()
  if not state.dir then
    return
  end
  local list = read_bookmarks()
  local already = false
  for _, bm in ipairs(list) do
    if bm.path == state.dir then
      already = true
      break
    end
  end
  local options = already and { 'Jump to bookmark', 'Remove current dir bookmark', 'Clear all bookmarks' }
    or { 'Bookmark current dir', 'Jump to bookmark', 'Remove a bookmark' }
  NVDialogs.select({
    title = 'Bookmarks',
    title_icon = '󰃀',
    message = vim.fn.fnamemodify(state.dir, ':~'),
    options = options,
    shortcuts = { a = 'Bookmark current dir', j = 'Jump to bookmark', d = 'Remove current dir bookmark', r = 'Remove a bookmark' },
  }, function(choice)
    if choice == 'Bookmark current dir' then
      NVDialogs.input({ prompt = 'Bookmark label', default = vim.fs.basename(state.dir) }, function(label)
        if not label or vim.trim(label) == '' then
          return
        end
        list[#list + 1] = { label = vim.trim(label), path = state.dir }
        write_bookmarks(list)
        NVMessages.info('Bookmarked: ' .. vim.trim(label))
      end)
    elseif choice == 'Jump to bookmark' then
      open_bookmarks_jump()
    elseif choice == 'Remove current dir bookmark' then
      local kept = vim.tbl_filter(function(bm)
        return bm.path ~= state.dir
      end, list)
      write_bookmarks(kept)
      NVMessages.info 'Removed bookmark'
    elseif choice == 'Remove a bookmark' then
      if #list == 0 then
        return NVMessages.info 'No bookmarks to remove'
      end
      local names, by_name = {}, {}
      for i, bm in ipairs(list) do
        local lbl = ('%s  (%s)'):format(bm.label or '', vim.fn.fnamemodify(bm.path, ':~'))
        names[#names + 1] = lbl
        by_name[lbl] = i
      end
      NVDialogs.select({ title = 'Remove bookmark', options = names }, function(pick)
        local idx = pick and by_name[pick]
        if idx then
          table.remove(list, idx)
          write_bookmarks(list)
          NVMessages.info 'Removed bookmark'
        end
      end)
    elseif choice == 'Clear all bookmarks' then
      write_bookmarks {}
      NVMessages.info 'Cleared all bookmarks'
    end
  end)
end

local function jump_zoxide()
  if vim.fn.executable 'zoxide' ~= 1 then
    return NVMessages.warn 'zoxide is not installed'
  end
  vim.system({ 'zoxide', 'query', '--list', '--score' }, { text = true, timeout = 3000 }, function(res)
    vim.schedule(function()
      if not state.open then
        return
      end
      if not res or res.code ~= 0 then
        return NVMessages.warn 'zoxide returned no directories'
      end
      local items = {}
      for line in (res.stdout or ''):gmatch '[^\n]+' do
        local score, path = line:match '^%s*([%d%.]+)%s+(.+)$'
        if path and vim.uv.fs_stat(path) then
          items[#items + 1] = { text = vim.fn.fnamemodify(path, ':~'), path = path, score = tonumber(score) or 0 }
        end
      end
      if #items == 0 then
        return NVMessages.info 'No zoxide history yet'
      end
      local ok_snacks, snacks = pcall(require, 'snacks')
      if ok_snacks and snacks.picker then
        snacks.picker.pick {
          title = 'Zoxide Jump',
          items = items,
          format = function(item)
            return {
              { ('%5.0f  '):format(item.score), 'NvMuted' },
              { '󰉋 ', 'NvIcon' },
              { item.text, 'Normal' },
            }
          end,
          confirm = function(picker, item)
            picker:close()
            if item and item.path then
              vim.schedule(function()
                load_dir(item.path)
              end)
            end
          end,
        }
      else
        local opts, map_by = {}, {}
        for i = 1, math.min(#items, 15) do
          opts[#opts + 1] = items[i].text
          map_by[items[i].text] = items[i].path
        end
        NVDialogs.select({ title = 'Zoxide Jump', options = opts, center = true }, function(choice)
          if choice and map_by[choice] then
            load_dir(map_by[choice])
          end
        end)
      end
    end)
  end)
end

local function jump_path_prompt()
  if not state.dir then
    return
  end
  local start = vim.fn.fnamemodify(state.dir, ':~')
  if start:sub(-1) ~= '/' then
    start = start .. '/'
  end
  NVDialogs.input({
    prompt = 'Jump to path',
    default = start,
    completion = 'dir',
    cwd = state.dir,
    icon = '󰉋',
  }, function(input)
    if not input or vim.trim(input) == '' then
      return
    end
    local raw = vim.trim(input)
    local target
    if raw:sub(1, 1) == '~' or raw:sub(1, 1) == '/' then
      target = norm_dir(raw)
    else
      target = norm_dir(join_path(state.dir, raw))
    end
    local st = vim.uv.fs_stat(target)
    if st and st.type == 'directory' then
      load_dir(target)
    elseif st then
      load_dir(vim.fs.dirname(target), vim.fs.basename(target))
    elseif sudo.is_unreadable(target) then
      load_dir(target)
    else
      NVDialogs.select({
        title = 'Path does not exist',
        message = vim.fn.fnamemodify(target, ':~'),
        options = { 'Create directory & enter', 'Cancel' },
        shortcuts = { y = 'Create directory & enter', c = 'Create directory & enter', n = 'Cancel' },
      }, function(choice)
        if choice == 'Create directory & enter' then
          if sudo.is_unwritable(vim.fs.dirname(target)) then
            sudo.mkdir(target, function(ok)
              if ok then
                load_dir(target)
              end
            end)
          else
            vim.fn.mkdir(target, 'p')
            load_dir(target)
          end
        end
      end)
    end
  end)
end

local function search_in_dir(mode)
  if not state.dir then
    return
  end
  local dir = state.dir
  local ok_snacks, snacks = pcall(require, 'snacks')
  if not (ok_snacks and snacks.picker) then
    return NVMessages.warn 'Snacks picker unavailable'
  end
  if mode == 'files' then
    snacks.picker.files {
      cwd = dir,
      title = 'Find in ' .. vim.fn.fnamemodify(dir, ':~'),
      confirm = function(picker, item)
        picker:close()
        if item and item.file then
          local full = norm_dir(item.file:sub(1, 1) == '/' and item.file or join_path(dir, item.file))
          vim.schedule(function()
            local st = vim.uv.fs_stat(full)
            if st and st.type == 'directory' then
              load_dir(full)
            else
              load_dir(vim.fs.dirname(full), vim.fs.basename(full))
            end
          end)
        end
      end,
    }
  else
    snacks.picker.grep {
      cwd = dir,
      title = 'Grep in ' .. vim.fn.fnamemodify(dir, ':~'),
      confirm = function(picker, item)
        picker:close()
        if item and item.file then
          local full = norm_dir(item.file:sub(1, 1) == '/' and item.file or join_path(dir, item.file))
          local pos = item.pos
          vim.schedule(function()
            NVMiller.close(nil, { force = true })
            if NVSlots and NVSlots.open_file then
              NVSlots.open_file(full, pos and { line = pos[1], col = pos[2] } or nil)
            else
              vim.cmd.edit(vim.fn.fnameescape(full))
            end
          end)
        end
      end,
    }
  end
end

-- ── sorting ────────────────────────────────────────────────────────────────

local function open_sort_menu()
  if has_modified_canola_bufs() then
    return NVMessages.warn 'Save or discard modal edits before changing sort'
  end
  local dir = state.sort_desc and 'desc' or 'asc'
  NVDialogs.select({
    title = 'Sort entries',
    title_icon = '󰒺',
    options = { 'Name', 'Modified time', 'Size', 'Type', 'Toggle reverse (' .. (state.sort_desc and 'desc → asc' or 'asc → desc') .. ')' },
    shortcuts = { n = 'Name', m = 'Modified time', s = 'Size', t = 'Type', r = 'Toggle reverse (' .. (state.sort_desc and 'desc → asc' or 'asc → desc') .. ')' },
  }, function(choice)
    if not choice then
      return
    end
    if choice:match '^Toggle reverse' then
      state.sort_desc = not state.sort_desc
      dir = state.sort_desc and 'desc' or 'asc'
    elseif choice == 'Name' then
      state.sort_label = 'name'
    elseif choice == 'Modified time' then
      state.sort_label = 'mtime'
    elseif choice == 'Size' then
      state.sort_label = 'size'
    elseif choice == 'Type' then
      state.sort_label = 'type'
    end
    local specs = {
      name = { { 'type', 'asc' }, { 'name', dir } },
      mtime = { { 'type', 'asc' }, { 'mtime', state.sort_desc and 'asc' or 'desc' }, { 'name', 'asc' } },
      size = { { 'type', 'asc' }, { 'size', state.sort_desc and 'asc' or 'desc' }, { 'name', 'asc' } },
      type = { { 'type', dir }, { 'name', 'asc' } },
    }
    pcall(require('canola').set_sort, specs[state.sort_label] or specs.name)
    refresh_winbars()
    vim.schedule(function()
      refresh_stage_marks()
      update_preview_now(true)
    end)
  end)
end

-- ── Yazi quick ops: create, rename, trash, delete, chmod, symlink, copy path ─

local function target_paths()
  local marks = current_marks()
  local paths = {}
  for p in pairs(marks) do
    paths[#paths + 1] = p
  end
  if #paths == 0 then
    local _, full = cursor_entry_abs()
    if full then
      paths[1] = full
    end
  end
  table.sort(paths)
  return paths
end

local function create_entry_prompt()
  if not state.dir then
    return
  end
  NVDialogs.input({
    prompt = 'Create (end with / for dir, "a -> b" for symlink)',
    completion = 'both',
    cwd = state.dir,
    icon = '󰝒',
  }, function(input)
    if not input or vim.trim(input) == '' then
      return
    end
    local raw = vim.trim(input)
    local link_name, link_target = raw:match '^(.-)%s*%->%s*(.+)$'
    if link_name and link_target and link_name ~= '' then
      local dest = link_name:sub(1, 1) == '/' and norm_dir(link_name) or join_path(state.dir, link_name)
      if sudo.is_unwritable(vim.fs.dirname(dest)) then
        sudo.symlink(link_target, dest, function(ok, res)
          if ok then
            reload_current(vim.fs.basename(dest))
          else
            NVMessages.error('Symlink failed: ' .. tostring(res.stderr or res.code))
          end
        end)
      else
        vim.fn.mkdir(vim.fs.dirname(dest), 'p')
        local ok, err = vim.uv.fs_symlink(link_target, dest)
        if not ok then
          return NVMessages.error('Symlink failed: ' .. tostring(err))
        end
        reload_current(vim.fs.basename(dest))
      end
      return
    end

    local is_dir = raw:sub(-1) == '/'
    local clean = is_dir and raw:gsub('/+$', '') or raw
    if clean == '' or clean == '.' or clean == '..' then
      return NVMessages.warn 'Invalid name'
    end
    local dest = clean:sub(1, 1) == '/' and norm_dir(clean) or join_path(state.dir, clean)
    local parent = vim.fs.dirname(dest)
    local focus = vim.fs.basename(dest)
    local needs_sudo = sudo.is_unwritable(parent) or sudo.is_unwritable(state.dir)

    if is_dir then
      if needs_sudo then
        sudo.mkdir(dest, function(ok, res)
          if ok then
            reload_current(focus)
          else
            NVMessages.error('mkdir failed: ' .. tostring(res.stderr or res.code))
          end
        end)
      else
        vim.fn.mkdir(dest, 'p')
        reload_current(focus)
      end
    else
      if needs_sudo then
        sudo.touch(dest, function(ok, res)
          if ok then
            reload_current(focus)
          else
            NVMessages.error('Create failed: ' .. tostring(res.stderr or res.code))
          end
        end)
      else
        vim.fn.mkdir(parent, 'p')
        local fd = vim.uv.fs_open(dest, 'a', 420)
        if not fd then
          return NVMessages.error('Could not create file: ' .. dest)
        end
        vim.uv.fs_close(fd)
        reload_current(focus)
      end
    end
  end)
end

local function rename_entry_prompt()
  local entry, full = cursor_entry_abs()
  if not (entry and full) then
    return
  end
  NVDialogs.input({
    prompt = 'Rename / move',
    default = entry.name,
    completion = 'both',
    cwd = state.dir,
    icon = '󰑕',
  }, function(input)
    if not input or vim.trim(input) == '' then
      return
    end
    local raw = vim.trim(input)
    local dest = raw:sub(1, 1) == '/' and norm_dir(raw) or norm_dir(join_path(state.dir, raw))
    if same_fs_path(full, dest) then
      return
    end
    if vim.uv.fs_lstat(dest) then
      return NVMessages.warn('Destination already exists: ' .. vim.fn.fnamemodify(dest, ':~:.'))
    end
    local needs_sudo = sudo.is_unwritable(full) or sudo.is_unwritable(vim.fs.dirname(dest))
    if needs_sudo then
      sudo.rename(full, dest, function(ok, res)
        if ok then
          reload_current(vim.fs.basename(dest))
        else
          NVMessages.error('Rename failed: ' .. tostring(res.stderr or res.code))
        end
      end)
    else
      vim.fn.mkdir(vim.fs.dirname(dest), 'p')
      local ok, err = vim.uv.fs_rename(full, dest)
      if not ok then
        return NVMessages.error('Rename failed: ' .. tostring(err))
      end
      reload_current(vim.fs.basename(dest))
    end
  end)
end

local function create_symlink_prompt()
  if not state.dir then
    return
  end
  local _, hovered = cursor_entry_abs()
  NVDialogs.input({
    prompt = 'Symlink target',
    default = hovered or '',
    completion = 'both',
    cwd = state.dir,
    icon = '󰌷',
  }, function(target)
    if not target or vim.trim(target) == '' then
      return
    end
    target = vim.trim(target)
    NVDialogs.input({
      prompt = 'Link name',
      default = vim.fs.basename(target),
      cwd = state.dir,
      icon = '󰌷',
    }, function(name)
      if not name or vim.trim(name) == '' then
        return
      end
      local link_path = name:sub(1, 1) == '/' and norm_dir(name) or join_path(state.dir, vim.trim(name))
      if sudo.is_unwritable(vim.fs.dirname(link_path)) then
        sudo.symlink(target, link_path, function(ok, res)
          if ok then
            reload_current(vim.fs.basename(link_path))
          else
            NVMessages.error('Symlink failed: ' .. tostring(res.stderr or res.code))
          end
        end)
      else
        local ok, err = vim.uv.fs_symlink(target, link_path)
        if not ok then
          return NVMessages.error('Symlink failed: ' .. tostring(err))
        end
        reload_current(vim.fs.basename(link_path))
      end
    end)
  end)
end

local function delete_entries(permanent)
  local paths = target_paths()
  if #paths == 0 then
    return
  end
  local use_trash = not permanent and vim.fn.executable 'gio' == 1
  local items = {}
  for i = 1, math.min(#paths, 12) do
    items[#items + 1] = {
      badge = use_trash and 'TRASH' or 'DELETE',
      badge_hl = use_trash and 'NvChipYellowSoft' or 'NvChipRedSoft',
      text = vim.fn.fnamemodify(paths[i], ':~:.'),
      text_hl = 'NvTitle',
    }
  end
  if #paths > 12 then
    items[#items + 1] = { text = ('… and %d more'):format(#paths - 12), text_hl = 'NvMuted' }
  end
  local verb = use_trash and 'Move to Trash' or 'Delete permanently'
  NVDialogs.select({
    title = ('%s (%d item%s)?'):format(verb, #paths, #paths == 1 and '' or 's'),
    title_icon = use_trash and '󰩺' or '󰆴',
    items = items,
    center = true,
    options = { verb, 'Cancel' },
    shortcuts = { y = verb, d = verb, n = 'Cancel', c = 'Cancel' },
    initial_index = permanent and 2 or 1,
    min_width = 50,
  }, function(choice)
    if choice ~= verb then
      return
    end
    local needs_sudo = false
    for _, p in ipairs(paths) do
      if sudo.is_unwritable(p) or sudo.is_unwritable(vim.fs.dirname(p)) then
        needs_sudo = true
        break
      end
    end

    local function after_delete(ok, err)
      if not ok then
        NVMessages.error('Delete failed: ' .. tostring(err or 'unknown error'))
      else
        local t = active_tab_obj()
        if t then
          t.marks = {}
        end
        NVBuffers.prune_deleted()
        NVMessages.info(('%s %d item%s'):format(use_trash and 'Trashed' or 'Deleted', #paths, #paths == 1 and '' or 's'))
      end
      reload_current()
    end

    if needs_sudo then
      sudo.remove(paths, function(ok, res)
        after_delete(ok, res.dismissed and 'Authentication dismissed' or vim.trim(res.stderr))
      end)
    elseif use_trash then
      local cmd = { 'gio', 'trash', '--' }
      for _, p in ipairs(paths) do
        cmd[#cmd + 1] = p
      end
      vim.system(cmd, { text = true, timeout = 15000 }, function(res)
        vim.schedule(function()
          after_delete(res.code == 0, vim.trim(res.stderr or ''))
        end)
      end)
    else
      local failed = 0
      for _, p in ipairs(paths) do
        if vim.fn.delete(p, 'rf') ~= 0 then
          failed = failed + 1
        end
      end
      after_delete(failed == 0, failed > 0 and (failed .. ' item(s) could not be deleted') or nil)
    end
  end)
end

local function chmod_prompt()
  local paths = target_paths()
  if #paths == 0 then
    return
  end
  local st = vim.uv.fs_lstat(paths[1])
  local cur_mode = st and ('%04o'):format(require('bit').band(st.mode or 0, 0xfff)) or '0644'
  NVDialogs.input({
    prompt = ('chmod (%d item%s, octal e.g. 0755 or +x)'):format(#paths, #paths == 1 and '' or 's'),
    default = cur_mode,
    icon = '󰌾',
  }, function(mode)
    if not mode or vim.trim(mode) == '' then
      return
    end
    mode = vim.trim(mode)
    local octal = mode:match '^[0-7][0-7][0-7][0-7]?$'
    local needs_sudo = false
    for _, p in ipairs(paths) do
      if sudo.is_unwritable(p) then
        needs_sudo = true
        break
      end
    end
    if needs_sudo then
      sudo.chmod(mode, paths, function(ok, res)
        if ok then
          NVMessages.info('chmod ' .. mode .. ' applied (sudo)')
          reload_current()
        else
          NVMessages.error('chmod failed: ' .. tostring(res.stderr or res.code))
        end
      end)
    elseif octal then
      local num = tonumber(octal, 8)
      local errs = 0
      for _, p in ipairs(paths) do
        if not vim.uv.fs_chmod(p, num) then
          errs = errs + 1
        end
      end
      if errs > 0 then
        NVMessages.warn(('chmod failed on %d item(s) — retry with root?'):format(errs))
      else
        NVMessages.info('chmod ' .. octal .. ' applied')
      end
      reload_current()
    else
      local argv = { 'chmod', mode, '--' }
      for _, p in ipairs(paths) do
        argv[#argv + 1] = p
      end
      vim.system(argv, { text = true, timeout = 5000 }, function(res)
        vim.schedule(function()
          if res.code == 0 then
            NVMessages.info('chmod ' .. mode .. ' applied')
          else
            NVMessages.error('chmod failed: ' .. vim.trim(res.stderr or ''))
          end
          reload_current()
        end)
      end)
    end
  end)
end

local function copy_path_menu()
  local paths = target_paths()
  if #paths == 0 then
    return
  end
  NVDialogs.select({
    title = ('Copy path (%d item%s)'):format(#paths, #paths == 1 and '' or 's'),
    title_icon = '󰆏',
    options = { 'Absolute path', 'Relative path', 'Filename', 'Stem (no ext)', 'Directory' },
    shortcuts = {
      p = 'Absolute path',
      r = 'Relative path',
      f = 'Filename',
      n = 'Stem (no ext)',
      d = 'Directory',
    },
  }, function(choice)
    if not choice then
      return
    end
    local out = {}
    for _, p in ipairs(paths) do
      if choice == 'Absolute path' then
        out[#out + 1] = NVFS.format(p, 'absolute') or p
      elseif choice == 'Relative path' then
        out[#out + 1] = NVFS.display_path(p)
      elseif choice == 'Filename' then
        out[#out + 1] = vim.fs.basename(p)
      elseif choice == 'Stem (no ext)' then
        out[#out + 1] = vim.fn.fnamemodify(p, ':t:r')
      elseif choice == 'Directory' then
        out[#out + 1] = vim.fs.dirname(p)
      end
    end
    local text = table.concat(out, '\n')
    pcall(vim.fn.setreg, '+', text)
    pcall(vim.fn.setreg, '"', text)
    NVMessages.info('Copied: ' .. (#out == 1 and out[1] or (#out .. ' paths')))
  end)
end

local function run_shell_in_dir()
  if not state.dir then
    return
  end
  local _, hovered = cursor_entry_abs()
  local dir = state.dir
  NVDialogs.input({
    prompt = '! Shell in ' .. vim.fn.fnamemodify(dir, ':~'),
    completion = 'shellcmd',
    cwd = dir,
    icon = '󰆍',
  }, function(cmd)
    if not cmd or vim.trim(cmd) == '' then
      return
    end
    local env = vim.tbl_extend('force', vim.fn.environ(), {
      MILLER_DIR = dir,
      MILLER_FILE = hovered or '',
    })
    vim.system({ vim.o.shell, '-c', cmd }, { cwd = dir, env = env, text = true, timeout = 30000 }, function(res)
      vim.schedule(function()
        local out = {}
        for line in ((res.stdout or '') .. (res.stderr or '')):gmatch '[^\n]+' do
          out[#out + 1] = line
        end
        if #out == 0 then
          NVMessages.info(('Command exited %d'):format(res.code or 0))
        else
          NVDialogs.info {
            title = ('$ %s (exit %d)'):format(cmd:sub(1, 36), res.code or 0),
            lines = out,
            center = true,
          }
        end
        reload_current()
      end)
    end)
  end)
end

local function open_terminal_in_dir()
  if not state.dir then
    return
  end
  local dir = state.dir
  guard_unsaved(function()
    NVMiller.close(nil, { force = true })
    vim.cmd 'split'
    vim.fn.jobstart({ vim.o.shell }, { term = true, cwd = dir })
    vim.cmd 'startinsert'
  end)
end

-- ── detailed info popup (`K`) ──────────────────────────────────────────────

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

local function format_bytes_human(n)
  if not n then
    return '-'
  elseif n < 1024 then
    return n .. ' B'
  elseif n < 1024 * 1024 then
    return ('%.1f KiB (%d B)'):format(n / 1024, n)
  elseif n < 1024 * 1024 * 1024 then
    return ('%.2f MiB'):format(n / (1024 * 1024))
  else
    return ('%.2f GiB'):format(n / (1024 * 1024 * 1024))
  end
end

local function format_mode_plain(mode, ftype)
  local bit = require 'bit'
  local type_ch = ({ directory = 'd', link = 'l', fifo = 'p', socket = 's', char = 'c', block = 'b' })[ftype] or '-'
  local function perm(r, w, x, special, ch_lo, ch_hi)
    local rs = bit.band(mode, r) ~= 0 and 'r' or '-'
    local ws = bit.band(mode, w) ~= 0 and 'w' or '-'
    local has_x = bit.band(mode, x) ~= 0
    local xs = has_x and 'x' or '-'
    if special and bit.band(mode, special) ~= 0 then
      xs = has_x and ch_lo or ch_hi
    end
    return rs .. ws .. xs
  end
  local str = type_ch
    .. perm(0x100, 0x080, 0x040, 0x800, 's', 'S')
    .. perm(0x020, 0x010, 0x008, 0x400, 's', 'S')
    .. perm(0x004, 0x002, 0x001, 0x200, 't', 'T')
  return ('%s  (%04o)'):format(str, bit.band(mode, 0xfff))
end

local function open_entry_info()
  local entry, full = cursor_entry_abs()
  if not (entry and full) then
    return
  end
  local lst = vim.uv.fs_lstat(full)
  if not lst then
    return NVMessages.warn 'Cannot stat entry'
  end
  local lines = {
    ('  Name:       %s'):format(entry.name),
    ('  Path:       %s'):format(vim.fn.fnamemodify(full, ':~')),
    ('  Type:       %s'):format(lst.type or 'unknown'),
    ('  Size:       %s'):format(format_bytes_human(lst.size)),
    ('  Perms:      %s'):format(format_mode_plain(lst.mode or 0, lst.type)),
    ('  Owner:      %s:%s (%d:%d)'):format(uid_name(lst.uid), gid_name(lst.gid), lst.uid or 0, lst.gid or 0),
    ('  Modified:   %s'):format(os.date('%Y-%m-%d %H:%M:%S', lst.mtime and lst.mtime.sec or 0)),
    ('  Inode:      %s  (links: %d)'):format(tostring(lst.ino or '-'), lst.nlink or 1),
  }
  if lst.type == 'link' then
    local target = vim.uv.fs_readlink(full) or '?'
    local broken = vim.uv.fs_stat(full) == nil
    lines[#lines + 1] = ('  Link →      %s%s'):format(target, broken and '  [BROKEN]' or '')
  end
  local gcode = state.git.files[full]
  if gcode then
    lines[#lines + 1] = ('  Git:        %s'):format(gcode)
  end
  if vim.fn.executable 'file' == 1 then
    local r = vim.system({ 'file', '--brief', '--mime-type', '--', full }, { text = true, timeout = 1500 }):wait()
    if r and r.code == 0 and vim.trim(r.stdout or '') ~= '' then
      lines[#lines + 1] = ('  MIME:       %s'):format(vim.trim(r.stdout))
    end
  end
  NVDialogs.info { title = 'Entry Info', lines = lines, center = true }
end

-- ── Yazi-style selection & async safe cut/copy/paste staging ───────────────

local function toggle_mark_lines(l1, l2)
  local buf = state.center_buf
  if not (buf and vim.api.nvim_buf_is_valid(buf) and state.dir) then
    return
  end
  local marks = current_marks()
  for lnum = l1, l2 do
    local entry = entry_on_line(buf, lnum)
    if entry then
      local full = join_path(state.dir, entry.name)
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

local function toggle_select_all()
  local buf = state.center_buf
  if not (buf and vim.api.nvim_buf_is_valid(buf) and state.dir) then
    return
  end
  local marks = current_marks()
  local all_paths = {}
  local all_marked = true
  for lnum = 1, vim.api.nvim_buf_line_count(buf) do
    local entry = entry_on_line(buf, lnum)
    if entry then
      local full = join_path(state.dir, entry.name)
      all_paths[#all_paths + 1] = full
      if not marks[full] then
        all_marked = false
      end
    end
  end
  for _, p in ipairs(all_paths) do
    if all_marked then
      marks[p] = nil
    else
      marks[p] = true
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
      if state.stage.mode == mode then
        local remaining, removed = {}, false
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
  local t = active_tab_obj()
  if t then
    t.marks = {}
  end
  refresh_winbars()
  refresh_stage_marks()
  NVMessages.debug(('Miller: staged %d item%s to %s'):format(#paths, #paths == 1 and '' or 's', mode))
end

local function clear_staging()
  local t = active_tab_obj()
  if t then
    t.marks = {}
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
    local cand = join_path(dir, ('%s_copy%s%s'):format(stem, n == 1 and '' or tostring(n), ext))
    if not vim.uv.fs_lstat(cand) then
      return cand
    end
    n = n + 1
  end
end

--- Safe async single-item paste with atomic overwrite (never deletes existing
--- destination until the replacement succeeds) and optional sudo elevation.
local function perform_single_paste(src, dest, mode, overwrite, cb)
  local needs_sudo = sudo.is_unwritable(vim.fs.dirname(dest)) or (mode == 'cut' and sudo.is_unwritable(src))
  if needs_sudo then
    local fn = mode == 'cut' and sudo.rename or sudo.copy
    fn(src, dest, function(ok, res)
      cb(ok, res.dismissed and 'Authentication dismissed' or vim.trim(res.stderr or ''))
    end)
    return
  end

  local backup
  if overwrite and vim.uv.fs_lstat(dest) then
    backup = dest .. '.nv_bak_' .. tostring(vim.uv.hrtime())
    if not vim.uv.fs_rename(dest, backup) then
      return cb(false, 'Could not stage existing destination for atomic overwrite')
    end
  end

  local function finalize(ok, err)
    if ok then
      if backup and vim.uv.fs_lstat(backup) then
        vim.fn.delete(backup, 'rf')
      end
      cb(true)
    else
      -- Roll back destination if replacement failed!
      if backup and vim.uv.fs_lstat(backup) and not vim.uv.fs_lstat(dest) then
        vim.uv.fs_rename(backup, dest)
      end
      cb(false, err)
    end
  end

  if mode == 'cut' then
    local ok = vim.uv.fs_rename(src, dest)
    if ok then
      return finalize(true)
    end
    vim.system({ 'mv', '-f', '--', src, dest }, { text = true, timeout = 30000 }, function(r)
      vim.schedule(function()
        finalize(r.code == 0, vim.trim(r.stderr or 'mv failed'))
      end)
    end)
  else
    vim.system({ 'cp', '-a', '--', src, dest }, { text = true, timeout = 60000 }, function(r)
      vim.schedule(function()
        finalize(r.code == 0, vim.trim(r.stderr or 'cp failed'))
      end)
    end)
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
  local pasted, failed = 0, 0
  local kept_for_cut = {}
  local batch_policy = nil -- 'overwrite' | 'skip' | 'rename'

  local function finish()
    if mode == 'cut' then
      state.stage = { mode = #kept_for_cut > 0 and 'cut' or nil, paths = kept_for_cut }
    end
    if state.open and state.dir == target_dir then
      reload_current()
    end
    if pasted > 0 then
      local tail = failed > 0 and (', %d failed'):format(failed) or ''
      NVMessages.info(('%s %d item%s%s'):format(mode == 'cut' and 'Moved' or 'Copied', pasted, pasted == 1 and '' or 's', tail))
    elseif failed > 0 then
      NVMessages.error(('Paste failed for %d item%s'):format(failed, failed == 1 and '' or 's'))
    end
  end

  local function next_item(idx)
    if idx > #queue then
      return finish()
    end
    local src = queue[idx]
    -- Use lstat so broken symlinks can still be moved/copied cleanly.
    local lst = vim.uv.fs_lstat(src)
    if not lst then
      return next_item(idx + 1)
    end
    -- Guard against copying or moving a directory into itself / a descendant!
    if lst.type == 'directory' and is_subpath(src, target_dir) then
      NVMessages.warn('Skipped: cannot paste directory into itself (' .. vim.fs.basename(src) .. ')')
      failed = failed + 1
      kept_for_cut[#kept_for_cut + 1] = src
      return next_item(idx + 1)
    end

    local name = vim.fs.basename(src)
    local dest = join_path(target_dir, name)
    if same_fs_path(src, dest) then
      if mode == 'copy' then
        dest = unique_copy_dest(dest)
      else
        return next_item(idx + 1)
      end
    end

    local function run_paste(final_dest, overwrite)
      perform_single_paste(src, final_dest, mode, overwrite, function(ok, err)
        if ok then
          pasted = pasted + 1
        else
          failed = failed + 1
          kept_for_cut[#kept_for_cut + 1] = src
          NVMessages.error(tostring(err))
        end
        next_item(idx + 1)
      end)
    end

    if vim.uv.fs_lstat(dest) then
      if batch_policy == 'rename' then
        return run_paste(unique_copy_dest(dest), false)
      elseif batch_policy == 'overwrite' then
        return run_paste(dest, true)
      elseif batch_policy == 'skip' then
        kept_for_cut[#kept_for_cut + 1] = src
        return next_item(idx + 1)
      end
      NVDialogs.select({
        title = ('%s already exists'):format(name),
        message = vim.fn.fnamemodify(dest, ':~:.'),
        options = { 'Rename copy', 'Overwrite', 'Skip', 'Overwrite all', 'Skip all', 'Cancel paste' },
        shortcuts = {
          r = 'Rename copy',
          o = 'Overwrite',
          s = 'Skip',
          O = 'Overwrite all',
          S = 'Skip all',
          c = 'Cancel paste',
        },
        initial_index = 1,
      }, function(choice)
        if not choice or choice == 'Cancel paste' then
          for j = idx, #queue do
            kept_for_cut[#kept_for_cut + 1] = queue[j]
          end
          return finish()
        elseif choice == 'Rename copy' then
          run_paste(unique_copy_dest(dest), false)
        elseif choice == 'Overwrite' then
          run_paste(dest, true)
        elseif choice == 'Overwrite all' then
          batch_policy = 'overwrite'
          run_paste(dest, true)
        elseif choice == 'Skip all' then
          batch_policy = 'skip'
          kept_for_cut[#kept_for_cut + 1] = src
          next_item(idx + 1)
        else
          kept_for_cut[#kept_for_cut + 1] = src
          next_item(idx + 1)
        end
      end)
      return
    end
    run_paste(dest, false)
  end

  next_item(1)
end

-- ── virtual tabs ───────────────────────────────────────────────────────────

local function save_active_tab()
  if not state.dir then
    return
  end
  local entry = select(1, cursor_entry_abs())
  local prev = active_tab_obj()
  state.tabs[state.active_tab] = {
    dir = state.dir,
    filter = state.filter or '',
    focus_name = entry and entry.name or nil,
    marks = prev and prev.marks or {},
    history = prev and prev.history or { { dir = state.dir } },
    hist_idx = prev and prev.hist_idx or 1,
  }
end

local function switch_miller_tab(idx)
  if #state.tabs == 0 then
    return
  end
  guard_unsaved(function()
    save_active_tab()
    if idx < 1 then
      idx = #state.tabs
    elseif idx > #state.tabs then
      idx = 1
    end
    state.active_tab = idx
    local t = active_tab_obj()
    if not t then
      return
    end
    if t.dir == state.dir and valid(state.center_win) and state.center_buf and vim.api.nvim_buf_is_valid(state.center_buf) then
      local wanted_filter = t.filter or ''
      if wanted_filter ~= state.filter then
        apply_filter(wanted_filter, function()
          if t.focus_name then
            select_entry_by_name(t.focus_name)
          end
          refresh_winbars()
          refresh_stage_marks()
          update_preview_now(true)
        end)
      else
        if t.focus_name then
          select_entry_by_name(t.focus_name)
        end
        refresh_winbars()
        refresh_stage_marks()
        update_preview_now(true)
      end
      pcall(vim.cmd, 'redrawstatus')
      return
    end
    load_dir(t.dir, t.focus_name, { skip_history = true, keep_filter = t.filter or '', force_nav = true })
  end)
end

local function new_miller_tab()
  guard_unsaved(function()
    save_active_tab()
    local cur_dir = state.dir or vim.fn.getcwd()
    local entry = select(1, cursor_entry_abs())
    table.insert(state.tabs, state.active_tab + 1, {
      dir = cur_dir,
      filter = '',
      focus_name = entry and entry.name or nil,
      marks = {},
      history = { { dir = cur_dir, focus_name = entry and entry.name or nil } },
      hist_idx = 1,
    })
    state.active_tab = state.active_tab + 1
    if state.filter ~= '' then
      apply_filter ''
    else
      refresh_winbars()
      refresh_stage_marks()
    end
    pcall(vim.cmd, 'redrawstatus')
  end)
end

local function close_miller_tab()
  if #state.tabs <= 1 then
    NVMiller.close()
    return
  end
  guard_unsaved(function()
    table.remove(state.tabs, state.active_tab)
    if state.active_tab > #state.tabs then
      state.active_tab = #state.tabs
    end
    local t = active_tab_obj()
    if not t then
      return
    end
    if t.dir == state.dir and valid(state.center_win) and state.center_buf and vim.api.nvim_buf_is_valid(state.center_buf) then
      apply_filter(t.filter or '', function()
        if t.focus_name then
          select_entry_by_name(t.focus_name)
        end
        refresh_winbars()
        refresh_stage_marks()
        update_preview_now(true)
      end)
      return
    end
    load_dir(t.dir, t.focus_name, { skip_history = true, keep_filter = t.filter or '', force_nav = true })
  end)
end

-- ── cheatsheet float (`?` / `g?`) ──────────────────────────────────────────

local function open_cheatsheet()
  local sections = {
    {
      title = 'Navigation & History',
      rows = {
        { '<C-h> / -', 'Parent directory' },
        { '<C-l>', 'Enter hovered directory (no-op on files)' },
        { '<CR> / go', 'Open / enter · open-with menu (split/tab/ext/sudo)' },
        { 'H / L', 'Navigation history back / forward' },
        { '<M-j> / <M-k>', 'Scroll preview pane down / up' },
        { '<A-e> / <M-w>', 'Hide (persists state) / close & reset Miller' },
        { '<A-E>', 'Open Miller at active editor file directory' },
      },
    },
    {
      title = 'Jumping, Search & View',
      rows = {
        { 'Z / g/', 'Zoxide jump / path jump with Tab completion' },
        { "m / '", 'Manage bookmarks / jump to bookmark' },
        { 'gh / gc / gn', 'Home (~) / ~/.config / Neovim config' },
        { 'gr / gd / g~', 'Git root / Downloads / previous directory' },
        { 's / S', 'Find files / live grep in current directory' },
        { 'f / F', 'Live column filter / clear filter' },
        { 'g. / , / K', 'Toggle hidden / sort menu / entry info popup' },
      },
    },
    {
      title = 'Selection, File Ops & Sudo',
      rows = {
        { '<Space> / C-a', 'Mark entry (yellow left bar) / toggle mark all' },
        { 'gy / gx / gp', 'Stage copy (green bar) / cut (red bar) / async safe paste' },
        { 'gu / gX', 'Unstage & clear marks' },
        { 'ga / gR / gl', 'Create / rename-move / symlink (Tab completion)' },
        { 'gD / g! / gm', 'Trash (gio) / permanent delete / chmod' },
        { 'gS / Y', 'Edit hovered file as root (sudo) / copy path menu' },
        { '! / $', 'Run shell command / open terminal in current dir' },
      },
    },
    {
      title = 'Tabs & Modal Editing',
      rows = {
        { 'gt / gT', 'New / close Miller tab' },
        { ']t / [t / g1-9', 'Next / previous / jump to Miller tab 1–9' },
        { 'i/a/o/dd/cw/u', 'Full Canola modal buffer editing' },
        { '<C-s> / :w', 'Save modal edits (confirmation docket)' },
      },
    },
  }

  local lines, hls = {}, {}
  local max_w = 56
  for si, sec in ipairs(sections) do
    if si > 1 then
      lines[#lines + 1] = ''
    end
    local hdr = '  ' .. sec.title
    lines[#lines + 1] = hdr
    hls[#hls + 1] = { #lines - 1, 2, #hdr, 'NvTitle' }
    for _, r in ipairs(sec.rows) do
      local key_pad = ('  %-16s  %s'):format(r[1], r[2])
      lines[#lines + 1] = key_pad
      local row = #lines - 1
      hls[#hls + 1] = { row, 2, 2 + #r[1], 'NvKey' }
      hls[#hls + 1] = { row, 20, #key_pad, 'Normal' }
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

  -- Directory & history navigation
  map('n', '<C-h>', go_parent, 'Parent directory')
  map('n', '<C-l>', enter_dir_only, 'Enter directory')
  map('n', '<CR>', open_or_enter, 'Open file / enter directory')
  map('n', '-', go_parent, 'Parent directory')
  map('n', 'H', function()
    history_step(-1)
  end, 'History back')
  map('n', 'L', function()
    history_step(1)
  end, 'History forward')
  map('n', 'go', open_with_menu, 'Open menu (split/tab/ext/sudo)')

  -- Preview pane scrolling
  local function scroll_preview(key, count)
    return function()
      if valid(state.preview_win) then
        vim.api.nvim_win_call(state.preview_win, function()
          pcall(vim.cmd, ('normal! %d%s'):format(count, key))
        end)
      end
    end
  end
  map({ 'n', 'v' }, NVKeymaps.scroll.down, scroll_preview('\x05', 5), 'Scroll preview down')
  map({ 'n', 'v' }, NVKeymaps.scroll.up, scroll_preview('\x19', 5), 'Scroll preview up')
  map({ 'n', 'v' }, NVKeymaps.scroll_ctx.down, scroll_preview('\x05', 2), 'Scroll preview down a bit')
  map({ 'n', 'v' }, NVKeymaps.scroll_ctx.up, scroll_preview('\x19', 2), 'Scroll preview up a bit')

  -- Live filter, search, sort & info
  map('n', 'f', open_filter, 'Filter column')
  map('n', 'F', function()
    apply_filter ''
  end, 'Clear filter')
  map('n', 's', function()
    search_in_dir 'files'
  end, 'Find files in dir')
  map('n', 'S', function()
    search_in_dir 'grep'
  end, 'Grep in dir')
  map('n', ',', open_sort_menu, 'Sort entries')
  map('n', 'gs', open_sort_menu, 'Sort entries')
  map('n', 'K', open_entry_info, 'Entry info')

  -- Selection & staging (y/d/p/c/a/i/o remain free for Canola modal editing!)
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
    vim.api.nvim_feedkeys(vim.keycode '<Esc>', 'n', false)
  end, 'Toggle mark on selection')
  map('n', '<C-a>', toggle_select_all, 'Toggle mark all')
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
      local t = active_tab_obj()
      if t then
        t.marks = {}
      end
      refresh_winbars()
      refresh_stage_marks()
      return
    end
    if state.filter ~= '' then
      apply_filter ''
      return
    end
    if NVEditing and NVEditing.esc then
      NVEditing.esc()
    end
  end, 'Clear marks / filter')

  -- Yazi quick file ops (with completion & sudo fallback)
  map('n', 'ga', create_entry_prompt, 'Create file/dir/symlink (completion)')
  map('n', 'gR', rename_entry_prompt, 'Rename / move (completion)')
  map('n', 'gl', create_symlink_prompt, 'Create symlink (completion)')
  map('n', 'gD', function()
    delete_entries(false)
  end, 'Move to Trash')
  map('n', 'g!', function()
    delete_entries(true)
  end, 'Delete permanently')
  map('n', 'gm', chmod_prompt, 'Chmod')
  map('n', 'gS', function()
    local entry, full = cursor_entry_abs()
    if not (entry and full) then
      return
    end
    if is_entry_dir(entry, full) then
      state.load_gen = state.load_gen + 1
      open_root_dir(full, nil, state.load_gen)
      return
    end
    guard_unsaved(function()
      NVMiller.close(nil, { force = true })
      sudo.edit_file(full)
    end)
  end, 'Edit / open as root (sudo)')
  map('n', 'Y', copy_path_menu, 'Copy path menu')
  map('n', '!', run_shell_in_dir, 'Shell command in dir')
  map('n', '$', open_terminal_in_dir, 'Terminal in dir')

  -- Virtual tabs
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

  -- Quick jumps, bookmarks, zoxide, path completion & hidden toggle
  map('n', 'Z', jump_zoxide, 'Zoxide jump')
  map('n', 'g/', jump_path_prompt, 'Jump to path (Tab completion)')
  map('n', 'm', manage_bookmarks, 'Bookmarks menu')
  map('n', "'", open_bookmarks_jump, 'Jump to bookmark')
  map('n', 'gh', function()
    load_dir(vim.env.HOME or '~')
  end, 'Go to home (~)')
  map('n', 'gc', function()
    load_dir(vim.env.XDG_CONFIG_HOME or ((vim.env.HOME or '~') .. '/.config'))
  end, 'Go to ~/.config')
  map('n', 'gn', function()
    load_dir(vim.fn.stdpath 'config')
  end, 'Go to Neovim config')
  map('n', 'gd', function()
    load_dir((vim.env.HOME or '~') .. '/Downloads')
  end, 'Go to ~/Downloads')
  map('n', 'g~', function()
    if state.last_dir and vim.uv.fs_stat(state.last_dir) then
      load_dir(state.last_dir)
    else
      load_dir(vim.env.HOME or '~')
    end
  end, 'Go to previous dir')
  map('n', 'gr', function()
    local git_dir = vim.fs.find('.git', { upward = true, path = state.dir or vim.fn.getcwd() })[1]
    load_dir(git_dir and vim.fs.dirname(git_dir) or vim.fn.getcwd())
  end, 'Go to git root / cwd')
  map('n', 'g.', function()
    if has_modified_canola_bufs() then
      return NVMessages.warn 'Save or discard modal edits before toggling hidden files'
    end
    require('canola').toggle_hidden()
    vim.schedule(function()
      render_parent()
      refresh_winbars()
      refresh_stage_marks()
      update_preview_now(true)
    end)
  end, 'Toggle hidden dotfiles')
  map('n', 'q', function()
    NVMiller.close()
  end, 'Hide Miller (persist state)')
  map('n', '?', open_cheatsheet, 'Show Miller keymaps')
  map('n', 'g?', open_cheatsheet, 'Show Miller keymaps')

  -- Prevent insert-mode <C-l> from jumping into the preview split.
  map('i', '<C-l>', '<Nop>', 'Keep focus in center')

  -- Save modal edits in Miller
  local function save_edits()
    if vim.fn.mode():sub(1, 1) == 'i' then
      vim.cmd 'stopinsert'
    end
    if state.root_mode then
      return NVMessages.info 'Root dir is read-only; use ga/gR/g!/gm/gS for elevated changes'
    end
    require('canola').save(nil, function(err)
      if err and tostring(err) ~= 'Canceled' then
        NVMessages.error('Save failed: ' .. tostring(err))
      elseif not err then
        NVBuffers.prune_deleted()
      end
      if state.open then
        vim.schedule(function()
          render_parent()
          refresh_winbars()
          refresh_stage_marks()
          update_preview_now(true)
          refresh_git_status()
        end)
      end
    end)
  end
  map({ 'n', 'i', 'v' }, '<C-s>', save_edits, 'Save changes')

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
  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'BufWinEnter' }, {
    group = group,
    buffer = buf,
    callback = function()
      if state.open then
        vim.schedule(function()
          refresh_winbars()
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
          update_preview_now(true)
          refresh_git_status()
        end)
      end
    end,
  })
  vim.api.nvim_create_autocmd('BufWipeout', {
    group = group,
    buffer = buf,
    once = true,
    callback = function()
      pcall(vim.api.nvim_del_augroup_by_id, group)
    end,
  })
end

-- ── open / close / cleanup ─────────────────────────────────────────────────

local function reset_window_state()
  state.open = false
  state.preview_key = nil
  state.filter = ''
  state.root_mode = false
  restore_top_bar()
  if state.preview_timer then
    state.preview_timer:stop()
    state.preview_timer:close()
    state.preview_timer = nil
  end
  if state.preview_win then
    NVPreview.clear_image(state.preview_win)
  end
  state.tab = nil
  state.parent_win = nil
  state.parent_buf = nil
  state.center_win = nil
  state.center_buf = nil
  state.preview_win = nil
  state.preview_buf = nil
end

function NVMiller.is_open()
  return state.open and state.tab ~= nil and vim.api.nvim_tabpage_is_valid(state.tab) and valid(state.center_win)
end

function NVMiller.is_active_tab()
  return NVMiller.is_open() and vim.api.nvim_get_current_tabpage() == state.tab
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
  if not force and has_modified_canola_bufs() then
    guard_unsaved(function()
      NVMiller.close(target_tab, { force = true, reset = reset })
    end)
    return true
  end

  local was_current_miller = is_miller_tab(vim.api.nvim_get_current_tabpage())
  local source_tab, source_win = state.source_tab, state.source_win
  if reset then
    state.tabs = {}
    state.active_tab = 1
    state.last_dir = nil
    state.dir = nil
    state.stage = { mode = nil, paths = {} }
  else
    save_active_tab()
  end

  reset_window_state()

  if target_tab and vim.api.nvim_tabpage_is_valid(target_tab) then
    if #vim.api.nvim_list_tabpages() == 1 then
      -- Cannot :tabclose the last tabpage: convert it cleanly into an empty editor buffer.
      vim.t[target_tab].nv_miller = nil
      vim.api.nvim_set_current_tabpage(target_tab)
      pcall(vim.cmd, 'only | enew')
    else
      pcall(vim.api.nvim_set_current_tabpage, target_tab)
      pcall(vim.cmd, 'tabclose')
    end
  end

  if was_current_miller then
    if source_tab and vim.api.nvim_tabpage_is_valid(source_tab) then
      pcall(vim.api.nvim_set_current_tabpage, source_tab)
    end
    if valid(source_win) and vim.api.nvim_win_get_tabpage(source_win) == vim.api.nvim_get_current_tabpage() then
      pcall(vim.api.nvim_set_current_win, source_win)
    end
  end
  state.source_tab = nil
  state.source_win = nil
  return true
end

---@param dir? string
---@param focus_name? string
function NVMiller.open(dir, focus_name)
  if not pcall(require, 'canola') then
    return NVMessages.warn 'Miller requires canola.nvim (unavailable in this launch profile)'
  end
  if NVMiller.is_open() then
    vim.api.nvim_set_current_tabpage(state.tab)
    if dir then
      load_dir(dir, focus_name)
    else
      vim.api.nvim_set_current_win(state.center_win)
    end
    return
  end
  -- Clean up any zombie tab left behind if center_win was closed externally.
  if state.tab and vim.api.nvim_tabpage_is_valid(state.tab) then
    NVMiller.close(state.tab, { force = true })
  end

  local restored_filter = ''
  if not dir then
    local saved = active_tab_obj()
    if saved and saved.dir and (vim.uv.fs_stat(saved.dir) or sudo.is_unreadable(saved.dir)) then
      dir = saved.dir
      focus_name = focus_name or saved.focus_name
      restored_filter = saved.filter or ''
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
  local start_dir = norm_dir(dir)
  if #state.tabs == 0 then
    state.tabs = {
      { dir = start_dir, filter = restored_filter, focus_name = focus_name, marks = {}, history = { { dir = start_dir, focus_name = focus_name } }, hist_idx = 1 },
    }
    state.active_tab = 1
  else
    local t = active_tab_obj()
    t.dir = start_dir
    t.focus_name = focus_name
  end

  state.source_tab = vim.api.nvim_get_current_tabpage()
  state.source_win = vim.api.nvim_get_current_win()

  vim.cmd 'tabnew'
  state.tab = vim.api.nvim_get_current_tabpage()
  vim.t[state.tab].nv_miller = true
  state.open = true

  -- Left: parent column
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
  vim.wo[state.parent_win].cursorline = false
  vim.wo[state.parent_win].wrap = false
  vim.wo[state.parent_win].winfixwidth = true
  vim.wo[state.parent_win].winbar = ''

  -- Center: canola editable buffer
  vim.cmd 'rightbelow vsplit'
  state.center_win = vim.api.nvim_get_current_win()
  local placeholder = vim.api.nvim_create_buf(false, true)
  vim.bo[placeholder].bufhidden = 'wipe'
  vim.api.nvim_win_set_buf(state.center_win, placeholder)
  vim.wo[state.center_win].number = false
  vim.wo[state.center_win].relativenumber = false
  vim.wo[state.center_win].signcolumn = 'yes:1'
  vim.wo[state.center_win].foldcolumn = '0'
  vim.wo[state.center_win].cursorline = true
  vim.wo[state.center_win].wrap = false
  vim.wo[state.center_win].winfixwidth = true
  vim.wo[state.center_win].winbar = ''

  -- Right: preview column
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
  vim.wo[state.preview_win].cursorline = false
  vim.wo[state.preview_win].wrap = false
  vim.wo[state.preview_win].spell = false
  vim.wo[state.preview_win].winhighlight = 'WinBar:Normal,WinBarNC:Normal'

  -- Clean return keys if the user intentionally focuses the preview pane (<C-w>l).
  for _, lhs in ipairs { 'q', '<Esc>', '<C-h>' } do
    vim.keymap.set('n', lhs, function()
      if valid(state.center_win) then
        vim.api.nvim_set_current_win(state.center_win)
      end
    end, { buffer = state.preview_buf, nowait = true, silent = true })
  end

  show_top_bar()
  resize_columns()
  load_dir(start_dir, focus_name, { skip_history = true, keep_filter = restored_filter, force_nav = true })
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
  local in_miller = is_miller_tab(vim.api.nvim_get_current_tabpage())
  local win = (in_miller and valid(state.source_win)) and state.source_win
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

-- ── statusline helpers ─────────────────────────────────────────────────────

local function format_perms_statusline(mode, ftype)
  local bit = require 'bit'
  local perms = bit.band(mode, 0xfff)
  local first_map = {
    directory = { 'd', 'NvBlue' },
    link = { 'l', 'NvCyan' },
    fifo = { 'p', 'NvMagenta' },
    socket = { 's', 'NvMagenta' },
    char = { 'c', 'NvYellow' },
    block = { 'b', 'NvYellow' },
  }
  local f = first_map[ftype] or { '.', 'NvStMuted' }
  local out = { ('%%#%s#%s'):format(f[2], f[1]) }
  local function emit_bit(mask, ch, hl, special_mask, sp_lo, sp_hi)
    local has = bit.band(perms, mask) ~= 0
    if special_mask and bit.band(perms, special_mask) ~= 0 then
      out[#out + 1] = ('%%#NvMagenta#%s'):format(has and sp_lo or sp_hi)
    elseif has then
      out[#out + 1] = ('%%#%s#%s'):format(hl, ch)
    else
      out[#out + 1] = '%#NvStMuted#-'
    end
  end
  emit_bit(0x100, 'r', 'NvYellow')
  emit_bit(0x080, 'w', 'NvRed')
  emit_bit(0x040, 'x', 'NvGreen', 0x800, 's', 'S')
  emit_bit(0x020, 'r', 'NvYellow')
  emit_bit(0x010, 'w', 'NvRed')
  emit_bit(0x008, 'x', 'NvGreen', 0x400, 's', 'S')
  emit_bit(0x004, 'r', 'NvYellow')
  emit_bit(0x002, 'w', 'NvRed')
  emit_bit(0x001, 'x', 'NvGreen', 0x200, 't', 'T')
  return table.concat(out) .. (' %%#NvStMuted#%04o%%#NvSt#'):format(perms)
end

--- Right-side lualine metadata for the hovered entry: `user:group drwxrwx--- 0770`.
---@return string
function NVMiller.entry_meta_statusline()
  if not NVMiller.is_active_tab() then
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
  if not NVMiller.is_active_tab() then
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
    parts[#parts + 1] = ('%%#NvYellow#%s %d%%#NvSt#'):format(STAGE_BLOCK, m)
  end
  if state.stage.mode and #state.stage.paths > 0 then
    local hl = state.stage.mode == 'cut' and 'NvRed' or 'NvGreen'
    parts[#parts + 1] = ('%%#%s#%s %d %s%%#NvSt#'):format(hl, STAGE_BLOCK, #state.stage.paths, state.stage.mode)
  end
  return table.concat(parts, '  ')
end

-- ── setup ──────────────────────────────────────────────────────────────────

function NVMiller.setup()
  sudo.setup()

  if NVTabs and NVTabs.register_type then
    NVTabs.register_type {
      name = 'miller',
      is_temporary = true,
      is_match = is_miller_tab,
      close_hook = function(tab)
        return NVMiller.close(tab, { force = true })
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

  vim.api.nvim_create_user_command('Miller', function(args)
    local arg = vim.trim(args.args)
    NVMiller.open(arg ~= '' and arg or nil)
  end, { nargs = '?', complete = 'dir', desc = 'Open Miller file explorer' })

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
        update_preview_now(true)
      end
    end,
  })
  vim.api.nvim_create_autocmd('WinEnter', {
    group = group,
    callback = function()
      if NVMiller.is_active_tab() and vim.api.nvim_get_current_win() == state.parent_win and valid(state.center_win) then
        vim.schedule(function()
          if NVMiller.is_active_tab() and vim.api.nvim_get_current_win() == state.parent_win and valid(state.center_win) then
            pcall(vim.api.nvim_set_current_win, state.center_win)
          end
        end)
      end
    end,
  })
  vim.api.nvim_create_autocmd('WinClosed', {
    group = group,
    callback = function(ev)
      local win = tonumber(ev.match)
      if state.open and win and win == state.center_win then
        vim.schedule(function()
          if state.open and not valid(state.center_win) then
            NVMiller.close(state.tab, { force = true })
          end
        end)
      end
    end,
  })
  vim.api.nvim_create_autocmd('TabLeave', {
    group = group,
    callback = function()
      if state.open and is_miller_tab(vim.api.nvim_get_current_tabpage()) and state.preview_win then
        NVPreview.clear_image(state.preview_win)
      end
    end,
  })
  vim.api.nvim_create_autocmd('TabEnter', {
    group = group,
    callback = function()
      if NVMiller.is_active_tab() then
        show_top_bar()
        update_preview_now(true)
      else
        restore_top_bar()
      end
    end,
  })
  vim.api.nvim_create_autocmd('TabClosed', {
    group = group,
    callback = function()
      if state.open and not (state.tab and vim.api.nvim_tabpage_is_valid(state.tab)) then
        reset_window_state()
        state.source_tab = nil
        state.source_win = nil
      end
    end,
  })
end

return NVMiller
