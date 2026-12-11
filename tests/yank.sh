#!/usr/bin/env bash
# Regression checks for the <M-y> yank menu and file:line reference keymaps.
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/nv-yank.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT

export XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
export XDG_CONFIG_HOME="$tmp/xdg"
export XDG_STATE_HOME="$tmp/state"
export HOME="$tmp/home"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_STATE_HOME" "$HOME/outside" "$tmp/work/sub" "$tmp/elsewhere"
ln -sfn "$root" "$XDG_CONFIG_HOME/nvim"

printf 'one\ntwo\nthree\nfour\nfive\n' >"$tmp/work/sub/foo.lua"
printf 'alpha\nbeta\ngamma\n' >"$HOME/outside/bar.lua"
printf 'x\ny\nz\n' >"$tmp/elsewhere/baz.lua"

cd "$tmp/work"

probe=$(cat <<'LUA'
-- Isolate clipboard from the host desktop so tests never touch the real clipboard.
local clip = { ['+'] = { '' }, ['*'] = { '' } }
vim.g.clipboard = {
  name = 'test-memory',
  copy = {
    ['+'] = function(lines) clip['+'] = lines end,
    ['*'] = function(lines) clip['*'] = lines end,
  },
  paste = {
    ['+'] = function() return clip['+'], 'c' end,
    ['*'] = function() return clip['*'], 'c' end,
  },
}

local out = {}
local function add(s) out[#out + 1] = s end
local function feed(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), 'mtx', false)
end

local work = vim.fs.normalize(vim.fn.getcwd())
local home = vim.fs.normalize(vim.env.HOME)
local elsewhere = vim.fs.normalize(vim.fn.fnamemodify(work .. '/../elsewhere/baz.lua', ':p'))

vim.api.nvim_exec_autocmds('User', { pattern = 'VeryLazy', modeline = false })
vim.wait(1500, function()
  return vim.fn.maparg('<M-y>l', 'n') ~= '' and vim.fn.maparg('<M-y>l', 'x') ~= ''
end)

vim.cmd 'edit sub/foo.lua'
vim.wait(200)

-- 1. Normal mode <M-y>l (relative file:line)
vim.api.nvim_win_set_cursor(0, { 3, 0 })
feed '<M-y>l'
add('rel_n_plus=' .. tostring(vim.fn.getreg '+' == 'sub/foo.lua:3'))
add('rel_n_unnamed=' .. tostring(vim.fn.getreg '"' == 'sub/foo.lua:3'))

-- 2. Visual mode <M-y>l downward range
vim.api.nvim_win_set_cursor(0, { 2, 0 })
feed 'V2j<M-y>l'
add('rel_v_down=' .. tostring(vim.fn.getreg '+' == 'sub/foo.lua:2-4'))
add('rel_v_down_mode=' .. vim.fn.mode())

-- 3. Visual mode <M-y>l upward range (ordered low-high)
vim.api.nvim_win_set_cursor(0, { 4, 0 })
feed 'V2k<M-y>l'
add('rel_v_up=' .. tostring(vim.fn.getreg '+' == 'sub/foo.lua:2-4'))

-- 4. Visual mode <M-y>l single line collapses to :line
vim.api.nvim_win_set_cursor(0, { 3, 0 })
feed 'V<M-y>l'
add('rel_v_single=' .. tostring(vim.fn.getreg '+' == 'sub/foo.lua:3'))

-- 5. Normal & visual <M-y>L (absolute file:line / file:a-b)
vim.api.nvim_win_set_cursor(0, { 3, 0 })
feed '<M-y>L'
add('abs_n=' .. tostring(vim.fn.getreg '+' == work .. '/sub/foo.lua:3'))

vim.api.nvim_win_set_cursor(0, { 2, 0 })
feed 'V2j<M-y>L'
add('abs_v=' .. tostring(vim.fn.getreg '+' == work .. '/sub/foo.lua:2-4'))

-- 6. <M-y> path keymaps
feed '<M-y>f'
add('path_f=' .. tostring(vim.fn.getreg '+' == 'sub/foo.lua'))
feed '<M-y>F'
add('path_F=' .. tostring(vim.fn.getreg '+' == work .. '/sub/foo.lua'))
feed '<M-y>n'
add('path_n=' .. tostring(vim.fn.getreg '+' == 'foo.lua'))
feed '<M-y>N'
add('path_N=' .. tostring(vim.fn.getreg '+' == 'foo'))
feed '<M-y>d'
add('path_d=' .. tostring(vim.fn.getreg '+' == work))

-- 7. File outside cwd under $HOME uses ~ for relative, full path for absolute
vim.cmd('edit ' .. vim.fn.fnameescape(home .. '/outside/bar.lua'))
vim.api.nvim_win_set_cursor(0, { 2, 0 })
feed '<M-y>l'
add('outside_home_rel=' .. tostring(vim.fn.getreg '+' == '~/outside/bar.lua:2'))
feed '<M-y>L'
add('outside_home_abs=' .. tostring(vim.fn.getreg '+' == home .. '/outside/bar.lua:2'))

-- 8. File outside cwd and outside $HOME keeps full path
vim.cmd('edit ' .. vim.fn.fnameescape(elsewhere))
vim.api.nvim_win_set_cursor(0, { 2, 0 })
feed '<M-y>l'
add('outside_elsewhere_rel=' .. tostring(vim.fn.getreg '+' == elsewhere .. ':2'))

-- 9. Unnamed buffer warns, preserves register, exits visual mode
local warnings = {}
local orig_notify = vim.notify
vim.notify = function(msg, level, opts)
  if level == vim.log.levels.WARN then
    warnings[#warnings + 1] = tostring(msg)
  end
  return orig_notify(msg, level, opts)
end
vim.cmd 'enew'
vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'a', 'b' })
vim.fn.setreg('+', 'keep-me')
feed '<M-y>l'
add('unnamed_n_keep=' .. tostring(vim.fn.getreg '+' == 'keep-me'))
feed 'Vj<M-y>l'
add('unnamed_v_keep=' .. tostring(vim.fn.getreg '+' == 'keep-me'))
add('unnamed_v_mode=' .. vim.fn.mode())
add('unnamed_warned=' .. tostring(#warnings >= 2))
vim.notify = orig_notify

-- 10. which-key registers <M-y> group as "yank" in both n and x modes
require('lazy').load { plugins = { 'which-key.nvim' } }
vim.api.nvim_exec_autocmds('VimEnter', {})
vim.wait(1000, function()
  return require('which-key.config').loaded
end)
local wk_buf = require 'which-key.buf'
local mn = wk_buf.get { mode = 'n' }
local mx = wk_buf.get { mode = 'x' }
local nn = mn and mn.tree:find { '<M-y>' }
local nx = mx and mx.tree:find { '<M-y>' }
add('wk_n=' .. (nn and nn.desc or '') .. ':' .. tostring(nn and nn:count() or 0))
add('wk_x=' .. (nx and nx.desc or '') .. ':' .. tostring(nx and nx:count() or 0))
add('wk_issues=' .. tostring(#require('which-key.config').issues))

io.write('\n' .. table.concat(out, '\n') .. '\n')
LUA
)

got=$(nvim --headless "+lua $probe" +qa! 2>&1)
printf '%s\n' "$got"

fail=0
check() {
  if ! grep -qx -- "$1" <<<"$got"; then
    printf 'FAIL: missing %s\n' "$1"
    fail=1
  fi
}

check 'rel_n_plus=true'
check 'rel_n_unnamed=true'
check 'rel_v_down=true'
check 'rel_v_down_mode=n'
check 'rel_v_up=true'
check 'rel_v_single=true'
check 'abs_n=true'
check 'abs_v=true'
check 'path_f=true'
check 'path_F=true'
check 'path_n=true'
check 'path_N=true'
check 'path_d=true'
check 'outside_home_rel=true'
check 'outside_home_abs=true'
check 'outside_elsewhere_rel=true'
check 'unnamed_n_keep=true'
check 'unnamed_v_keep=true'
check 'unnamed_v_mode=n'
check 'unnamed_warned=true'
check 'wk_n=yank:7'
check 'wk_x=yank:2'
check 'wk_issues=0'

[ "$fail" = 0 ] && echo 'yank: pass' || { echo 'yank: FAIL'; exit 1; }
