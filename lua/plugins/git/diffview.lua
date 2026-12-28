NVDiffview = {}

local dv_fn = {}
local cleanup_scheduled = {}

-- diffview-diff ($NVIM path): the wrapper copies Git's temporary difftool
-- files into a private directory with left/ and right/ subdirectories and
-- invokes NVDiffview.open_difftool remotely. The copies are view-only and
-- must outlive that call, so lifecycle state is the pending directory during
-- the synchronous open plus per-view associations kept until the view closes:
-- the copies' directory, and the historical buffers it produced.
local difftool_dirs = setmetatable({}, { __mode = 'k' })
local pending_difftool_dir

-- Historical buffers opened in a difftool view, recorded per view so they can
-- be wiped when that view closes. Diffview deliberately retains LOCAL buffers
-- (their backing copies are temporary), so without this the deleted-file
-- entries would stay listed and loaded in the buffer picker forever.
local difftool_bufs = setmetatable({}, { __mode = 'k' })

-- Originating tab/window captured before opening a Diffview tab, so closing
-- Diffview returns to where the user came from instead of the right-neighbor tab.
local origin_by_view = setmetatable({}, { __mode = 'k' })
local pending_origin

function NVDiffview.record_origin()
  pending_origin = {
    tab = vim.api.nvim_get_current_tabpage(),
    win = vim.api.nvim_get_current_win(),
  }
end

local function view_for_tab(tabid)
  if not package.loaded['diffview.lib'] then
    return nil
  end
  local ok, dv = pcall(require, 'diffview.lib')
  if not ok or not dv.views then
    return nil
  end
  for _, view in ipairs(dv.views) do
    if view.tabpage == tabid then
      return view
    end
  end
  return nil
end

function NVDiffview.is_diffview_tab(tabid)
  return view_for_tab(tabid) ~= nil
end

function NVDiffview.ensure_hidden(tabid)
  local view = tabid and view_for_tab(tabid) or dv_fn.current_diff()
  if not view then
    return false
  end
  if view.tabpage and vim.api.nvim_tabpage_is_valid(view.tabpage) and vim.api.nvim_get_current_tabpage() ~= view.tabpage then
    vim.api.nvim_set_current_tabpage(view.tabpage)
  end
  dv_fn.hide_current_diff()
  return not (view.tabpage and vim.api.nvim_tabpage_is_valid(view.tabpage))
end

-- Resolve the wrapper's single copied file on one side of the private
-- directory and verify it is readable: Diffview's entry point only checks
-- readability before it schedules the actual buffer reads.
local function difftool_side(dirpath)
  local name
  for entry in vim.fs.dir(dirpath) do
    if name then
      error(('NVDiffview.open_difftool: multiple copies in %s'):format(dirpath), 0)
    end
    name = entry
  end
  if not name then
    error(('NVDiffview.open_difftool: no copy in %s'):format(dirpath), 0)
  end
  local path = dirpath .. '/' .. name
  if vim.fn.filereadable(path) ~= 1 then
    error(('NVDiffview.open_difftool: file not readable: %s'):format(path), 0)
  end
  return path
end

-- Remote difftool entry point (diffview-diff with a reachable $NVIM): open
-- the wrapper's copied pair in a new Diffview tab and own the copies'
-- directory until that view closes. Invoked remotely; any failure before
-- ownership transfers deletes the directory and errors back to the caller.
function NVDiffview.open_difftool(dir)
  local files = { difftool_side(dir .. '/left'), difftool_side(dir .. '/right') }

  -- view_opened fires synchronously from view:open(), before Diffview
  -- schedules the actual file reads: the association must happen during
  -- this call, and the caller may return as soon as it succeeds.
  pending_difftool_dir = dir
  local ok, err = pcall(require('diffview').diff_files, files)
  local claimed = pending_difftool_dir == nil
  pending_difftool_dir = nil

  if claimed then
    -- A view took ownership in view_opened; cleanup happens in view_closed,
    -- never on the caller side.
    return true
  end

  -- Opening failed before association: delete the copies and report the
  -- failure to the remote caller.
  vim.fn.delete(dir, 'rf')
  if not ok then
    error(err, 0)
  end
  error('NVDiffview.open_difftool: failed to open Diffview for ' .. dir, 0)
