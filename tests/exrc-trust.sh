#!/usr/bin/env bash
# Regression test for untrusted exrc / local-spec view & `:trust`:
# - Choosing (v)iew on startup collapses the empty startup split instead of
#   leaving the file split alongside the dashboard or an unnamed buffer.
# - Normal editor options (number, signcolumn, cursorline, laststatus=3) stay intact.
# - `.lazy.lua` is handled like `.nvim.lua`; lazy's cold-cache double load must
#   prompt only once.
# - Running `:trust` persists trust AND applies the file in the same session;
#   a restart loads it silently.
set -euo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/nv-exrc.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT

fail=0
check() { grep -Fqx -- "$1" <<<"$got" || { printf 'FAIL: missing %s\n' "$1"; fail=1; }; }

# ── 1. .nvim.lua: view -> trust -> in-session source -> trusted restart ──────
mkdir -p "$tmp/xdg" "$tmp/state" "$tmp/proj"
ln -sfn "$root" "$tmp/xdg/nvim"
printf 'vim.g.nv_exrc_loaded = "yes"\n' >"$tmp/proj/.nvim.lua"

probe=$(cat <<'LUA'
local orig_confirm = vim.fn.confirm
vim.__confirm_calls = 0
vim.fn.confirm = function(msg, choices, def)
  if type(msg) == 'string' and msg:find('untrusted code', 1, true) then
    vim.__confirm_calls = vim.__confirm_calls + 1
    return 2 -- View
  end
  return orig_confirm(msg, choices, def)
end

vim.api.nvim_create_autocmd('VimEnter', {
  once = true,
  callback = function()
    vim.schedule(function()
      local wins = vim.tbl_filter(function(w)
        return vim.api.nvim_win_get_config(w).relative == ''
      end, vim.api.nvim_tabpage_list_wins(0))
      local cur_buf = vim.api.nvim_get_current_buf()
      local cur_win = vim.api.nvim_get_current_win()
      local cur_name = vim.fs.basename(vim.api.nvim_buf_get_name(cur_buf))
      local dash_active = NVSnacksDashboard and NVSnacksDashboard.is_active and NVSnacksDashboard.is_active() or false
      local dash_loaded = NVSnacksDashboard and NVSnacksDashboard.is_loaded and NVSnacksDashboard.is_loaded() or false

      local out = {
        'single_win=' .. tostring(#wins == 1),
        'cur_file=' .. cur_name,
        'no_dash=' .. tostring(not dash_active and not dash_loaded),
        'editor_opts=' .. tostring(vim.wo[cur_win].number and vim.wo[cur_win].signcolumn == 'yes' and vim.wo[cur_win].cursorline and vim.o.laststatus == 3),
        'layout_off=' .. tostring(not (NVSlots and NVSlots.is_applied and NVSlots.is_applied())),
        'confirm_calls=' .. tostring(vim.__confirm_calls),
      }

      vim.cmd 'trust'
      vim.wait(300, function() return vim.g.nv_exrc_loaded == 'yes' end)
      out[#out + 1] = 'trusted_and_sourced=' .. tostring(vim.g.nv_exrc_loaded == 'yes')

      vim.fn.writefile(out, vim.env.NV_EXRC_OUT)
      vim.cmd 'qa!'
    end)
  end,
})
LUA
)
printf '%s\n' "$probe" >"$tmp/pre.lua"

( cd "$tmp/proj" && XDG_CONFIG_HOME="$tmp/xdg" XDG_STATE_HOME="$tmp/state" \
  NV_EXRC_OUT="$tmp/out.txt" timeout 30 nvim --headless --cmd "luafile $tmp/pre.lua" </dev/null >/dev/null 2>&1 ) || true
got=$(cat "$tmp/out.txt" 2>/dev/null || true)
printf '%s\n' "$got"
check 'single_win=true'
check 'cur_file=.nvim.lua'
check 'no_dash=true'
check 'editor_opts=true'
check 'layout_off=true'
check 'confirm_calls=1'
check 'trusted_and_sourced=true'

probe_restart=$(cat <<'LUA'
local orig_confirm = vim.fn.confirm
vim.__confirm_calls = 0
vim.fn.confirm = function(msg, choices, def)
  if type(msg) == 'string' and msg:find('untrusted code', 1, true) then
    vim.__confirm_calls = vim.__confirm_calls + 1
    return 1
  end
  return orig_confirm(msg, choices, def)
end
vim.api.nvim_create_autocmd('VimEnter', {
  once = true,
  callback = function()
    vim.schedule(function()
      local out = {
        'restart_sourced=' .. tostring(vim.g.nv_exrc_loaded == 'yes'),
        'restart_prompts=' .. tostring(vim.__confirm_calls),
      }
      vim.fn.writefile(out, vim.env.NV_EXRC_OUT)
      vim.cmd 'qa!'
    end)
  end,
})
LUA
)
printf '%s\n' "$probe_restart" >"$tmp/pre_restart.lua"
( cd "$tmp/proj" && XDG_CONFIG_HOME="$tmp/xdg" XDG_STATE_HOME="$tmp/state" \
  NV_EXRC_OUT="$tmp/out_restart.txt" timeout 30 nvim --headless --cmd "luafile $tmp/pre_restart.lua" </dev/null >/dev/null 2>&1 ) || true
got=$(cat "$tmp/out_restart.txt" 2>/dev/null || true)
printf '%s\n' "$got"
check 'restart_sourced=true'
check 'restart_prompts=0'

# ── 2. .lazy.lua: single prompt, clean view, trust loads the local spec ──────
mkdir -p "$tmp/xdg-lazy" "$tmp/state-lazy" "$tmp/proj-lazy"
ln -sfn "$root" "$tmp/xdg-lazy/nvim"
cat >"$tmp/proj-lazy/.lazy.lua" <<'LUA'
vim.g.nv_lazy_spec_loaded = 'yes'
return {}
LUA

probe_lazy=$(cat <<'LUA'
local orig_confirm = vim.fn.confirm
vim.__confirm_calls = 0
vim.fn.confirm = function(msg, choices, def)
  if type(msg) == 'string' and msg:find('untrusted code', 1, true) then
    vim.__confirm_calls = vim.__confirm_calls + 1
    return 2 -- View
  end
  return orig_confirm(msg, choices, def)
end

vim.api.nvim_create_autocmd('VimEnter', {
  once = true,
  callback = function()
    vim.schedule(function()
      local wins = vim.tbl_filter(function(w)
        return vim.api.nvim_win_get_config(w).relative == ''
      end, vim.api.nvim_tabpage_list_wins(0))
      local cur_buf = vim.api.nvim_get_current_buf()
      local cur_win = vim.api.nvim_get_current_win()
      local cur_name = vim.fs.basename(vim.api.nvim_buf_get_name(cur_buf))
      local dash_active = NVSnacksDashboard and NVSnacksDashboard.is_active and NVSnacksDashboard.is_active() or false
      local dash_loaded = NVSnacksDashboard and NVSnacksDashboard.is_loaded and NVSnacksDashboard.is_loaded() or false

      local out = {
        'single_win=' .. tostring(#wins == 1),
        'cur_file=' .. cur_name,
        'no_dash=' .. tostring(not dash_active and not dash_loaded),
        'editor_opts=' .. tostring(vim.wo[cur_win].number and vim.wo[cur_win].signcolumn == 'yes' and vim.wo[cur_win].cursorline and vim.o.laststatus == 3),
        'layout_off=' .. tostring(not (NVSlots and NVSlots.is_applied and NVSlots.is_applied())),
        'confirm_calls=' .. tostring(vim.__confirm_calls),
        'lazy_spec_before_trust=' .. tostring(vim.g.nv_lazy_spec_loaded == nil),
      }

      vim.cmd 'trust'
      local loaded = vim.wait(1000, function() return vim.g.nv_lazy_spec_loaded == 'yes' end)
      out[#out + 1] = 'trusted_and_loaded=' .. tostring(loaded and vim.g.nv_lazy_spec_loaded == 'yes')
      out[#out + 1] = 'review_unlocked=' .. tostring(not vim.bo[cur_buf].readonly)

      vim.fn.writefile(out, vim.env.NV_EXRC_OUT)
      vim.cmd 'qa!'
    end)
  end,
})
LUA
)
printf '%s\n' "$probe_lazy" >"$tmp/pre_lazy.lua"
( cd "$tmp/proj-lazy" && XDG_CONFIG_HOME="$tmp/xdg-lazy" XDG_STATE_HOME="$tmp/state-lazy" \
  NV_EXRC_OUT="$tmp/out_lazy.txt" timeout 30 nvim --headless --cmd "luafile $tmp/pre_lazy.lua" </dev/null >/dev/null 2>&1 ) || true
got=$(cat "$tmp/out_lazy.txt" 2>/dev/null || true)
printf '%s\n' "$got"
check 'single_win=true'
check 'cur_file=.lazy.lua'
check 'no_dash=true'
check 'editor_opts=true'
check 'layout_off=true'
check 'confirm_calls=1'
check 'lazy_spec_before_trust=true'
check 'trusted_and_loaded=true'
check 'review_unlocked=true'

probe_lazy_restart=$(cat <<'LUA'
local orig_confirm = vim.fn.confirm
vim.__confirm_calls = 0
vim.fn.confirm = function(msg, choices, def)
  if type(msg) == 'string' and msg:find('untrusted code', 1, true) then
    vim.__confirm_calls = vim.__confirm_calls + 1
    return 1
  end
  return orig_confirm(msg, choices, def)
end
vim.api.nvim_create_autocmd('VimEnter', {
  once = true,
  callback = function()
    vim.schedule(function()
      local lazy_buf = false
      for _, buf in ipairs(vim.api.nvim_list_bufs()) do
        if vim.fs.basename(vim.api.nvim_buf_get_name(buf)) == '.lazy.lua' then
          lazy_buf = true
        end
      end
      local out = {
        'restart_loaded=' .. tostring(vim.g.nv_lazy_spec_loaded == 'yes'),
        'restart_prompts=' .. tostring(vim.__confirm_calls),
        'restart_no_lazy_buf=' .. tostring(not lazy_buf),
      }
      vim.fn.writefile(out, vim.env.NV_EXRC_OUT)
      vim.cmd 'qa!'
    end)
  end,
})
LUA
)
printf '%s\n' "$probe_lazy_restart" >"$tmp/pre_lazy_restart.lua"
( cd "$tmp/proj-lazy" && XDG_CONFIG_HOME="$tmp/xdg-lazy" XDG_STATE_HOME="$tmp/state-lazy" \
  NV_EXRC_OUT="$tmp/out_lazy_restart.txt" timeout 30 nvim --headless --cmd "luafile $tmp/pre_lazy_restart.lua" </dev/null >/dev/null 2>&1 ) || true
got=$(cat "$tmp/out_lazy_restart.txt" 2>/dev/null || true)
printf '%s\n' "$got"
check 'restart_loaded=true'
check 'restart_prompts=0'
check 'restart_no_lazy_buf=true'

[ "$fail" = 0 ] && echo 'exrc-trust: pass' || { echo 'exrc-trust: FAIL'; exit 1; }
