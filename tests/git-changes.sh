#!/usr/bin/env bash
# Regression test for live git changes updates and changes <-> diffview coordination:
# - Live fs watcher discovers a newly created subdirectory (`mkdir sub && touch sub/x.txt`).
# - Background tab's Changes panel updates when NVPanelData fires while on another tab.
# - Staged vs unstaged rows carry structured payloads and M.diff selects `--cached` for staged.
# - Opening Diffview from Changes panel preserves editor chrome and restores origin tab on close.
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/nv-git.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT

export XDG_CONFIG_HOME="$tmp/xdg"
export XDG_STATE_HOME="$tmp/state"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$tmp/repo"
ln -sfn "$root" "$XDG_CONFIG_HOME/nvim"

repo="$tmp/repo"
git -C "$repo" init -q
git -C "$repo" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m base
printf 'one\n' >"$repo/a.txt"
git -C "$repo" add a.txt
git -C "$repo" -c user.email=t@example.com -c user.name=t commit -qm add-a
cd "$repo"

probe=$(cat <<'LUA'
vim.o.columns, vim.o.lines = 180, 45
local out = {}
local function add(s) out[#out + 1] = s end
local data = require 'features.layout.data'
local providers = require 'features.layout.providers'

vim.cmd 'edit a.txt'
NVSlots.open()
vim.wait(400)

-- 1. Live watcher detects newly created directory + file inside it
vim.fn.mkdir(vim.fn.getcwd() .. '/newdir', 'p')
vim.wait(250)
vim.fn.writefile({ 'hello' }, vim.fn.getcwd() .. '/newdir/nested.txt')
local saw_newdir = vim.wait(2000, function()
  for _, f in ipairs(data.git.files or {}) do
    if f.path:find('newdir', 1, true) then
      return true
    end
  end
  return false
end)
add('watch newdir=' .. tostring(saw_newdir))

-- 2. Staged vs unstaged structured payloads + repo root stored
vim.fn.writefile({ 'one', 'two' }, vim.fn.getcwd() .. '/a.txt')
vim.system({ 'git', 'add', 'a.txt' }):wait()
data.refresh_git()
vim.wait(1000, function()
  for _, f in ipairs(data.git.files or {}) do
    if f.path == 'a.txt' and f.staged then
      return true
    end
  end
  return false
end)
add('root cached=' .. tostring(data.git.root ~= nil and data.git.root ~= ''))

local cwin = NVSlots.win 'right_top'
local cbuf = cwin and vim.api.nvim_win_get_buf(cwin) or nil
local staged_row
for _, payload in pairs(cbuf and vim.b[cbuf].nv_rows or {}) do
  if type(payload) == 'table' and payload.path == 'a.txt' and payload.group == 'staged' then
    staged_row = payload
  end
end
add('staged payload=' .. tostring(staged_row ~= nil and staged_row.group == 'staged'))

-- 3. Background tab's Changes panel updates while user is on another tab
local work_tab = vim.api.nvim_get_current_tabpage()
vim.cmd 'tabnew'
vim.fn.writefile({ 'extra' }, vim.fn.getcwd() .. '/b.txt')
data.refresh_git()
vim.wait(1000, function()
  if not (cbuf and vim.api.nvim_buf_is_valid(cbuf)) then
    return false
  end
  for _, payload in pairs(vim.b[cbuf].nv_rows or {}) do
    if type(payload) == 'table' and payload.path == 'b.txt' then
      return true
    end
  end
  return false
end)
local bg_has_b = false
for _, payload in pairs(cbuf and vim.b[cbuf].nv_rows or {}) do
  if type(payload) == 'table' and payload.path == 'b.txt' then
    bg_has_b = true
  end
end
add('bg tab updated=' .. tostring(bg_has_b))
vim.cmd 'tabclose'
vim.api.nvim_set_current_tabpage(work_tab)

-- 4. Opening Diffview from Changes panel uses --cached for staged rows and
--    restores origin tab on close with clean editor chrome.
vim.api.nvim_set_current_win(cwin)
providers.diff(staged_row)
vim.wait(800)
local in_dv = NVDiffview.is_diffview_tab(vim.api.nvim_get_current_tabpage())
local dv_has_nums = false
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
  if vim.api.nvim_win_get_config(w).relative == '' and vim.wo[w].diff and vim.wo[w].number then
    dv_has_nums = true
  end
end
add('dv opened=' .. tostring(in_dv))
add('dv editor chrome=' .. tostring(dv_has_nums))
-- Layout must refuse to open inside Diffview tab
NVSlots.open()
add('no layout in dv=' .. tostring(not NVSlots.is_applied()))
NVDiffview.close()
vim.wait(400)
add('dv returned origin=' .. tostring(vim.api.nvim_get_current_tabpage() == work_tab))

io.write('\n' .. table.concat(out, '\n') .. '\n')
LUA
)

got=$(timeout 60 nvim --headless "+lua $probe" +qa! 2>&1 </dev/null)
printf '%s\n' "$got"

fail=0
check() { grep -Fqx -- "$1" <<<"$got" || { printf 'FAIL: missing %s\n' "$1"; fail=1; }; }
check 'watch newdir=true'
check 'root cached=true'
check 'staged payload=true'
check 'bg tab updated=true'
check 'dv opened=true'
check 'dv editor chrome=true'
check 'no layout in dv=true'
check 'dv returned origin=true'

[ "$fail" = 0 ] && echo 'git-changes: pass' || { echo 'git-changes: FAIL'; exit 1; }
