# Structure

Use this map to find the owner of a behavior. Plugin specs describe load
conditions and contain integration hooks for the plugins they configure.

| Directory       | Holds                                                    |
| --------------- | -------------------------------------------------------- |
| `lua/config/`   | startup phases, settings, and launch policy              |
| `lua/core/`     | building blocks with no UI or feature knowledge          |
| `lua/editor/`   | editing behaviour: buffers, windows, saving and quitting |
| `lua/features/` | subsystems: layout, LSP UI, OpenCode, UI surfaces        |
| `lua/plugins/`  | lazy.nvim specs grouped by area                          |

## Entry point

| File                     | Role                                                                                 |
| ------------------------ | ------------------------------------------------------------------------------------ |
| `init.lua`               | calls `config.startup.setup()`                                                       |
| `lua/config/startup.lua` | compatibility and UI hooks, eager feature registration, independent `VeryLazy` steps |

## `lua/config/`

| File                   | Role                                                                  |
| ---------------------- | --------------------------------------------------------------------- |
| `options.lua`          | leader keys, editing defaults, listchars/folds, filetype additions    |
| `autocmds.lua`         | small global autocmds (yank highlight, last cursor, q-closes)         |
| `lazy.lua`             | lazy.nvim bootstrap and the spec imports (`lua/plugins/**`)           |
| `lazy_ui.lua`          | close behavior, dashboard install/update status                       |
| `profile.lua`          | maps launch facts from `core/environment.lua` to feature gates        |
| `extras.lua`           | language packs and the always-on base (data; see [extras](extras.md)) |
| `highlights.lua`       | links into the theme's Nv*/Ex* vocabulary, fallbacks                  |
| `remote_clipboard.lua` | OSC 52 clipboard behaviour over SSH                                   |
| `theme.lua`            | the Omarchy-generated colourscheme spec                               |

## `lua/core/`

| File                                                                            | Role                                                                                   |
| ------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------- |
| `compat.lua`                                                                    | Neovim 0.12 support: polyfills for the 0.13 APIs used elsewhere ([0.13](nvim-0.13.md)) |
| `core.lua`                                                                      | requires the building blocks in order                                                  |
| `keymap.lua`                                                                    | `K.map` and the `NVKeymaps` key constants (single registry)                            |
| `messages.lua`                                                                  | `NVMessages`: notify / pager / echo API                                                |
| `screen.lua`, `borders.lua`, `icons.lua`, `fs.lua`, `clipboard.lua`, `keys.lua` | geometry, border styles, icon lookups, path / clipboard / key helpers                  |
| `environment.lua`                                                               | startup facts (purpose, host, files, close policy)                                     |
| `close.lua`                                                                     | cooperative close chain with a priority order                                          |
| `tabs.lua`                                                                      | tab-type registry (diffview and compare temporary tabs)                                |

## `lua/editor/`

| File             | Role                                                       |
| ---------------- | ---------------------------------------------------------- |
| `buffers.lua`    | managed buffers, MRU, delete, toggle, keymaps              |
| `editing.lua`    | editing keys, save / Save As, typed `:q`/`:wq` routing     |
| `navigation.lua` | horizontal and vertical scrolling keymaps                  |
| `windows.lua`    | window navigation / swap / size keys                       |
| `format.lua`     | format-on-save toggles and conform glue                    |
| `help.lua`       | help / man open in the content window with the layout on   |
| `quit.lua`       | write / discard review, save-and-quit, restart             |
| `session.lua`    | workspace snapshot: files, active view and the slot layout |
| `ui-toggles.lua` | `<leader>u` toggles                                        |

## `lua/features/`

