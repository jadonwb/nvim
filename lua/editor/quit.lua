NVQuit = {}

local busy = false

--- True while the unsaved-changes review runs (it shows each buffer in turn).
---@return boolean
function NVQuit.is_reviewing()
  return busy
end
local function report(err)
  vim.notify(tostring(err), vim.log.levels.ERROR, { title = 'Editor' })
end

-- Keep the final content window intact. Only the "more than one content window
-- may close" quit policy lives here; slot windows are never content windows.
---@param win WinID
---@return boolean
local function is_content_win(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  if vim.api.nvim_win_get_config(win).relative ~= '' then
    return false
  end
  local buf = vim.api.nvim_win_get_buf(win)
  return vim.b[buf].nv_slot == nil
end

local function can_close_main_window(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local tab = vim.api.nvim_win_get_tabpage(win)
  local main = {}
  for _, candidate in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if is_content_win(candidate) then
      main[#main + 1] = candidate
    end
  end
  return #main > 1 and vim.tbl_contains(main, win)
end

--- Buffers whose unsaved changes mean lost work: files (`buftype` empty or
--- `acwrite` with a name). Panel, prompt, terminal, tree and scratch buffers
--- are never "unsaved changes"; canola buffers confirm their own edits.
local function needs_review(buf)
  if not (vim.api.nvim_buf_is_valid(buf) and vim.bo[buf].modified) then
    return false
  end
  local bt = vim.bo[buf].buftype
  if vim.b[buf].nv_slot ~= nil or vim.bo[buf].filetype == 'canola' then
    return false
  end
  return bt == '' or (bt == 'acwrite' and vim.api.nvim_buf_get_name(buf) ~= '')
end

local function modified_buffers(only)
  local result = {}
  for _, buf in ipairs(only or vim.api.nvim_list_bufs()) do
    if needs_review(buf) then
      result[#result + 1] = { buf = buf, name = vim.api.nvim_buf_get_name(buf) }
    end
  end
  return result
end

-- Review all decisions first. Cancellation changes nothing. Write failures
-- abort the operation; already successful writes cannot be rolled back.
local function review(only, done)
  if busy then
    return
  end
  busy = true
  local items, decisions = modified_buffers(only), {}
  local origin = vim.api.nvim_get_current_win()
  local swapped = {}
  local autowrite, autowriteall = vim.o.autowrite, vim.o.autowriteall
  vim.o.autowrite, vim.o.autowriteall = false, false
  local function restore_review_view()
    for win, state in pairs(swapped) do
      if vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(state.buf) then
        vim.api.nvim_win_set_buf(win, state.buf)
        vim.api.nvim_win_call(win, function()
          vim.fn.winrestview(state.view)
        end)
      end
    end
    if vim.api.nvim_win_is_valid(origin) then
      vim.api.nvim_set_current_win(origin)
    end
    vim.o.autowrite, vim.o.autowriteall = autowrite, autowriteall
  end
  local function show_buffer(buf)
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
      if is_content_win(win) then
        vim.api.nvim_set_current_win(win)
        vim.cmd 'redraw'
        return
      end
    end
    local win = NVSlots.content_win()
    if not is_content_win(win) then
      for _, candidate in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if is_content_win(candidate) then
          win = candidate
          break
        end
      end
    end
    assert(win, 'No window available to review unsaved changes')
    if not swapped[win] then
      swapped[win] = { buf = vim.api.nvim_win_get_buf(win), view = vim.api.nvim_win_call(win, vim.fn.winsaveview) }
    end
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_buf(win, buf)
    vim.cmd 'redraw'
  end
  local function abort(err)
    restore_review_view()
    busy = false
    if err then
      report(err)
    end
  end
  local function apply()
    for _, decision in ipairs(decisions) do
      if decision.action == 'write' then
        local ok, err = pcall(function()
          vim.api.nvim_buf_call(decision.buf, function()
            if decision.filename then
              NVEditing.save_as(decision.filename)
            else
              vim.cmd 'silent write'
            end
          end)
          if vim.bo[decision.buf].modified then
            error 'Buffer remains modified after write'
          end
        end)
        if not ok then
          abort('Failed to write: ' .. tostring(err))
          return
        end
      end
    end
    for _, decision in ipairs(decisions) do
      if decision.action == 'discard' and vim.api.nvim_buf_is_valid(decision.buf) then
        vim.bo[decision.buf].modified = false
      end
    end
    restore_review_view()
    local ok, err = pcall(done)
    busy = false
    if not ok then
      report(err)
    end
  end
  --- Ask about one buffer: its decision, or nil when the review is cancelled.
  local function decide(index, item)
    local icon, icon_hl
    local ok, MiniIcons = pcall(require, 'mini.icons')
    if ok then
      icon, icon_hl = MiniIcons.get('file', item.name)
    end
    local choice = vim.async.await(2, NVDialogs.select, {
      title = #items > 1 and ('Unsaved changes  %d/%d'):format(index, #items) or 'Unsaved changes',
      title_icon = '\u{f0193}',
      message = item.name == '' and '[No Name]' or vim.fn.fnamemodify(item.name, ':~:.'),
      icon = icon,
      icon_hl = icon_hl,
      options = { 'Write', 'Discard' },
      shortcuts = { w = 'Write', d = 'Discard' },
      initial_index = 1,
      min_width = 40,
    })
    if choice == 'Discard' then
      return { buf = item.buf, action = 'discard' }
    elseif choice ~= 'Write' then
      return nil
    elseif item.name ~= '' then
      return { buf = item.buf, action = 'write' }
    end
    local filename = vim.async.await(2, NVDialogs.input, { prompt = 'Save As' })
    if not filename or filename == '' then
      return nil
    end
    return { buf = item.buf, action = 'write', filename = filename }
  end

  -- One question per modified buffer, in order; nothing is written until all
  -- are answered. A failure anywhere ends the review without changes.
  vim.async.run(function()
    local ok, err = pcall(function()
      for index, item in ipairs(items) do
        if not vim.api.nvim_buf_is_valid(item.buf) then
          return abort 'Buffer changed during review'
        end
        show_buffer(item.buf)
        local decision = decide(index, item)
        if not decision then
          return abort()
        end
        decisions[#decisions + 1] = decision
      end
      apply()
    end)
    if not ok then
      abort(err)
    end
  end)
end

function NVQuit.save_and_quit()
  review(nil, function()
    NVSession.save()
    -- A successful explicit save must not run destructive save hooks twice.
    local was_saving = NVSession.is_saving()
    NVSession.stop()
    local ok, err = pcall(vim.cmd, 'qall')
    if not ok then
      if was_saving then
        NVSession.apply_policy()
      end
      error(err)
    end
  end)
end

function NVQuit.force_quit()
  NVSession.stop()
  vim.cmd 'qall!'
end

local function other_editor_buffers(buf)
  for _, item in ipairs(NVBuffers.get_managed()) do
    if item.bufnr ~= buf then
      return true
    end
  end
  return false
end

-- This is an invocation-lifetime decision, independent of buffer ordering.
function NVQuit.should_finish(buf)
  local policy = NVEnv.startup.policy.close.finish
  if policy == 'view' then
    if NVEnv.startup.purpose == 'pager' then
      return vim.bo[buf].filetype == 'man'
    end
    return NVDiffview and NVDiffview.is_diffview_tab(vim.api.nvim_get_current_tabpage()) or false
  end
  if policy == 'targets' then
    local target = NVEnv.target_for_buffer(buf)
    for _, path in ipairs(NVEnv.pending_files()) do
      if path ~= target then
        return false
      end
    end
    return true
  end
  return policy == 'last_buffer' and not other_editor_buffers(buf)
end

function NVQuit.close_current(opts)
  if busy then
    return
  end
  opts = opts or {}
  local pager = NVEnv.startup.purpose == 'pager'
  if NVClose.consume(pager and { help_docs = true } or nil) then
    return
  end
  -- A float (dashboard, cheatsheet, notifications, hover, any plugin popup)
  -- is closed, never treated as "delete this buffer": deleting the buffer
  -- under a float leaves the float and the editor in a broken state.
  local cur = vim.api.nvim_get_current_win()
  if vim.fn.getcmdwintype() ~= '' then
    vim.cmd 'quit'
    return
  end
  if vim.api.nvim_win_get_config(cur).relative ~= '' then
    if vim.w[cur].nv_lsp_popup and NVLspUi then
      NVLspUi.close()
    elseif not (NVUi and NVUi.close_win(cur)) then
      pcall(vim.api.nvim_win_close, cur, false)
    end
    return
  end
  -- In a panel the close key hides that panel (remembered per project);
  -- panels never delete buffers or close the editor.
  local slot = NVSlots and NVSlots.slot_of_win and NVSlots.slot_of_win(vim.api.nvim_get_current_win())
  if slot then
    local content = NVSlots.content_win()
    if content and vim.api.nvim_win_is_valid(content) then
      vim.api.nvim_set_current_win(content)
    end
    NVSlots.hide(slot)
    return
  end
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  if NVQuit.should_finish(buf) then
    NVQuit.save_and_quit()
    return
  end
  local target = NVEnv.target_for_buffer(buf)
  review({ buf }, function()
    NVBuffers.delete_buf(buf, win, function(deleted)
      if deleted then
        NVEnv.complete_target(target)
      end
      if deleted and opts.close_window and can_close_main_window(win) then
        vim.api.nvim_win_close(win, false)
      end
      -- Startup arguments can be unloaded, so advance explicitly instead of
      -- assuming they are already eligible for replacement-buffer selection.
      local pending = NVEnv.pending_files()
      if deleted and target and NVEnv.startup.policy.close.finish == 'targets' and #pending > 0 then
        local next_buf = vim.fn.bufadd(pending[1])
        vim.fn.bufload(next_buf)
        vim.bo[next_buf].buflisted = true
        vim.api.nvim_set_current_buf(next_buf)
      end
    end)
  end)
end

-- Picker deletion uses the same unsaved-change transaction as normal close.
function NVQuit.delete_buffers(buffers, done)
  review(buffers, function()
    for _, buf in ipairs(buffers) do
      if NVBuffers.is_managed(buf) then
        local target = NVEnv.target_for_buffer(buf)
        NVBuffers.delete_buf(buf, nil, function(deleted)
          if deleted then
            NVEnv.complete_target(target)
          end
        end)
      end
    end
    if done then
      done()
    end
    vim.schedule(function()
      local finish = NVEnv.startup.policy.close.finish
      if (finish == 'targets' and #NVEnv.pending_files() == 0) or (finish == 'last_buffer' and #NVBuffers.get_managed() == 0) then
        NVQuit.save_and_quit()
      end
    end)
  end)
end

function NVQuit.restart()
  review(nil, function()
    -- Explicitly write the current state even when workspace sessions are off.
    local file = NVSession.save_restart()
    NVEnv.restarting = true
    -- `restart!`: no native session; the snapshot above is the whole state.
    -- Guard against poisoned winwidth < winminwidth before Neovim's :restart
    -- writes its temporary session script.
    if vim.o.winwidth < vim.o.winminwidth then
      vim.o.winwidth = math.max(20, vim.o.winminwidth)
    end
    local command = NVCompat.restart .. ' lua require("editor.session").restore_restart(' .. string.format('%q', file) .. ')'
    vim.env.NVIM_RESTART_SNAPSHOT = file
    local ok, err = pcall(vim.cmd, command)
    vim.env.NVIM_RESTART_SNAPSHOT = nil
    if not ok then
      NVEnv.restarting = false
      error('Restart failed; snapshot retained at ' .. file .. ': ' .. tostring(err))
    end
  end)
end