end

-- Worktree difftool entry point (diffview-diff fast path): the wrapper has
-- classified the comparison as reproducible against the real working-tree
-- file and passes the repository-relative path, the revision ('' = index vs
-- worktree, 'HEAD' = clean index), and the repository root. No temporary
-- directory is involved and none is claimed: the worktree side is the real
-- file, so the diff is editable like a plain :DiffviewOpen, while the
-- existing view hooks (tab label, close behavior) still apply.
---@param path string Repository-relative worktree path
---@param rev string '' = index vs worktree, 'HEAD' = HEAD vs index
---@param root string? Repository toplevel, passed as Diffview's -C flag
function NVDiffview.open_worktree(path, rev, root)
  local args = {}
  if root and root ~= '' then
    args[#args + 1] = '-C' .. root
  end
  if rev and rev ~= '' then
    args[#args + 1] = rev
  end
  args[#args + 1] = '--'
  args[#args + 1] = path

  -- Same construction as :DiffviewOpen: lib.diffview_open returns a new
  -- (not yet opened) view or switches to a matching existing one, and
  -- view:open() fires the view_opened hook synchronously, so the caller may
  -- return as soon as this succeeds.
  local view = require('diffview.lib').diffview_open(args)
  if not view then
    error('NVDiffview.open_worktree: failed to open Diffview for ' .. path, 0)
  end
  if not (view.tabpage and vim.api.nvim_tabpage_is_valid(view.tabpage)) then
    view:open()
  end
  return true
end

-- Only user actions finish a dedicated difftool invocation. Session cleanup
-- continues to use ensure_hidden(), which never exits the editor.
function NVDiffview.close()
  local view = dv_fn.current_diff()
  if not view then
    return false
  end
  local tab = view.tabpage
  if NVEnv.startup.purpose == 'difftool' then
    NVQuit.save_and_quit()
    return true
  end
  dv_fn.hide_current_diff()
  local still_open = tab ~= nil and vim.api.nvim_tabpage_is_valid(tab) and NVDiffview.is_diffview_tab(tab)
  if still_open then
    NVMessages.warn 'Diffview has unsaved stage changes (use :DiffviewClose! to force)'
    return false
  end
  return true
end

function NVDiffview.close_other_tabs(view)
  if NVEnv.startup.purpose ~= 'difftool' then
    return
  end
  if not view or cleanup_scheduled[view.tabpage] then
    return
  end
  cleanup_scheduled[view.tabpage] = true
  -- Diffview creates its tab during the open event. Defer until that tab and
  -- the original editor tab are both fully registered, then keep only the
  -- Diffview tab for a dedicated difftool invocation.
  vim.defer_fn(function()
    if not vim.api.nvim_tabpage_is_valid(view.tabpage) then
      cleanup_scheduled[view.tabpage] = nil
      return
    end
    local diff_tab = view.tabpage
    local tabs = vim.api.nvim_list_tabpages()
    for _, tab in ipairs(tabs) do
      if tab ~= diff_tab and vim.api.nvim_tabpage_is_valid(tab) then
        vim.api.nvim_set_current_tabpage(tab)
        pcall(vim.cmd, 'tabclose')
      end
    end
    if vim.api.nvim_tabpage_is_valid(diff_tab) then
      vim.api.nvim_set_current_tabpage(diff_tab)
    end
    vim.schedule(function()
      vim.o.showtabline = 2
    end)
    cleanup_scheduled[diff_tab] = nil
  end, 50)
end

function NVDiffview.setup()
  -- The close key (<M-w>) runs through NVClose before any buffer is deleted, so
  -- a diff view is torn down rather than replaced by the next buffer.
  NVClose.register('diffview', function()
    if not NVDiffview.is_diffview_tab(vim.api.nvim_get_current_tabpage()) then
      return false
    end
    return NVDiffview.close()
  end)

  NVTabs.register_type {
    name = 'diffview',
    is_temporary = true,
    is_match = NVDiffview.is_diffview_tab,
    close_hook = NVDiffview.ensure_hidden,
  }
end

function dv_fn.current_diff()
  if not package.loaded['diffview.lib'] then
    return nil
  end
  local ok, dv = pcall(require, 'diffview.lib')
  if not ok then
    return nil
  end
  return dv.get_current_view()
end

function dv_fn.hide_current_diff()
  vim.cmd 'DiffviewClose'
end

return {
  'dlyongemallo/diffview-plus.nvim',
  init = NVDiffview.setup,
  cmd = {
    'DiffviewOpen',
    'DiffviewClose',
    'DiffviewToggle',
    'DiffviewFileHistory',
    'DiffviewLog',
    'DiffviewDiffFiles',
    'DiffviewMergeFiles',
  },
  opts = function()
    return {
      enhanced_diff_hl = true,
      show_help_hints = false,
      watch_index = true,

      view = {
        merge_tool = {
          layout = 'diff3_mixed',
        },
      },

      keymaps = {
        -- stylua: ignore
        view = {
          { 'n', NVKeymaps.close, NVDiffview.close, { desc = 'Close Diffview' } },
          { 'n', 'q', NVDiffview.close, { desc = 'Close Diffview' } },
          { 'n', '<Esc>', NVDiffview.close, { desc = 'Close Diffview' } },
        },

        -- Conflict resolution keeps diffview's own defaults (<leader>co / ct /
        -- cb / ca, [x ]x, dx); close keys dismiss the whole view cleanly.
        -- stylua: ignore
        file_panel = {
          { 'n', NVKeymaps.close, NVDiffview.close, { desc = 'Close Diffview' } },
          { 'n', 'q', NVDiffview.close, { desc = 'Close Diffview' } },
          { 'n', '<Esc>', NVDiffview.close, { desc = 'Close Diffview' } },
        },

        -- stylua: ignore
        file_history_panel = {
          { 'n', NVKeymaps.close, NVDiffview.close, { desc = 'Close Diffview' } },
          { 'n', 'q', NVDiffview.close, { desc = 'Close Diffview' } },
          { 'n', '<Esc>', NVDiffview.close, { desc = 'Close Diffview' } },
        },
      },

      -- ── hooks: tab restoration + diff chrome + cleanup ────────
      hooks = {
        view_opened = function(view)
          if pending_origin then
            origin_by_view[view] = pending_origin
            pending_origin = nil
          else
            local prev_nr = vim.fn.tabpagenr '#'
            local tabs = vim.api.nvim_list_tabpages()
            local prev_tab = prev_nr > 0 and tabs[prev_nr] or nil
            if prev_tab and prev_tab ~= view.tabpage and vim.api.nvim_tabpage_is_valid(prev_tab) then
              origin_by_view[view] = { tab = prev_tab }
            end
          end
          -- Own the difftool copies for exactly the view opened by
          -- NVDiffview.open_difftool: this fires synchronously from
          -- view:open() before Diffview schedules the actual file reads.
          if pending_difftool_dir then
            difftool_dirs[view] = pending_difftool_dir
            pending_difftool_dir = nil
          end
          NVDiffview.close_other_tabs(view)
        end,
        view_closed = function(view)
          -- Wipe the historical buffers only together with the view that
          -- opened them. The tab is already closed here, so no window displays
          -- them and forced deletion is safe even though the copies on disk may
          -- already be gone.
          local bufs = view and difftool_bufs[view] or nil
          if bufs then
            difftool_bufs[view] = nil
            for bufnr in pairs(bufs) do
              if vim.api.nvim_buf_is_valid(bufnr) then
                vim.api.nvim_buf_delete(bufnr, { force = true })
              end
            end
          end
          -- Delete the copies only together with the view that owns them.
          local dir = view and difftool_dirs[view] or nil
          if dir then
            difftool_dirs[view] = nil
            vim.fn.delete(dir, 'rf')
          end
          -- Return to the originating tab/window instead of the right neighbor.
          local origin = view and origin_by_view[view] or nil
          if origin then
            origin_by_view[view] = nil
            vim.schedule(function()
              if origin.tab and vim.api.nvim_tabpage_is_valid(origin.tab) and not NVTabs.is_temporary(origin.tab) then
                pcall(vim.api.nvim_set_current_tabpage, origin.tab)
                if origin.win and vim.api.nvim_win_is_valid(origin.win) and vim.api.nvim_win_get_tabpage(origin.win) == origin.tab then
                  pcall(vim.api.nvim_set_current_win, origin.win)
                end
              end
              if package.loaded['features.layout.data'] then
                require('features.layout.data').refresh_git()
              end
            end)
          elseif package.loaded['features.layout.data'] then
            vim.schedule(function()
              require('features.layout.data').refresh_git()
            end)
          end
        end,
        diff_buf_read = function(bufnr)
          local win = vim.fn.bufwinid(bufnr)
          local tab = win ~= -1 and vim.api.nvim_win_get_tabpage(win) or nil
          local view = (tab and view_for_tab(tab)) or dv_fn.current_diff()
          local historical = view ~= nil and difftool_dirs[view] ~= nil
          if not historical and view ~= nil and NVEnv.startup.purpose == 'difftool' then
            local ok, FileDiffView = pcall(function()
              return require('diffview.scene.views.diff.file_diff_view').FileDiffView
            end)
            historical = ok and FileDiffView ~= nil and view:instanceof(FileDiffView)
          end
          if historical then
            vim.bo[bufnr].readonly = true
            vim.bo[bufnr].modifiable = false
            -- Record exactly the buffers this guard classified as historical
            -- so view_closed can wipe them without traversing Diffview state.
            if view then
              local bufs = difftool_bufs[view]
              if not bufs then
                bufs = {}
                difftool_bufs[view] = bufs
              end
              bufs[bufnr] = true
            end
          end
        end,
        diff_buf_win_enter = function(_bufnr, winid, ctx)
          -- Guarantee editor chrome in diff panes even when Diffview was
          -- opened from a slot panel whose window had numbers/signs disabled.
          if winid and vim.api.nvim_win_is_valid(winid) then
            vim.wo[winid].number = true
            vim.wo[winid].relativenumber = true
            vim.wo[winid].signcolumn = 'yes'
            vim.wo[winid].cursorline = true
            vim.wo[winid].winbar = ''
          end
          local layout_name = ctx and ctx.layout_name or ''
          if layout_name:match '^diff2' then
            if ctx.symbol == 'a' then
              vim.opt_local.winhl = table.concat({
                'DiffAdd:DiffviewDiffDelete',
                'DiffDelete:DiffviewDiffFill',
                'DiffChange:DiffviewDiffDelete',
                'DiffText:DiffviewDiffDeleteText',
              }, ',')
            elseif ctx.symbol == 'b' then
              vim.opt_local.winhl = table.concat({
                'DiffAdd:DiffviewDiffAdd',
                'DiffChange:DiffviewDiffAdd',
                'DiffText:DiffviewDiffAddText',
                'DiffDelete:DiffviewDiffFill',
              }, ',')
            end
          else
            vim.opt_local.winhl = ''
          end
        end,
      },
    }
  end,

  -- Git views under <leader>g (lazygit is <M-g>).
  keys = {
    {
      '<Leader>gl',
      function()
        if NVTabs.is_temporary(vim.api.nvim_get_current_tabpage()) then
          return
        end
        NVDiffview.record_origin()
        vim.cmd 'DiffviewFileHistory'
      end,
      desc = 'Git log (repository history)',
    },
    {
      '<Leader>gg',
      function()
        if NVTabs.is_temporary(vim.api.nvim_get_current_tabpage()) then
          return
        end
        NVDiffview.record_origin()
        vim.cmd 'DiffviewOpen'
      end,
      desc = 'Git changes (diffview)',
    },
    {
      '<Leader>gh',
      function()
        if NVTabs.is_temporary(vim.api.nvim_get_current_tabpage()) then
          return
        end
        NVDiffview.record_origin()
        vim.cmd 'DiffviewFileHistory %'
      end,
      desc = 'File history',
    },
    {
      '<Leader>gH',
      function()
        if NVTabs.is_temporary(vim.api.nvim_get_current_tabpage()) then
          return
        end
        NVDiffview.record_origin()
        vim.cmd 'DiffviewFileHistory % --pin-local'
      end,
      desc = 'File history (pinned to working tree)',
    },
  },
}