| File                                               | Role                                                                                      |
| -------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| `layout/slots.lua`                                 | slot registry: open / close / swap / providers, repair, enforce, focus mode, reading room |
| `layout/memory.lua`                                | per-project layout memory (closed / shown slots, providers)                               |
| `layout/geometry.lua`                              | slot sizes (pure)                                                                         |
| `layout/providers.lua`                             | explorer, changes, session, LSP, prompt, quickfix providers                               |
| `layout/bottom.lua`                                | bottom panel modes and their strip                                                        |
| `layout/terminals.lua`                             | terminals (panel, float, content), terminal-mode keys                                     |
| `layout/panels.lua`                                | companion-panel registry (help, grug-far, terminal)                                       |
| `layout/data.lua`                                  | data behind the panels (git changes, LSP state)                                           |
| `layout/keymaps.lua`                               | leader keys for layout, panels and dashboards                                             |
| `lsp/init.lua`                                     | server list (from extras), diagnostics config, attach                                     |
| `lsp/keymaps.lua`                                  | global LSP / diagnostic keys                                                              |
| `lsp/ui.lua`                                       | the `K` popup: menu + content                                                             |
| `lsp/sections.lua`                                 | popup sections: hover, signature, diagnostics, hunk, actions, inspect                     |
| `lsp/markup.lua`                                   | markdown renderer behind the popup                                                        |
| `lsp/progress.lua`                                 | LSP progress state and the statusline bar                                                 |
| `ui/ui2.lua`                                       | `vim._core.ui2` setup, the floating command line (`NVPromptRect`)                         |
| `ui/dialogs.lua`                                   | input / select / info dialogs on the command line's surface                               |
| `ui/notify.lua`                                    | notification store, toasts and centre                                                     |
| `ui/window.lua`, `ui/panel.lua`, `ui/markdown.lua` | volt window plumbing, panel kit, markdown → chunks                                        |
| `ui/dashboards.lua`                                | expanded panel dashboards                                                                 |
| `bridge/init.lua`, `bridge/registry.lua`           | editor ↔ agent bridge, socket registry ([OpenCode](opencode.md))                          |
| `opencode/client.lua`                              | service client: discovery, requests, the event stream                                     |
| `opencode/sessions.lua`, `attach.lua`              | followed sessions, the tab's attached session                                             |
| `opencode/agent.lua`, `transcript.lua`             | sending prompts, the transcript view                                                      |
| `opencode/context.lua`, `prompt_lsp.lua`           | prompt references and its in-process language server                                      |
| `opencode/requests.lua`, `pickers.lua`             | permission / form answers; model, agent, skill pickers                                    |
| `opencode/rpc.lua`                                 | OpenCode CLI RPC transport; its location and decode helpers serve the session store       |
| `quickfix.lua`                                     | the quickfix list: producers, navigation ([quickfix](quickfix.md))                        |
| `extras.lua`                                       | language extras dashboard                                                                 |
| `extras_runtime.lua`                               | tool/parser installation and live tooling updates                                         |
| `preview.lua`                                      | shared file/dir/image/PDF/archive preview renderer + inset float                          |
| `miller.lua`                                       | native 3-column Miller file explorer tab over `canola.nvim` + staging                     |
| `files/filter.lua`                                 | Yazi-style floating live filter popup                                                     |
| `compare.lua`                                      | two-column file / man compare                                                             |
| `cheatsheet.lua`                                   | keymap cheatsheet                                                                         |

## `lua/plugins/`

| Path             | Plugins                                                                                  |
| ---------------- | ---------------------------------------------------------------------------------------- |
| `plenary.lua`    | utility library                                                                          |
| `theme.lua`      | Omarchy-generated colourscheme symlink                                                   |
| `ui/`            | arrowlake, volt, lualine, which-key, mini.icons, mini.hipatterns, todo-comments          |
| `editing/`       | blink.cmp, mini.ai, mini.surround, nvim-spider, ts-comments, guess-indent, ufo, winshift |
| `files/`         | nvim-tree, canola, fff, chezmoi, grug-far                                                |
| `snacks/`        | snacks core, picker, dashboard, lazygit                                                  |
| `git/`           | gitsigns, diffview                                                                       |
| `lsp/`           | lspconfig, mason, conform, nvim-lint, treesitter, lazydev                                |
| `lsp/languages/` | per-language specs (C/C++, markdown, Rust)                                               |

## `lua/types.lua`

Shared LuaLS type aliases (`BufID`, `WinID`, etc.).

## Other

| Path                                                | Role                                                                                                           |
| --------------------------------------------------- | -------------------------------------------------------------------------------------------------------------- |
| `after/ftplugin/`                                   | buffer-local defaults for specific filetypes                                                                   |
| `scripts/gen-keymaps.sh`, `scripts/gen-keymaps.lua` | regenerate `docs/wiki/keymaps.md`                                                                              |
| `scripts/shot.sh`, `scripts/ansi2svg.py`            | tmux pane → PNG with theme colours                                                                             |
| `tests/*.sh`                                        | headless suites: layout, session, notify, lsp-ui, bridge, rpc, launch, extras, ui2, compat, dashboard, restart |
| `tests/opencode/*.lua`                              | OpenCode RPC and bridge units                                                                                  |
| `docs/wiki/`                                        | this wiki                                                                                                      |
| `docs/ROADMAP.md`                                   | planned enhancements and TODOs                                                                                 |
| `docs/archive/`                                     | refactor design notes and review history                                                                       |
