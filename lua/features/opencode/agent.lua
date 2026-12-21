-- Internal Neovim agent: owns this directory's internal `nvim` session
-- (`metadata.origin = "nvim"`, `agent = "nvim"`), sends prompts from the
-- floating prompt popup (`features/opencode/prompt.lua`), opens its
-- transcript, starts a fresh session, and interrupts its turn.
--
-- External OpenCode TUI sessions are completely separate: they never share
-- this prompt/agent path and never receive `nvim_control`.

NVAgent = {}
local M = NVAgent

--- Dedicated primary agent for internal Neovim sessions (chezmoi: agents/nvim.md).
M.DEFAULT_AGENT = 'nvim'

local C = require 'features.opencode.client'
local S = require 'features.opencode.sessions'

local function attach()
  return require 'features.opencode.attach'
end

local function transcript()
  return require 'features.opencode.transcript'
end

--- Create a fresh internal Neovim agent session for this directory.
---@param cb fun(id: string|nil, err: string|nil)
function M.create(cb)
  local cwd = vim.fn.getcwd()
  local opts = {
    agent = M.DEFAULT_AGENT,
    metadata = { origin = S.ORIGIN },
  }
  if M.next then
    opts.model = M.next.model
    opts.agent = M.next.agent or opts.agent
    M.next = nil
  end
  C.create_session(cwd, opts, function(err, info)
    if err or type(info) ~= 'table' or not info.id then
      return cb(nil, err or 'no session id')
    end
    S.info[info.id] = info
    attach()._internal.set_internal(info.id, cwd)
    S.track(info.id)
    cb(info.id)
  end)
end

--- The internal Neovim session for this directory, created when there is none.
---@param cb fun(id: string|nil, err: string|nil)
function M.target(cb)
  local id = S.internal_id()
  if id then
    if S.info[id] then
      return cb(id)
    end
    return S.track(id, function(info)
      if info and S.is_internal(id) then
        return cb(id)
      end
      -- Stale or deleted internal session: start a fresh one cleanly.
      M.create(cb)
    end)
  end
  M.create(cb)
end

--- Send `text` to the internal Neovim agent session. References (`@path:a-b`,
--- `$skill`) become attachments; a leading `/command args` runs that command.
---@param text string
---@param opts? { delivery?: 'queue'|'steer', on_error?: fun(err: string) }
function M.send(text, opts)
  opts = opts or {}
  if not text or vim.trim(text) == '' then
    return
  end
  local context = require 'features.opencode.context'
  local function fail(err)
    NVMessages.warn('opencode: ' .. tostring(err))
    if opts.on_error then
      opts.on_error(err)
    end
  end
  context.with_known(function(known)
    M.target(function(id, err)
      if not id then
        return fail(err)
      end
      if not transcript().visible(id) then
        transcript().open(id)
      else
        transcript().view(id)
      end
      local input = context.parse(text, known.skills, known.commands)
      local function done(perr)
        if perr then
          return fail(perr)
        end
      end
      if input.command then
        C.request('POST', '/api/session/' .. id .. '/command', {
          name = input.command,
          text = input.args or '',
          files = input.files,
          skills = input.skills,
          delivery = opts.delivery or 'queue',
        }, done)
        return
      end
      input.delivery = opts.delivery or 'queue'
      C.prompt(id, input, done)
    end)
  end)
end

--- Show the internal Neovim agent session's transcript.
function M.open()
  local id = S.internal_id()
  if not id then
    NVMessages.info 'No internal Neovim agent session yet: press <leader>aa to prompt, or <leader>an to start one'
    return
  end
  S.track(id, function(info)
    if not info then
      return NVMessages.warn 'The internal Neovim agent session is gone; start a new one with <leader>an'
    end
    transcript().open(id)
  end)
end

--- Start a fresh internal Neovim agent session and show it.
function M.new()
  M.create(function(id, err)
    if not id then
      return NVMessages.warn('opencode: ' .. tostring(err))
    end
    transcript().open(id)
  end)
end

--- Interrupt the internal Neovim agent's current turn.
function M.stop()
  local id = S.internal_id()
  if id and S.busy[id] then
    C.interrupt(id)
  end
end

return M
