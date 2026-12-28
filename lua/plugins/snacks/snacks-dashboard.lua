NVSnacksDashboard = {}

function NVSnacksDashboard.should_show()
  return NVEnv.startup.policy.dashboard.show
end

function NVSnacksDashboard.is_active()
  return vim.bo.filetype == 'snacks_dashboard'
end

--- The dashboard buffer exists. Lazy opens its own view over it while an
--- install or update runs, so it is not the current buffer then.
function NVSnacksDashboard.is_loaded()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.b[buf].snacks_main and vim.bo[buf].filetype == 'snacks_dashboard' then
      return true
    end
  end
  return false
end

local function has_startup_file()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative == '' then
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.bo[buf].buftype == '' and vim.api.nvim_buf_get_name(buf) ~= '' then
        return true
      end
    end
  end
  return false
end

local function restore_editor_opts(win)
  if not (win and vim.api.nvim_win_is_valid(win)) then
    return
  end
  if NVSlots and NVSlots.editor_window then
    NVSlots.editor_window(win)
    return
  end
  vim.wo[win].number = true
  vim.wo[win].relativenumber = true
  vim.wo[win].signcolumn = 'yes'
  vim.wo[win].cursorline = true
end

function NVSnacksDashboard.setup()
  NVClose.register('dashboard', function()
    return NVSnacksDashboard.is_active()
  end)
  -- Full screen at startup; opened in VimEnter itself (not scheduled) so the
  -- first frame draws the dashboard directly without mutating window options
  -- before exrc / startup files have a chance to open.
  if vim.v.vim_did_enter == 0 and NVSnacksDashboard.should_show() then
    local laststatus = vim.o.laststatus
    vim.api.nvim_create_autocmd('VimEnter', {
      once = true,
      callback = function()
        -- The dashboard draws at VimEnter; lazy.nvim measures the startup time
        -- at UIEnter, after that. Redraw once the time is known so the footer
        -- shows it.
        vim.api.nvim_create_autocmd('User', {
          pattern = 'LazyVimStarted',
          once = true,
          callback = function()
            if NVSnacksDashboard.is_active() then
              pcall(function()
                require('snacks').dashboard.update()
              end)
            end
          end,
        })
        if NVSnacksDashboard.open() and NVSnacksDashboard.is_active() then
          local dash_win = vim.api.nvim_get_current_win()
          vim.o.laststatus = 0
          vim.api.nvim_create_autocmd('BufWinLeave', {
            buffer = vim.api.nvim_get_current_buf(),
            once = true,
            callback = function()
              vim.o.laststatus = laststatus
              vim.schedule(function()
                restore_editor_opts(dash_win)
              end)
            end,
          })
        else
          vim.o.laststatus = laststatus
          restore_editor_opts(vim.api.nvim_get_current_win())
        end
      end,
    })
  end
end

--- Open the dashboard in the content window (snacks' own autostart is
--- disabled so startup order is ours).
---@param force? boolean Bypass startup policy gate (e.g. restart from dashboard)
---@return boolean
function NVSnacksDashboard.open(force)
  if not force and (not NVSnacksDashboard.should_show() or vim.fn.argc() > 0 or has_startup_file()) then
    return false
  end
  local ok, snacks = pcall(require, 'snacks')
  if not ok then
    return false
  end
  local win = NVSlots and NVSlots.content_win and NVSlots.content_win()
  if not win then
    return false
  end
  local opened, dash = pcall(snacks.dashboard.open, { win = win })
  return opened and dash ~= nil
end

return {
  'folke/snacks.nvim',
  opts = {
    dashboard = {
      enabled = false,
      sections = {
        { section = 'header', padding = 1 },
        -- Status chips: version, branch and launch profile, the same facts the
        -- statusline and session panel leave out.
        function()
          local version = vim.version()
          local profile = require('config.profile').kind() or 'workspace'
          local text = {
            { ' 󰚩 nvim ' .. version.major .. '.' .. version.minor .. '.' .. version.patch .. ' ', hl = 'special' },
            { '   ', hl = 'footer' },
          }
          -- The branch chip only appears inside a repository; a detached HEAD
          -- has no branch name.
          local in_repo, branch = NVFS.git_branch(vim.fn.getcwd(-1, 0))
          if in_repo then
            vim.list_extend(text, {
              { '  ' .. (branch and branch ~= '' and branch or 'no branch') .. ' ', hl = 'special' },
              { '   ',                                                             hl = 'footer' },
            })
          end
          text[#text + 1] = { ' ' .. profile .. ' ', hl = 'special' }
          return { align = 'center', padding = 1, text = text }
        end,
        function()
          return {
            {
              title = '󰉋  ' .. vim.fn.fnamemodify(vim.fn.getcwd(-1, 0), ':~'),
              align = 'center',
              hl = 'SnacksDashboardDir',
              padding = 1,
            },
          }
        end,
        { section = 'keys',   gap = 1,    padding = 1 },
        { section = 'startup' },
      },
      preset = {
        keys = function()
          local items = {}

          NVLazy.check_updates_early()
          local missing, updates = NVLazy.anything_missing(), NVLazy.update_count()
          if missing or updates > 0 then
            local desc = missing and
                (updates > 0 and ('Install + update plugins (%d)'):format(updates) or 'Install plugins')
                or ('Update plugins (%d)'):format(updates)
            table.insert(items, {
              icon = ' ',
              key = 'i',
              desc = desc,
              action = function()
                -- update() also installs anything missing.
                if updates > 0 then
                  require('lazy').update()
                else
                  NVLazy.install()
                end
              end,
            })
          end

          if NVSession and NVSession.can_restore() then
            table.insert(items, { icon = ' ', key = 'l', desc = 'Restore Session', action = NVSession.restore })
          end

          table.insert(items, { icon = ' ', key = 'g', desc = 'LazyGit', action = NVSLazygit.show })
          table.insert(items, { icon = ' ', key = 'f', desc = 'Find file', action = NVFffPicker.find_files })
          table.insert(items, { icon = ' ', key = 's', desc = 'Find text', action = NVFffPicker.live_grep })
          table.insert(items, { icon = ' ', key = 'r', desc = 'Recent Files', action = NVSPickers.recent })
          -- ' ' TODO: make a new file option?
          table.insert(items, { icon = ' ', key = 'q', desc = 'Quit', action = ':qa' })

          return items
        end,
      },
    },
  },
}
