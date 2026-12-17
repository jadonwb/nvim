#!/usr/bin/env bash
# Native Neovim 0.13 APIs the config relies on (vim.async, ev.win, anchored
# resize, vim.uri, winpinned, 'autoread' file watchers, vim.log, NVFS.git_branch).
set -uo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/nv-compat.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
export XDG_CONFIG_HOME="$tmp/xdg"
export XDG_STATE_HOME="$tmp/state"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_STATE_HOME"
ln -sfn "$root" "$XDG_CONFIG_HOME/nvim"

repo=$tmp/repo
mkdir -p "$repo"
git -C "$repo" init -q
printf 'one\n' >"$repo/a.txt"
git -C "$repo" add a.txt
git -C "$repo" -c user.email=t@example.com -c user.name=t commit -q -m base
printf 'two\n' >"$repo/a.txt"
printf 'three\n' >"$repo/b.txt"
cd "$repo" || exit 1
mkdir -p "$XDG_STATE_HOME/nvim"
printf '{"%s":{"closed":{},"shown":{"right_mid":true},"providers":{}}}' "$repo" >"$XDG_STATE_HOME/nvim/nv-layout.json"

probe=$(cat <<'LUA'
vim.o.columns, vim.o.lines = 200, 50
local out = {}
local function add(s) out[#out + 1] = s end
add('no_compat=' .. tostring(NVCompat == nil and vim.fn.has 'nvim-0.13' == 1))
add('vim_log=' .. tostring(type(vim.log.new) == 'function'))
local in_repo, branch = NVFS.git_branch(vim.fn.getcwd())
add('git_branch=' .. tostring(in_repo and type(branch) == 'string' and branch ~= ''))

-- vim.async: a sync callback, a later one, and awaiting another task.
local t = vim.async.run(function()
  local a = vim.async.await(1, function(cb) cb(1) end)
  local b = vim.async.await(1, vim.schedule)
  local child = vim.async.run(function()
    vim.async.await(1, vim.schedule)
    return 'child'
  end)
  return a, b, vim.async.await(child)
end)
local a, b, c = t:wait(2000)
add(('async=%s,%s,%s'):format(tostring(a), tostring(b), tostring(c)))

-- Event args carry the window.
local seen
vim.api.nvim_create_autocmd('WinClosed', { once = true, callback = function(ev) seen = ev.win end })
vim.cmd 'split'
local closing = vim.api.nvim_get_current_win()
vim.cmd 'close'
add('ev.win=' .. tostring(seen == closing))

-- nvim_win_resize with an anchor.
vim.cmd 'vsplit'
vim.api.nvim_win_resize(0, 40, -1, { anchor = 'right' })
add('resize=' .. vim.api.nvim_win_get_width(0))
vim.cmd 'only'

add('uri=' .. tostring(vim.uri.to_buf(vim.uri.from_fname(vim.fn.getcwd() .. '/a.txt')) > 0))

-- The unsaved-changes review (vim.async + the dialog): discard.
vim.cmd 'edit a.txt'
vim.wait(500)
vim.cmd 'edit b.txt'
vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'changed' })
local reviewed = vim.api.nvim_get_current_buf()
NVQuit.close_current()
local dialog = vim.wait(1000, function() return vim.bo.filetype == 'nvdialog' end)
vim.api.nvim_feedkeys('d', 'x', false)
vim.wait(800, function() return not vim.api.nvim_buf_is_valid(reviewed) or not vim.bo[reviewed].buflisted end)
add('review dialog=' .. tostring(dialog) .. ' discarded=' .. tostring(not vim.api.nvim_buf_is_valid(reviewed) or not vim.bo[reviewed].buflisted) .. ' file=' .. vim.fn.readfile('b.txt')[1] .. ' reviewing=' .. tostring(NVQuit.is_reviewing()))

