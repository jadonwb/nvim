#!/usr/bin/env bash
# Phase 3 regression suite: NVLog (native vim.log), audited NVBridge dispatcher
# & inspection reports, internal vs. external control separation, NVClose
# logging, and NVQuick fast ephemeral in-editor workflows.
#
#   tests/phase3.sh
set -uo pipefail

root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/nv-phase3.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
export XDG_CONFIG_HOME="$tmp/xdg"
export XDG_STATE_HOME="$tmp/state"
export XDG_RUNTIME_DIR="$tmp/runtime"
mkdir -p "$XDG_CONFIG_HOME" "$XDG_STATE_HOME"
mkdir -m 700 -p "$XDG_RUNTIME_DIR"
ln -sfn "$root" "$XDG_CONFIG_HOME/nvim"

repo=$tmp/repo
mkdir -p "$repo/lua"
cat >"$repo/lua/sample.lua" <<'EOF'
local M = {}

-- Adds two numbers.
function M.add(a, b)
  -- TODO: implement
end

return M
EOF
cat >"$repo/lua/other.lua" <<'EOF'
return { answer = 42 }
EOF
cd "$repo" || exit 1

probe=$(cat <<'LUA'
local out = {}
local function add(s) out[#out + 1] = s end

-- ── 1. NVLog on native 0.13 vim.log ─────────────────────────────────────────
local scopes = NVLog.names()
add('log scopes=' .. tostring(vim.tbl_contains(scopes, 'nv-bridge') and vim.tbl_contains(scopes, 'nv-opencode') and vim.tbl_contains(scopes, 'nv-layout')))
add('log default=' .. NVLog.get_level 'nv-bridge')

local bridge_log = NVLog.get 'nv-bridge'
bridge_log.debug 'should_not_write_at_warn'
local log_path = NVLog.path 'nv-bridge'
local before_exists = vim.uv.fs_stat(log_path) ~= nil
add('log quiet_at_warn=' .. tostring(not before_exists))

vim.cmd 'NVLog level debug nv-bridge'
add('log level_raised=' .. NVLog.get_level 'nv-bridge')
bridge_log.debug('hello_debug', { key = 'val' })
local log_text = table.concat(vim.fn.readfile(log_path), '\n')
add('log wrote_debug=' .. tostring(log_text:find('hello_debug', 1, true) ~= nil))

vim.cmd 'NVLog clear nv-bridge'
local cleared_stat = vim.uv.fs_stat(log_path)
add('log cleared=' .. tostring(cleared_stat ~= nil and cleared_stat.size == 0))

-- ── 2. NVClose observability ────────────────────────────────────────────────
NVLog.set_level('debug', 'nv-layout')
NVClose.register('test_boom', function()
  error 'simulated failure'
end)
NVClose.register('test_win', function()
  return true
end)
local consumed = NVClose.consume()
local layout_log = table.concat(vim.fn.readfile(NVLog.path 'nv-layout'), '\n')
add('close logged=' .. tostring(consumed and layout_log:find('close handler failed', 1, true) ~= nil and layout_log:find('close consumed', 1, true) ~= nil))
NVClose._handlers.test_boom = nil
NVClose._handlers.test_win = nil

-- ── 3. NVBridge audit dispatcher, ring buffer, User NVBridgeAction ──────────
NVBridge.clear_history()
local events = {}
vim.api.nvim_create_autocmd('User', {
  pattern = 'NVBridgeAction',
  callback = function(ev)
    events[#events + 1] = ev.data
  end,
})

local res_open = NVBridge.call('open', { path = 'lua/sample.lua', line = 4 })
add('bridge open=' .. tostring(res_open.ok and res_open.data and res_open.data.line == 4))

local res_ctx = NVBridge.call('context')
add('bridge context=' .. tostring(res_ctx.ok and res_ctx.data and res_ctx.data.file == 'lua/sample.lua' and res_ctx.data.line == 4))

local res_diag = NVBridge.call('diagnostics')
add('bridge diagnostics=' .. tostring(res_diag.ok and type(res_diag.data.items) == 'table'))

local res_bad = NVBridge.call('no_such_action')
add('bridge bad=' .. tostring(not res_bad.ok and res_bad.error:find('unknown action', 1, true) ~= nil))

local json_res = vim.json.decode(NVBridge.call_json('open', vim.json.encode { path = 'lua/other.lua', line = 1 }))
add('bridge call_json=' .. tostring(json_res.ok and json_res.data and json_res.data.line == 1))

local hist = NVBridge.history()
add('bridge history=' .. tostring(#hist == 5 and #events == 5 and hist[4].ok == false and type(hist[1].duration_ms) == 'number'))

-- ── 4. Internal vs. External separation & registry control_sessions ─────────
local C = require 'features.opencode.client'
local S = require 'features.opencode.sessions'
local A = require 'features.opencode.agent'
local R = require 'features.bridge.registry'

NVLog.set_level('debug', 'nv-opencode')
local created_bodies = {}
local deleted_ids = {}
local next_ephemeral = 0

C.server = { url = 'http://fake', password = 'TOP_SECRET_PASSWORD_999' }
C.spawn = function(argv, opts, on_exit)
  local url = argv[#argv]
  local method = 'GET'
  for i, a in ipairs(argv) do
    if a == '-X' then method = argv[i + 1] end
  end
  if url:match '/api/event$' then
    return { kill = function() end }
  end
  local path = url:gsub('^http://fake', ''):gsub('%?.*', '')
  local resp
  if method == 'POST' and path == '/api/session' then
    local raw_body = (opts.stdin or ''):match 'data%-binary = "(.-)"\n'
    local unescaped = raw_body and raw_body:gsub('\\"', '"'):gsub('\\\\', '\\') or '{}'
    local decoded = vim.json.decode(unescaped)
    created_bodies[#created_bodies + 1] = decoded
    next_ephemeral = next_ephemeral + 1
    local sid = 'ses_q_' .. next_ephemeral
    resp = { data = { id = sid, title = 'Quick', agent = decoded.agent, metadata = decoded.metadata } }
  elseif method == 'DELETE' and path:match '^/api/session/' then
    deleted_ids[#deleted_ids + 1] = path:match '^/api/session/(.+)$'
    resp = { data = { deleted = true } }
  elseif method == 'POST' and path:match '^/api/session/.+/prompt$' then
    resp = { data = { id = 'msg_1' } }
  elseif method == 'GET' and path == '/api/session/ses_int' then
    resp = { data = { id = 'ses_int', title = 'Internal', agent = 'nvim', metadata = { origin = 'nvim' }, time = { busy = 1, idle = 2 } } }
  elseif method == 'GET' and path == '/api/session/ses_ext' then
    resp = { data = { id = 'ses_ext', title = 'External TUI', agent = 'build', time = { busy = 1, idle = 2 } } }
  elseif method == 'GET' and (path:match '/permission$' or path:match '/form$') then
    resp = { data = {} }
  end
  vim.schedule(function()
    if resp then
      on_exit { code = 0, stdout = vim.json.encode(resp), stderr = '' }
    else
      on_exit { code = 22, stdout = vim.json.encode { message = 'not found: ' .. path }, stderr = '' }
    end
  end)
  return { kill = function() end }
end

-- Internal creation defaults to agent = 'nvim'.
local created_int = nil
A.create(function(id) created_int = id end)
vim.wait(400, function() return created_int ~= nil end)
add('internal default_agent=' .. tostring(created_bodies[1] and created_bodies[1].agent == 'nvim' and created_bodies[1].metadata.origin == 'nvim'))

-- Track one internal and one external session.
S.track 'ses_int'
S.track 'ses_ext'
vim.wait(400)
add('control default=' .. tostring(S.control_enabled 'ses_int' == true and S.control_enabled 'ses_ext' == false))

R.write()
local entry = R.read_self()
add('registry separated=' .. tostring(
  type(entry) == 'table'
  and vim.tbl_contains(entry.sessions, 'ses_int')
  and vim.tbl_contains(entry.sessions, 'ses_ext')
  and vim.tbl_contains(entry.control_sessions, 'ses_int')
  and not vim.tbl_contains(entry.control_sessions, 'ses_ext')
))

-- Opt external session into control.
S.set_control('ses_ext', true)
R.write()
entry = R.read_self()
add('registry opt_in=' .. tostring(
  vim.tbl_contains(entry.control_sessions, 'ses_ext')
  and vim.tbl_contains(entry.control_opt_in, 'ses_ext')
))

-- Status and bridge inspection reports.
local status_txt = NVBridge.status_report()
local bridge_txt = NVBridge.bridge_report()
add('agent status_report=' .. tostring(status_txt:find('ses_int', 1, true) ~= nil and status_txt:find('control=on', 1, true) ~= nil))
add('agent bridge_report=' .. tostring(bridge_txt:find('Recent NVBridge actions', 1, true) ~= nil and bridge_txt:find('no_such_action', 1, true) ~= nil))

-- Malformed SSE frame logs a WARN and passwords never appear in logs.
C._parse({ buf = '', data = {} }, 'data: {not valid json\n\n', function() end, function() end)
local oc_log = table.concat(vim.fn.readfile(NVLog.path 'nv-opencode'), '\n')
add('opencode log_no_secret=' .. tostring(oc_log:find('sse malformed json frame', 1, true) ~= nil and oc_log:find('TOP_SECRET_PASSWORD_999', 1, true) == nil))

-- ── 5. NVQuick pure helpers + ephemeral workflows ───────────────────────────
local Q = require 'features.opencode.quick'

local locs = Q.parse_locations(table.concat({
  '- `lua/sample.lua:4` — add function definition',
  '2. lua/missing.lua:10 — should be skipped',
  'lua/other.lua:1 - answer table',
}, '\n'), vim.fn.getcwd())
add('quick parse_locations=' .. tostring(#locs == 2 and locs[1].path == 'lua/sample.lua' and locs[1].line == 4 and locs[2].path == 'lua/other.lua'))

local extracted = Q.extract_code_block("Here it is:\n```lua\nfunction M.add(a, b)\n  return a + b\nend\n```\n")
add('quick extract_code=' .. tostring(#extracted == 3 and extracted[2] == '  return a + b'))

-- Locate workflow: single match jumps directly and deletes ephemeral session.
local before_target = S.target_id()
Q.locate 'where is add defined'
vim.wait(300)
local loc_sid = 'ses_q_' .. next_ephemeral
C._emit { type = 'session.text.delta', data = { sessionID = loc_sid, delta = 'lua/sample.lua:4 — M.add' } }
C._emit { type = 'session.execution.succeeded', data = { sessionID = loc_sid } }
vim.wait(300)
add('quick locate_jump=' .. tostring(
  vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ':t') == 'sample.lua'
  and vim.api.nvim_win_get_cursor(0)[1] == 4
  and S.target_id() == before_target
  and vim.tbl_contains(deleted_ids, loc_sid)
))

-- Explain workflow: streams into ephemeral float and closes via NVClose.
Q.explain { visual = false }
vim.wait(300)
local exp_sid = 'ses_q_' .. next_ephemeral
C._emit { type = 'session.text.delta', data = { sessionID = exp_sid, delta = 'Adds ' } }
C._emit { type = 'session.text.delta', data = { sessionID = exp_sid, delta = 'a and b.' } }
C._emit { type = 'session.execution.succeeded', data = { sessionID = exp_sid } }
vim.wait(300)
local float_lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
local closed_by_nvclose = NVClose.consume()
add('quick explain_float=' .. tostring(table.concat(float_lines, '\n') == 'Adds a and b.' and closed_by_nvclose and vim.tbl_contains(deleted_ids, exp_sid)))

-- Fill diff preview: reject leaves buffer untouched; accept applies in-place.
vim.cmd 'edit lua/sample.lua'
local src_buf = vim.api.nvim_get_current_buf()
local prev1 = Q.preview_diff(src_buf, 4, 6, { 'function M.add(a, b)', '  return a + b', 'end' })
prev1.reject()
local after_reject = vim.api.nvim_buf_get_lines(src_buf, 3, 6, false)
local prev2 = Q.preview_diff(src_buf, 4, 6, { 'function M.add(a, b)', '  return a + b', 'end' })
prev2.accept()
local after_accept = vim.api.nvim_buf_get_lines(src_buf, 3, 6, false)
add('quick fill_diff=' .. tostring(after_reject[2]:find('TODO', 1, true) ~= nil and after_accept[2] == '  return a + b'))

io.write('\n' .. table.concat(out, '\n') .. '\n')
LUA
)

got=$(timeout 60 nvim --headless "+lua $probe" +qa! 2>&1 </dev/null)
printf '%s\n' "$got"

fail=0
check() { grep -Fqx -- "$1" <<<"$got" || { printf 'FAIL: missing %s\n' "$1"; fail=1; }; }
check 'log scopes=true'
check 'log default=warn'
check 'log quiet_at_warn=true'
check 'log level_raised=debug'
check 'log wrote_debug=true'
check 'log cleared=true'
check 'close logged=true'
check 'bridge open=true'
check 'bridge context=true'
check 'bridge diagnostics=true'
check 'bridge bad=true'
check 'bridge call_json=true'
check 'bridge history=true'
check 'internal default_agent=true'
check 'control default=true'
check 'registry separated=true'
check 'registry opt_in=true'
check 'agent status_report=true'
check 'agent bridge_report=true'
check 'opencode log_no_secret=true'
check 'quick parse_locations=true'
check 'quick extract_code=true'
check 'quick locate_jump=true'
check 'quick explain_float=true'
check 'quick fill_diff=true'

[ "$fail" = 0 ] && echo 'phase3: pass' || { echo 'phase3: FAIL'; exit 1; }
