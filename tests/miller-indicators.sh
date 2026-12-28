#!/usr/bin/env bash
# Regression test for Miller indicators: selection/staging uses a left
# sign-column block (█) while git changes use distinct EOL letters (M/A/D/…);
# no legacy ● circles collide between the two.
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/nv-miller-ind.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT

export XDG_CONFIG_HOME="$tmp/xdg"
export XDG_STATE_HOME="$tmp/state"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$tmp/repo/sub"
ln -sfn "$root" "$XDG_CONFIG_HOME/nvim"

repo="$tmp/repo"
git -C "$repo" init -q
git -C "$repo" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m base
printf 'one\n' >"$repo/modified.txt"
printf 'tracked\n' >"$repo/sub/tracked.txt"
git -C "$repo" add modified.txt sub/tracked.txt
git -C "$repo" -c user.email=t@example.com -c user.name=t commit -qm files
printf 'two\n' >"$repo/modified.txt"
printf 'changed\n' >"$repo/sub/tracked.txt"
printf 'new\n' >"$repo/untracked.txt"
printf 'hidden\n' >"$repo/.dotfile"
cd "$repo"

probe=$(cat <<'LUA'
vim.o.columns, vim.o.lines = 160, 45
local out = {}
local function add(s) out[#out + 1] = s end

NVMiller.open(vim.fn.getcwd())
vim.wait(500)
local canola = require 'canola'
local center_buf = vim.api.nvim_get_current_buf()
local center_win = vim.api.nvim_get_current_win()
add('signcolumn=' .. tostring(vim.wo[center_win].signcolumn))

local gns = vim.api.nvim_get_namespaces().nvmiller_git
local sns = vim.api.nvim_get_namespaces().nvmiller_stage
local function git_marks()
  return vim.api.nvim_buf_get_extmarks(center_buf, gns, 0, -1, { details = true })
end
vim.wait(2500, function()
  return #git_marks() >= 3
end)

local function entry_line(name)
  for i = 1, vim.api.nvim_buf_line_count(center_buf) do
    local e = canola.get_entry_on_line(center_buf, i)
    if e and e.name == name then
      return i
    end
  end
end

local saw_git_circle = false
local git_by_name = {}
for _, m in ipairs(git_marks()) do
  local d = m[4]
  local text = ''
  for _, chunk in ipairs(d.virt_text or {}) do
    text = text .. chunk[1]
  end
  if text:find('●', 1, true) then
    saw_git_circle = true
  end
  local e = canola.get_entry_on_line(center_buf, m[2] + 1)
  if e then
    git_by_name[e.name] = text
  end
end
add('git no circle=' .. tostring(not saw_git_circle))
add('git modified=' .. tostring(git_by_name['modified.txt'] == ' M'))
add('git untracked=' .. tostring(git_by_name['untracked.txt'] == ' ?'))
add('git dir=' .. tostring(git_by_name['sub'] == ' M'))

local mline = assert(entry_line('modified.txt'))
vim.api.nvim_win_set_cursor(center_win, { mline, 0 })
vim.api.nvim_feedkeys(' ', 'x', false)
vim.wait(150)

local mark_sign = false
local stage_circle = false
for _, m in ipairs(vim.api.nvim_buf_get_extmarks(center_buf, sns, 0, -1, { details = true })) do
  local d = m[4]
  if m[2] == mline - 1 and vim.startswith(d.sign_text or '', '█') and d.sign_hl_group == 'NvYellow' then
    mark_sign = true
  end
  for _, chunk in ipairs(d.virt_text or {}) do
    if chunk[1]:find('●', 1, true) then
      stage_circle = true
    end
  end
end
add('mark block sign=' .. tostring(mark_sign))
add('stage no circle=' .. tostring(not stage_circle))

-- Pressing <Space> again on the same entry clears its mark.
vim.api.nvim_win_set_cursor(center_win, { mline, 0 })
vim.api.nvim_feedkeys(' ', 'x', false)
vim.wait(150)
local marks_after_untoggle = #vim.api.nvim_buf_get_extmarks(center_buf, sns, 0, -1, {})
add('space untoggles=' .. tostring(marks_after_untoggle == 0))
vim.api.nvim_win_set_cursor(center_win, { mline, 0 })
vim.api.nvim_feedkeys(' ', 'x', false)
vim.wait(150)

vim.api.nvim_feedkeys('gy', 'x', false)
vim.wait(150)
local copy_sign = false
for _, m in ipairs(vim.api.nvim_buf_get_extmarks(center_buf, sns, 0, -1, { details = true })) do
  local d = m[4]
  if m[2] == mline - 1 and vim.startswith(d.sign_text or '', '█') and d.sign_hl_group == 'NvGreen' then
    copy_sign = true
  end
end
add('stage copy green sign=' .. tostring(copy_sign))
local sl = NVMiller.left_statusline()
add('statusline block=' .. tostring(sl:find('█', 1, true) ~= nil and sl:find('●', 1, true) == nil))

-- <C-a> also toggles all entries back off.
vim.api.nvim_feedkeys('gu', 'x', false)
vim.wait(100)
vim.api.nvim_feedkeys(vim.keycode '<C-a>', 'x', false)
vim.wait(150)
local all_marked = #vim.api.nvim_buf_get_extmarks(center_buf, sns, 0, -1, {})
vim.api.nvim_feedkeys(vim.keycode '<C-a>', 'x', false)
vim.wait(150)
local none_marked = #vim.api.nvim_buf_get_extmarks(center_buf, sns, 0, -1, {})
add('ctrl-a toggles all=' .. tostring(all_marked > 0 and none_marked == 0))

local function entry_names()
  local names = {}
  for i = 1, vim.api.nvim_buf_line_count(center_buf) do
    local e = canola.get_entry_on_line(center_buf, i)
    if e then
      names[#names + 1] = e.name
    end
  end
  return names
end
local function has(names, wanted)
  for _, name in ipairs(names) do
    if name == wanted then
      return true
    end
  end
  return false
end

local regular_names = entry_names()
add('regular no parent=' .. tostring(not has(regular_names, '..')))
add('regular dot hidden=' .. tostring(not has(regular_names, '.dotfile')))
vim.api.nvim_feedkeys('g.', 'x', false)
vim.wait(500)
local hidden_names = entry_names()
add('hidden shows dotfile=' .. tostring(has(hidden_names, '.dotfile')))
add('hidden no parent=' .. tostring(not has(hidden_names, '..')))
vim.api.nvim_feedkeys('g.', 'x', false)
vim.wait(300)

io.write('\n' .. table.concat(out, '\n') .. '\n')
LUA
)

got=$(timeout 60 nvim --headless "+lua $probe" +qa! 2>&1 </dev/null)
printf '%s\n' "$got"

fail=0
check() { grep -Fqx -- "$1" <<<"$got" || { printf 'FAIL: missing %s\n' "$1"; fail=1; }; }
check 'signcolumn=yes:1'
check 'git no circle=true'
check 'git modified=true'
check 'git untracked=true'
check 'git dir=true'
check 'mark block sign=true'
check 'stage no circle=true'
check 'space untoggles=true'
check 'stage copy green sign=true'
check 'statusline block=true'
check 'ctrl-a toggles all=true'
check 'regular no parent=true'
check 'regular dot hidden=true'
check 'hidden shows dotfile=true'
check 'hidden no parent=true'

[ "$fail" = 0 ] && echo 'miller-indicators: pass' || { echo 'miller-indicators: FAIL'; exit 1; }
