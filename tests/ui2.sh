#!/usr/bin/env bash
# ui2 setup: the message layer is configured on UIEnter, which a headless run
# never reaches on its own, so the other suites cannot see it fail (0.13
# removed config keys and the whole config stopped loading). Fire UIEnter and
# check the setup ran and routes messages where intended.
#
#   tests/ui2.sh            (uses the `nvim` on PATH; run with a nightly to
#                            check the next release)
set -uo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/nv-ui2.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
export XDG_CONFIG_HOME="$tmp/xdg"
export XDG_STATE_HOME="$tmp/state"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_STATE_HOME"
ln -sfn "$root" "$XDG_CONFIG_HOME/nvim"

probe=$(cat <<'LUA'
local out = {}
local function add(s) out[#out + 1] = s end
local ok, err = pcall(vim.api.nvim_exec_autocmds, 'UIEnter', {})
add('setup ok=' .. tostring(ok) .. (ok and '' or (' ' .. tostring(err):sub(1, 200))))
local ui2 = require 'vim._core.ui2'
local cfg = ui2.cfg.msg
-- The default target is `msg`; cmdheight 0 would draw `cmd` over the statusline.
add('default target=' .. tostring(cfg.targets.default))
add('emsg target=' .. tostring(cfg.targets.emsg))
local timeout = vim.o.messagesopt:match 'timeout:(%d+)'
add('timeout=' .. tostring(timeout))
add('cmdline pinned=' .. tostring(require('vim._core.ui2.cmdline').__nv_pinned == true))

-- Routine Vim editing notices (e.g. E21 modifiable off) are suppressed completely;
-- E486 (search miss) is downgraded to an INFO notification under title 'Search';
-- rpc_error is mirrored into NVNotify with source metadata.
require('features.ui.notify').install()
local before = #NVNotify.store
local ui2_msg = require 'vim._core.ui2.messages'
-- Note: if E21 were NOT filtered, orig_msg_show would error in headless mode (no cmd win).
local ok_e21 = pcall(ui2_msg.msg_show, 'emsg', { { 0, "E21: Cannot make changes, 'modifiable' is off", 0 } }, false, true, false, nil, nil)
add('routine emsg suppressed=' .. tostring(ok_e21 and #NVNotify.store == before))
pcall(ui2_msg.msg_show, 'emsg', { { 0, 'E486: Pattern not found: foo', 0 } }, false, true, false, nil, nil)
local search_entry = NVNotify.store[#NVNotify.store]
add('search miss info=' .. tostring(#NVNotify.store == before + 1 and search_entry and search_entry.level == vim.log.levels.INFO and search_entry.title == 'Search' and search_entry.msg == 'Pattern not found: foo'))
pcall(ui2_msg.msg_show, 'rpc_error', { { 0, 'RPC test failure', 0 } }, false, true, false, nil, nil)
local last = NVNotify.store[#NVNotify.store]
add('rpc_error captured=' .. tostring(#NVNotify.store == before + 2 and last and last.source == 'ui2.rpc_error' and last.title == 'RPC'))

-- No empty-pattern key in ui2 targets (would hijack string ID prefix routing).
add('no empty target key=' .. tostring(cfg.targets[''] == nil))

-- FileChangedShell must hand non-deleted reasons (conflict/changed/mode/time)
-- back to Neovim via v:fcs_choice = "ask" instead of silently swallowing them.
local fcs_file = vim.fn.tempname() .. '.txt'
vim.fn.writefile({ 'initial' }, fcs_file)
vim.cmd('edit ' .. vim.fn.fnameescape(fcs_file))
vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'local unsaved edit' })
local fcs_choice_seen
vim.api.nvim_create_autocmd('FileChangedShell', {
  once = true,
  callback = function()
    fcs_choice_seen = vim.v.fcs_choice
    -- Prevent headless checktime from blocking on interactive confirm prompt.
    vim.v.fcs_choice = ''
  end,
})
vim.fn.writefile({ 'external disk edit' }, fcs_file)
local now = os.time() + 5
vim.uv.fs_utime(fcs_file, now, now)
vim.cmd 'checktime'
add('fcs conflict asks=' .. tostring(fcs_choice_seen == 'ask'))
vim.fn.delete(fcs_file)

-- Confirm dialog helper pins dialog window with raised styling & border (not borderless at bottom).
add('dialog pin helper=' .. tostring(type(NVDialogPin) == 'function'))

io.write('\n' .. table.concat(out, '\n') .. '\n')
LUA
)

got=$(timeout 60 nvim --headless "+lua $probe" +qa! 2>&1 </dev/null)
printf '%s\n' "$got"

fail=0
check() { grep -Fqx -- "$1" <<<"$got" || { printf 'FAIL: missing %s\n' "$1"; fail=1; }; }
check 'setup ok=true'
check 'default target=msg'
check 'emsg target=msg'
check 'timeout=4000'
check 'cmdline pinned=true'
check 'routine emsg suppressed=true'
check 'search miss info=true'
check 'rpc_error captured=true'
check 'no empty target key=true'
check 'fcs conflict asks=true'
check 'dialog pin helper=true'

[ "$fail" = 0 ] && echo 'ui2: pass' || { echo 'ui2: FAIL'; exit 1; }
