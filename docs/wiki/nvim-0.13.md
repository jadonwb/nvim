# Neovim 0.13

This configuration targets Neovim 0.13 (`v0.13.0+`). The temporary 0.12
compatibility layer (`lua/core/compat.lua` / `NVCompat`) has been removed; all
modules call 0.13 APIs directly.

`tests/compat.sh` checks each 0.13 API the config relies on, and `tests/ui2.sh`
checks the ui2 setup.

## What 0.13 changed here

| Change                                                                                                                                                                                                                                                        | Where                                                                    |
| ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------ |
| **File watchers** reload files changed outside within ~100 ms, with no input. The checktime autocmds are gone.                                                                                                                                                | `config/autocmds.lua`, `editor/buffers.lua`                              |
| **Pinned panels:** slot windows have `'winpinned'`, so `:only`, `<C-w>o` and plugins leave the layout standing. Repair stays as the backstop.                                                                                                                 | `layout/slots.lua` `register()`                                          |
| **Anchored resizes:** each slot keeps its screen edge (left, right, bottom), so a resize trades space with the content window only (`nvim_win_resize`, replacing deprecated `nvim_win_set_width`/`height`). | `layout/slots.lua`, `editor/help.lua`, `features/miller.lua` |
| **Window in event args:** `ev.win` instead of `tonumber(ev.match)` in WinClosed handlers; the recent-buffer list checks the event's window.                                                                                                                   | `slots.lua`, `lsp/ui.lua`, `preview.lua`, `ui/window.lua`, `buffers.lua` |
| **`vim.async`, so the editor doesn't block:** the first `@` file completion in the prompt awaits `rg` instead of freezing the editor up to 1.5 s (`proc:wait`). Requests made meanwhile wait for the same listing, and later refreshes run in the background. | `opencode/prompt_lsp.lua`                                                |
| **`vim.async` for readability only (no speed change):** the unsaved-changes review is a loop that awaits each dialog. The git panel's three commands already ran in parallel; `system_all` replaces the counters.                                             | `editor/quit.lua`, `layout/data.lua`                                     |
| **Images:** the file preview shows PNGs, scaled to fit with their aspect ratio (`vim.ui.img`, Kitty graphics). WezTerm has `enable_kitty_graphics`; other terminals see the size and a note.                                                                  | `features/preview.lua`                                                   |
| **Put highlight:** pasted text flashes like yanked text (`TextPutPost`, `vim.hl.hl_op`).                                                                                                                                                                      | `config/autocmds.lua`                                                    |
| **ui2 options** moved to `'messagesopt'`, and the default target is `targets.default`. `'shortmess'` also enables `u` to silence undo/redo notices natively.                                                                                                  | `features/ui/ui2.lua`, `config/options.lua`                              |
| **`:restart!`:** our snapshot restores the editor; 0.13's native session save is skipped.                                                                                                                                                                     | `editor/quit.lua`                                                        |
| **`vim.uri` module** replaces the `vim.uri_*` functions.                                                                                                                                                                                                      | `opencode/context.lua`, `prompt_lsp.lua`                                 |
| **List lhs** in the dialogs' keys, and `FloatFooter` inherits `Normal:NvRaised` so `NvDialogHint` is gone.                                                                                                                                                    | `ui/dialogs.lua`                                                         |
| **Lua `operatorfunc`:** `<leader>ao` assigns its Lua closure directly without a global `v:lua` wrapper.                                                                                                                                                       | `opencode/context.lua`                                                   |
| **Native `vim.log`:** `NVLog` (`lua/core/log.lua`) wraps `vim.log.new()` for scoped file-backed logs under `stdpath('log')`.                                                                                                                                  | `core/log.lua`                                                           |
| **Zero-process git branch lookup:** `NVFS.git_branch()` reads `.git/HEAD` directly (supporting worktrees), replacing synchronous `git branch` startup calls.                                                                                                  | `core/fs.lua`, `editor/session.lua`, `snacks-dashboard.lua`              |

## Not adopted

- **`:detach!` / `:connect`:** Neovim keeps running after the terminal or SSH
  connection drops. This changes what closing a terminal means, and a hosted
  editor (git commit) would leave git waiting. Left for a deliberate choice.
- **`vim.async` in the OpenCode client:** nothing there waits on anything else.
  Independent requests already run in parallel (session info with pending
  requests; permissions with forms), and no request waits for another's answer.
- **Remaining synchronous calls:** `git ls-files` before opening a diff (on
  that action) and `tmux` in the remote clipboard (a paste must have its text
  before it can finish).
- **Directories** open as a `filetype=directory` buffer. nvim-tree hijacks them;
  not tested yet.
- **Multicursor (`Q`)** and the built-in `v_al` / `v_il` text objects: no
  overlap with this config (our `ag` / `ig` also work with operators).