-- The git panel data (vim.async + vim.system).
local data = require 'features.layout.data'
data.git = nil
data.refresh_git()
vim.wait(3000, function() return data.git ~= nil end)
add('git=' .. tostring(data.git and data.git.repo) .. ' files=' .. (data.git and #data.git.files or -1))

-- A file written straight to disk (no buffer, no autocmd) is seen by the
-- working tree watcher.
vim.wait(1000) -- let the watchers install
vim.fn.writefile({ 'outside' }, 'outside.txt')
add('watch=' .. tostring(vim.wait(3000, function()
  for _, f in ipairs(data.git.files) do
    if f.path == 'outside.txt' then
      return true
    end
  end
  return false
end)))

-- Native 0.13: pinned slot windows survive :only; file watchers reload.
vim.cmd 'edit a.txt'
vim.wait(500, function() return NVSlots.is_applied() end)
if not NVSlots.is_applied() then NVSlots.open() end
vim.api.nvim_set_current_win(NVSlots.content_win())
-- The same windows, not ones repair rebuilt after :only closed them.
local left, bottom = NVSlots.win 'left', NVSlots.win 'bottom'
pcall(vim.cmd, 'only')
vim.wait(200)
add('pinned=' .. tostring(left ~= nil and NVSlots.win 'left' == left and NVSlots.win 'bottom' == bottom))
local changed
vim.api.nvim_create_autocmd('FileChangedShellPost', { once = true, callback = function() changed = true end })
local f = io.open('a.txt', 'w'); f:write('outside\n'); f:close()
vim.wait(2000, function() return vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] == 'outside' end)
add('watch=' .. vim.api.nvim_buf_get_lines(0, 0, 1, false)[1] .. ' FileChangedShellPost=' .. tostring(changed))

-- External deletion: clean focused buffer closes and falls back to MRU buffer without E211;
-- modified buffer deleted on disk stays open and warns.
do
  local fa = vim.fn.getcwd() .. '/ext_keep.txt'
  local fb = vim.fn.getcwd() .. '/ext_gone.txt'
  local fc = vim.fn.getcwd() .. '/ext_dirty.txt'
  vim.fn.writefile({ 'keep' }, fa)
  vim.fn.writefile({ 'gone' }, fb)
  vim.fn.writefile({ 'dirty' }, fc)
  vim.cmd('edit ' .. vim.fn.fnameescape(fa))
  vim.cmd('edit ' .. vim.fn.fnameescape(fb))
  local gone_buf = vim.api.nvim_get_current_buf()
  local before_n = #NVNotify.store
  vim.uv.fs_unlink(fb)
  vim.cmd 'checktime'
  vim.wait(300, function()
    return not vim.api.nvim_buf_is_valid(gone_buf)
  end)
  local fell_back = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ':t') == 'ext_keep.txt'
  local no_e211 = true
  for i = before_n + 1, #NVNotify.store do
    if (NVNotify.store[i].msg or ''):find('E211', 1, true) then
      no_e211 = false
    end
  end
  add('ext_delete clean=' .. tostring(not vim.api.nvim_buf_is_valid(gone_buf) and fell_back and no_e211))

  vim.cmd('edit ' .. vim.fn.fnameescape(fc))
  local dirty_buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(dirty_buf, 0, 1, false, { 'unsaved edit' })
  local warn_before = #NVNotify.store
  vim.uv.fs_unlink(fc)
  vim.cmd 'checktime'
  vim.wait(250)
  vim.cmd 'checktime'
  vim.wait(250)
  local warned_once = (#NVNotify.store == warn_before + 1)
    and (NVNotify.store[#NVNotify.store].msg or ''):find('unsaved changes kept', 1, true) ~= nil
  add('ext_delete dirty=' .. tostring(vim.api.nvim_buf_is_valid(dirty_buf) and vim.bo[dirty_buf].modified and warned_once))
  pcall(vim.api.nvim_buf_delete, dirty_buf, { force = true })

  -- Hidden clean buffer deleted before opening the buffer picker is pruned
  -- immediately; a buffer deleted while previewed in an open picker refreshes
  -- cleanly without closing or breaking the picker; brand-new unsaved files stay.
  require('lazy').load { plugins = { 'snacks.nvim' } }
  vim.wait(300)
  local fh = vim.fn.getcwd() .. '/ext_hidden.txt'
  local fl = vim.fn.getcwd() .. '/ext_live.txt'
  local fn_new = vim.fn.getcwd() .. '/ext_brand_new.txt'
  vim.fn.writefile({ 'hidden' }, fh)
  vim.fn.writefile({ 'live' }, fl)

  local function picker_has(picker, target)
    for _, it in ipairs(picker and picker:items() or {}) do
      if it.buf == target then
        return true
      end
    end
    return false
  end

  vim.cmd('edit ' .. vim.fn.fnameescape(fh))
  local hidden_buf = vim.api.nvim_get_current_buf()
  vim.cmd('edit ' .. vim.fn.fnameescape(fa))
  vim.wait(100)
  vim.uv.fs_unlink(fh)
  NVSPickers.buffers()
  vim.wait(300)
  local p = Snacks.picker.get({ source = 'buffers' })[1]
  add('ext_delete picker_hidden=' .. tostring(p ~= nil and not p.closed and not vim.api.nvim_buf_is_valid(hidden_buf) and not picker_has(p, hidden_buf)))
  if p then p:close() end
  vim.wait(100)

  vim.cmd('edit ' .. vim.fn.fnameescape(fl))
  local live_buf = vim.api.nvim_get_current_buf()
  vim.cmd('edit ' .. vim.fn.fnameescape(fa))
  vim.wait(100)
  NVSPickers.buffers()
  vim.wait(300)
  p = Snacks.picker.get({ source = 'buffers' })[1]
  local had_live = p ~= nil and picker_has(p, live_buf)
  vim.uv.fs_unlink(fl)
  vim.cmd('checktime ' .. live_buf)
  vim.wait(400)
  p = Snacks.picker.get({ source = 'buffers' })[1]
  add('ext_delete picker_live=' .. tostring(had_live and p ~= nil and not p.closed and not vim.api.nvim_buf_is_valid(live_buf) and not picker_has(p, live_buf)))
  if p then p:close() end
  vim.wait(100)

  vim.cmd('edit ' .. vim.fn.fnameescape(fn_new))
  local new_buf = vim.api.nvim_get_current_buf()
  vim.cmd('edit ' .. vim.fn.fnameescape(fa))
  NVSPickers.buffers()
  vim.wait(300)
  p = Snacks.picker.get({ source = 'buffers' })[1]
  add('ext_delete new_file_kept=' .. tostring(p ~= nil and vim.api.nvim_buf_is_valid(new_buf) and picker_has(p, new_buf)))
  if p then p:close() end
  pcall(vim.api.nvim_buf_delete, new_buf, { force = true })
end

-- Task:wait(timeout) raises a clean timeout error rather than indexing nil.
local t_timeout = vim.async.run(function()
  vim.async.await(1, function(cb)
    vim.defer_fn(cb, 500)
  end)
end)
local ok_t, err_t = pcall(function()
  t_timeout:wait(20)
end)
add('timeout=' .. tostring(not ok_t and tostring(err_t):find('timeout', 1, true) ~= nil))

io.write('\n' .. table.concat(out, '\n') .. '\n')
LUA
)

got=$(timeout 90 nvim --headless "+lua $probe" +qa! 2>&1 </dev/null)
printf '%s\n' "$got"

fail=0
check() { grep -Fqx -- "$1" <<<"$got" || { printf 'FAIL: missing %s\n' "$1"; fail=1; }; }
check 'no_compat=true'
check 'vim_log=true'
check 'git_branch=true'
check 'async=1,nil,child'
check 'ev.win=true'
check 'resize=40'
check 'uri=true'
check 'review dialog=true discarded=true file=three reviewing=false'
check 'git=true files=2'
check 'watch=true'
check 'pinned=true'
check 'watch=outside FileChangedShellPost=true'
check 'ext_delete clean=true'
check 'ext_delete dirty=true'
check 'ext_delete picker_hidden=true'
check 'ext_delete picker_live=true'
check 'ext_delete new_file_kept=true'
check 'timeout=true'

[ "$fail" = 0 ] && echo 'compat: pass' || { echo 'compat: FAIL'; exit 1; }
