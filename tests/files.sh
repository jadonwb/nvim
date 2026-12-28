#!/usr/bin/env bash
# Headless checks for Phase 2 file navigation: nvim-tree in left slot,
# Miller full-screen temporary tab (<C-h>/<C-l>, 20/30/50 split, staging),
# and shared NVPreview.
set -euo pipefail

tmp=$(mktemp -d /tmp/nv-files.XXXXXX)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/work/sub/deep" "$tmp/work/other"
printf 'hello world\n' >"$tmp/work/alpha.txt"
printf '# Heading\n\n| Col A | Col B |\n| ----- | ----- |\n| one   | two   |\n| three | four  |\n' >"$tmp/work/readme.md"
printf 'nested target\n' >"$tmp/work/sub/deep/needle.lua"
printf 'other file\n' >"$tmp/work/other/beta.txt"
printf '\x00\x01\x02binary' >"$tmp/work/blob.bin"
printf 'GT f=1008 p=26 n=0\n\x00GT f=1009 p=25 n=0\n' >"$tmp/work/serial.log"
printf '%%PDF-1.7\n1 0 obj\nstream\n\x00\n\x01endstream\n' >"$tmp/work/doc.pdf"

export XDG_STATE_HOME="$tmp/state"
cd "$tmp/work"

probe=$(cat <<'LUA'
vim.o.columns, vim.o.lines = 160, 45
local out = {}
local function add(s) out[#out + 1] = s end
local function wait(ms) vim.wait(ms or 300) end

vim.cmd 'edit alpha.txt'
wait(600)

-- 1. Left slot stays available without nvim-tree; layout is opt-in by default.
add('layout default off=' .. tostring(not NVSlots.is_applied()))
NVSlots.open()
wait(200)
local left_win = NVSlots.win 'left'
add('left slot empty=' .. tostring(left_win ~= nil and NVSlots.provider_of 'left' == 'empty'))
NVSlots.close()
wait(100)

-- 2. Shared preview renderer (directory, binary)
local pbuf = vim.api.nvim_create_buf(false, true)
local pwin = vim.api.nvim_get_current_win()
NVPreview.render_into(pbuf, pwin, vim.fn.getcwd() .. '/sub')
local dir_text = table.concat(vim.api.nvim_buf_get_lines(pbuf, 0, -1, false), '\n')
add('preview dir=' .. tostring(dir_text:find('deep', 1, true) ~= nil))
NVPreview.render_into(pbuf, pwin, vim.fn.getcwd() .. '/blob.bin')
local bin_text = table.concat(vim.api.nvim_buf_get_lines(pbuf, 0, -1, false), '\n')
add('preview bin=' .. tostring(bin_text:find('BIN file', 1, true) ~= nil))
local ok_pdf = pcall(NVPreview.render_into, pbuf, pwin, vim.fn.getcwd() .. '/doc.pdf')
local pdf_text = table.concat(vim.api.nvim_buf_get_lines(pbuf, 0, -1, false), '\n')
add('preview pdf safe=' .. tostring(ok_pdf and pdf_text:find('PDF', 1, true) ~= nil))
add('external detect=' .. tostring(NVFS.is_external_file(vim.fn.getcwd() .. '/doc.pdf') and NVFS.is_external_file(vim.fn.getcwd() .. '/blob.bin') and not NVFS.is_external_file(vim.fn.getcwd() .. '/alpha.txt') and not NVFS.is_external_file(vim.fn.getcwd() .. '/serial.log')))
NVPreview.render_into(pbuf, pwin, vim.fn.getcwd() .. '/serial.log')
local log_text = table.concat(vim.api.nvim_buf_get_lines(pbuf, 0, -1, false), '\n')
add('preview serial log text=' .. tostring(log_text:find('GT f=1008', 1, true) ~= nil))
-- Markdown preview renders on first pass (non-interactive) and clears extmarks when switching to a non-markdown file
vim.cmd 'vsplit'
local md_win = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_buf(md_win, pbuf)
NVPreview.render_into(pbuf, md_win, vim.fn.getcwd() .. '/readme.md')
wait(200)
local rm_ok, rm_ui = pcall(require, 'render-markdown.core.ui')
local rm_marks_md = rm_ok and #vim.api.nvim_buf_get_extmarks(pbuf, rm_ui.ns, 0, -1, {}) or -1
local rm_state_ok, rm_state = pcall(require, 'render-markdown.state')
local rm_interactive = rm_state_ok and rm_state.get(pbuf).pipe_table.interactive
add('preview md renders=' .. tostring(not rm_ok or rm_marks_md > 0))
add('preview md non-interactive=' .. tostring(not rm_state_ok or rm_interactive == false))
NVPreview.render_into(pbuf, md_win, vim.fn.getcwd() .. '/alpha.txt')
wait(100)
local rm_marks_after = rm_ok and #vim.api.nvim_buf_get_extmarks(pbuf, rm_ui.ns, 0, -1, {}) or 0
add('preview md cleared=' .. tostring(rm_marks_after == 0))
pcall(vim.api.nvim_win_close, md_win, true)
pcall(vim.api.nvim_buf_delete, pbuf, { force = true })

-- 3. Miller temporary tab: open, registered in NVTabs, 3 splits, <C-l> on file is no-op, <C-l> on dir enters, staging copy, <C-h> returns
NVMiller.open(vim.fn.getcwd())
wait(500)
add('miller open=' .. tostring(NVMiller.is_open() and NVTabs.is_temporary()))
local tab_wins = vim.api.nvim_tabpage_list_wins(0)
add('miller splits=' .. tostring(#tab_wins == 3))
local center_buf = vim.api.nvim_get_current_buf()
add('miller ft=' .. vim.bo[center_buf].filetype)
add('miller winbar=' .. tostring(vim.o.showtabline == 2 and NVMiller.top_bar():find('work', 1, true) ~= nil and vim.wo[vim.api.nvim_get_current_win()].winbar == ''))

-- <C-s> must not open a 4th split
vim.api.nvim_feedkeys(vim.keycode '<C-s>', 'x', false)
wait(200)
add('miller ctrl_s no split=' .. tostring(#vim.api.nvim_tabpage_list_wins(0) == 3))

local canola = require 'canola'
local dir0 = canola.get_current_dir(center_buf)
for i = 1, vim.api.nvim_buf_line_count(center_buf) do
  local e = canola.get_entry_on_line(center_buf, i)
  if e and e.name == 'alpha.txt' then
    vim.api.nvim_win_set_cursor(0, { i, 0 })
    break
  end
end
vim.api.nvim_feedkeys(vim.keycode '<C-l>', 'x', false)
wait(300)
add('miller file ctrl_l noop=' .. tostring(canola.get_current_dir(vim.api.nvim_get_current_buf()) == dir0))

vim.api.nvim_feedkeys('gy', 'x', false)
wait(100)
for i = 1, vim.api.nvim_buf_line_count(center_buf) do
  local e = canola.get_entry_on_line(center_buf, i)
  if e and e.name == 'sub' then
    vim.api.nvim_win_set_cursor(0, { i, 0 })
    break
  end
end
vim.api.nvim_feedkeys(vim.keycode '<C-l>', 'x', false)
wait(500)
local dir_sub = canola.get_current_dir(vim.api.nvim_get_current_buf()) or ''
add('miller enter dir=' .. tostring(dir_sub:match '/sub/?$' ~= nil))

vim.api.nvim_feedkeys('gp', 'x', false)
wait(400)
add('miller stage copy=' .. tostring(vim.uv.fs_stat(vim.fn.getcwd() .. '/sub/alpha.txt') ~= nil))

vim.api.nvim_feedkeys(vim.keycode '<C-h>', 'x', false)
wait(500)
local dir_back = canola.get_current_dir(vim.api.nvim_get_current_buf()) or ''
add('miller parent=' .. tostring(dir_back == dir0))

-- Miller virtual tabs (gt creates 2nd tab, marks are isolated per tab, g1/g2 switch, gT closes)
vim.api.nvim_feedkeys('gu', 'x', false)
wait(100)
vim.api.nvim_feedkeys(' ', 'x', false)
wait(100)
local ns = vim.api.nvim_get_namespaces().nvmiller_stage
local marks_tab1 = #vim.api.nvim_buf_get_extmarks(vim.api.nvim_get_current_buf(), ns, 0, -1, {})
vim.api.nvim_feedkeys('gt', 'x', false)
wait(300)
local marks_tab2 = #vim.api.nvim_buf_get_extmarks(vim.api.nvim_get_current_buf(), ns, 0, -1, {})
vim.api.nvim_feedkeys('g1', 'x', false)
wait(200)
local marks_back = #vim.api.nvim_buf_get_extmarks(vim.api.nvim_get_current_buf(), ns, 0, -1, {})
-- <Esc> clears yellow selection marks without closing Miller
vim.api.nvim_feedkeys(vim.keycode '<Esc>', 'x', false)
wait(100)
local marks_after_esc = #vim.api.nvim_buf_get_extmarks(vim.api.nvim_get_current_buf(), ns, 0, -1, {})
add('miller tabs2=' .. tostring(NVMiller.tab_count() == 2))
add('miller tab marks isolated=' .. tostring(marks_tab1 > 0 and marks_tab2 == 0 and marks_back == marks_tab1))
add('miller esc clears marks=' .. tostring(marks_after_esc == 0 and NVMiller.is_open()))
add('miller meta=' .. tostring(NVMiller.entry_meta_statusline():find(':', 1, true) ~= nil))
vim.api.nvim_feedkeys('gT', 'x', false)
wait(300)
add('miller tabs1=' .. tostring(NVMiller.tab_count() == 1))

-- Deleting a non-empty directory (`other/`) via dd + save actually removes it from disk
local cur_buf = vim.api.nvim_get_current_buf()
for i = 1, vim.api.nvim_buf_line_count(cur_buf) do
  local e = canola.get_entry_on_line(cur_buf, i)
  if e and e.name == 'other' then
    vim.api.nvim_win_set_cursor(0, { i, 0 })
    break
  end
end
vim.api.nvim_feedkeys('dd', 'x', false)
wait(100)
local del_done = false
canola.save({ confirm = false }, function()
  del_done = true
end)
vim.wait(2000, function() return del_done end)
add('miller delete nonempty dir=' .. tostring(vim.uv.fs_stat(vim.fn.getcwd() .. '/other') == nil))

-- <A-e> toggles closed and back open (preserves dir); <M-w> (reset close) resets so next <A-e> opens at active content file's dir
NVMiller.toggle()
wait(200)
add('miller closed=' .. tostring(not NVMiller.is_open() and not NVTabs.is_temporary()))
NVMiller.toggle()
wait(400)
add('miller reopened=' .. tostring(NVMiller.is_open()))
NVClose.consume()
wait(200)
vim.cmd('edit ' .. vim.fn.getcwd() .. '/sub/deep/needle.lua')
wait(200)
NVMiller.toggle()
wait(400)
local after_reset_dir = canola.get_current_dir(vim.api.nvim_get_current_buf()) or ''
add('miller close resets to content dir=' .. tostring(after_reset_dir:match '/sub/deep/?$' ~= nil))
-- Extra Miller & Dialogs regressions:
-- `..` cannot be marked; history H/L works; path completion works; shortcut aliases work; sudo rejects `/`.
NVMiller.open(vim.fn.getcwd() .. '/sub')
wait(400)
-- Navigate into deep, then H (back) and L (forward)
vim.cmd('normal! gg')
NVMiller.open(vim.fn.getcwd() .. '/sub/deep')
wait(400)
local at_deep = canola.get_current_dir(vim.api.nvim_get_current_buf()) or ''
vim.api.nvim_feedkeys('H', 'x', false)
wait(400)
local after_back = canola.get_current_dir(vim.api.nvim_get_current_buf()) or ''
vim.api.nvim_feedkeys('L', 'x', false)
wait(400)
local after_fwd = canola.get_current_dir(vim.api.nvim_get_current_buf()) or ''
add('miller history=' .. tostring(at_deep:match '/sub/deep/?$' ~= nil and after_back:match '/sub/?$' ~= nil and after_fwd:match '/sub/deep/?$' ~= nil))

-- Path completion for NVDialogs.input
local _, matches = NVDialogs.complete_input('dir', 's', 1, vim.fn.getcwd())
add('dialog completion=' .. tostring(vim.tbl_contains(matches, 'sub/')))

-- Shortcut alias test in NVDialogs.select (both `y` and `a` map to `Apply`)
local alias_choice
NVDialogs.select({
  title = 'Alias test',
  options = { 'Apply', 'Cancel' },
  shortcuts = { y = 'Apply', a = 'Apply', n = 'Cancel', c = 'Cancel' },
}, function(c) alias_choice = c end)
vim.api.nvim_feedkeys('a', 'x', false)
wait(150)
add('dialog alias=' .. tostring(alias_choice == 'Apply'))

-- Preview handles broken symlinks cleanly
vim.uv.fs_symlink('/nonexistent/nv-broken-target', vim.fn.getcwd() .. '/broken_link')
local bbuf = vim.api.nvim_create_buf(false, true)
NVPreview.render_into(bbuf, vim.api.nvim_get_current_win(), vim.fn.getcwd() .. '/broken_link')
local broken_text = table.concat(vim.api.nvim_buf_get_lines(bbuf, 0, -1, false), '\n')
add('preview broken link=' .. tostring(broken_text:find('Broken symlink', 1, true) ~= nil))

-- Sudo helper refuses destructive ops on `/`
local sudo = require 'features.files.sudo'
local sudo_refused = false
sudo.remove({ '/' }, function(ok, res)
  sudo_refused = (not ok) and (res.stderr or ''):find('Refusing', 1, true) ~= nil
end)
wait(100)
add('sudo refuses root=' .. tostring(sudo_refused))

NVMiller.close(nil, { reset = true })
wait(200)

pcall(vim.cmd, 'silent! messages clear')
io.write('\n' .. table.concat(out, '\n') .. '\n')
LUA
)

got=$(nvim --headless "+lua $probe" +qa! 2>&1)
printf '%s\n' "$got"

fail=0
check() { if ! grep -qx -- "$1" <<<"$got"; then printf 'FAIL: missing %s\n' "$1"; fail=1; fi; }
check 'layout default off=true'
check 'left slot empty=true'
check 'preview dir=true'
check 'preview bin=true'
check 'preview pdf safe=true'
check 'external detect=true'
check 'preview serial log text=true'
check 'preview md renders=true'
check 'preview md non-interactive=true'
check 'preview md cleared=true'
check 'miller open=true'
check 'miller splits=true'
check 'miller ft=canola'
check 'miller winbar=true'
check 'miller ctrl_s no split=true'
check 'miller file ctrl_l noop=true'
check 'miller enter dir=true'
check 'miller stage copy=true'
check 'miller parent=true'
check 'miller tabs2=true'
check 'miller tab marks isolated=true'
check 'miller esc clears marks=true'
check 'miller meta=true'
check 'miller tabs1=true'
check 'miller delete nonempty dir=true'
check 'miller closed=true'
check 'miller reopened=true'
check 'miller close resets to content dir=true'
check 'miller history=true'
check 'dialog completion=true'
check 'dialog alias=true'
check 'preview broken link=true'
check 'sudo refuses root=true'

[ "$fail" = 0 ] && echo 'files: pass' || { echo 'files: FAIL'; exit 1; }
