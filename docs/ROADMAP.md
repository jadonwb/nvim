# Roadmap & Planned Enhancements

This document tracks larger planned enhancements and TODO items for `jadonwb/nvim`.
`docs/wiki/` documents the configuration as it currently behaves; this file tracks
upcoming work so it can be picked up cleanly across sessions.

Phases are ordered so each layer is hardened before the next major feature lands:

1. **Phase 1 — Cleanup, Hardening & Split/UI Consistency** *(completed)*
2. **Phase 2 — Unified File Navigation/Editing & Preview** *(completed)*
3. **Phase 3 — OpenCode Internal vs. External Separation**
4. **Phase 4 — Data Science / R / Jupyter / Plotting**

---

## Phase 2 — Unified File Navigation/Editing & Preview

**Goal:** Replace the overlapping `nvim-tree` + `oil.nvim` + `yazi.nvim` stack
([`lua/plugins/files/nvim-tree.lua`](../lua/plugins/files/nvim-tree.lua),
[`lua/plugins/files/oil.lua`](../lua/plugins/files/oil.lua),
[`lua/plugins/files/yazi.lua`](../lua/plugins/files/yazi.lua)) with a native
Neovim workflow that supports Miller-column navigation, Yazi-style
selection/cut/copy/paste, modal buffer editing, and a big-picture repository tree
view — and drop `yazi.nvim` if a native setup covers all needs cleanly.

### 2a. Explorer Architecture & Plugin Evaluation
- [ ] Evaluate existing plugins before committing to a fork or custom build:
  - **`coil.nvim`** (`allen-liaoo/coil.nvim`) — adds Yazi-style Miller columns + preview on top of `oil.nvim`.
  - **`canola.nvim`** (`barrettruth/canola.nvim`) — maintained, cleaned-up fork/take on `oil.nvim`.
  - **`mini.files`** — native Miller columns + buffer-as-filesystem editing (check extensibility for selection/yank/paste workflows vs. Oil).
- [ ] Decide on architecture:
  - *Trade-off to keep in mind:* Tree view and Miller columns are distinct mental models; a single fork trying to own tree + Miller + modal buffer editing + staged cut/copy/paste can become heavy to maintain.
  - *Pragmatic option:* Keep `oil.nvim` (or `canola.nvim`) as the filesystem-editing engine, layer a thin Miller-column + selection/cut/copy/paste wrapper (via `coil.nvim` or a small `lua/features/` module), remove `yazi.nvim`, and decide whether a lightweight tree toggle or keeping `nvim-tree` strictly for repo-overview is simpler than rebuilding tree rendering.
  - *Fork / plugin-on-plugin option:* Fork or extend the chosen base plugin if upstream hooks are too limiting for unified keymaps, layout-slot integration, and selection staging.
- [ ] Ensure the chosen explorer integrates with `lua/features/layout/` slots, `NVCompanionPanels`, and the unified panel/keybind conventions from Phase 1.
- [ ] Add regression tests covering open/close, navigation, and layout coexistence.

### 2b. Preview Enhancements
Current preview implementation lives in [`lua/features/preview.lua`](../lua/features/preview.lua)
and already renders PNGs via Neovim 0.13 `vim.ui.img` (Kitty graphics protocol).
- [ ] Broaden image format support (JPEG, WebP, SVG, GIF first frame) via conversion or direct protocol support where available.
- [ ] Add non-image rich previews:
  - PDF first-page / page-turn preview.
  - Archive listings (`.zip`, `.tar.*`).
  - Directory summary / tree preview when hovering a directory.
  - Better syntax highlighting, truncation, and binary-file detection for large files.
- [ ] Ensure preview positioning, resizing, and teardown behave cleanly across both Miller-column and tree/picker contexts.

---

## Phase 3 — OpenCode Internal vs. External Separation

**Goal:** Further separate internal Neovim-driven OpenCode sessions from external
long-running agentic sessions, give the internal Neovim agent dedicated control
tools and observability, and add fast in-editor AI workflows.

Current integration lives in `lua/features/opencode/` and is documented in
[`docs/wiki/opencode.md`](wiki/opencode.md) (which already tags internal sessions
with `metadata.origin = "nvim"`).

### Agent & Config Separation (Neovim + chezmoi OpenCode config)
- [ ] Define a dedicated custom **internal Neovim agent** in the chezmoi OpenCode config:
  - Exclusively granted access to the Neovim RPC control tools (`nvim` tool).
  - System prompt tuned for fast, editor-native tasks.
- [ ] Decouple **external / heavy agentic sessions** from Neovim control tools (or make control opt-in), while preserving the existing snippet/context sending workflow (`@path:a-b`, `<leader>ai`, `<leader>aI`, `<leader>ad`).
- [ ] Enhance logging, tracing, and debug inspection for the internal agent and RPC bridge (`lua/features/opencode/rpc.lua`, `client.lua`, `transcript.lua`) so agent-driven Neovim actions are easy to inspect and debug.

### Fast In-Editor AI Workflows
- [ ] Separate quick, ephemeral in-editor actions from the long-lived transcript panel:
  - *"Find the file that does X"* (locate & jump).
  - *"Explain this function"* (ephemeral float/panel).
  - *"Fill in this function body based on expected behavior and comments"* (in-place edit / diff preview).
- [ ] Evaluate OpenCode-powered inline autocomplete / next-edit suggestions:
  - Benchmark latency of a dedicated fast model endpoint vs. routing through a full OpenCode session before committing to an implementation.

---

## Phase 4 — Data Science / R / Jupyter / Plotting

**Goal:** Turn Neovim into a comfortable statistics, regression, and data-analysis
environment with notebook/REPL execution, inline or UI-based plotting, and
internal AI assistant integration to sanity-check analysis and methodology.

### Notebook & Language Execution
- [ ] Evaluate and configure the core execution stack:
  - **`molten-nvim` + `quarto-nvim` + `jupytext.nvim`** — edit plain-text `.qmd`/`.py` or `.ipynb` files, run cells against Jupyter kernels (Python & R), and render plots inline via Kitty graphics (`vim.ui.img` / terminal graphics).
  - **`R.nvim`** — mature pure-R workflow (REPL, object browser, help viewer, data frame inspection).
- [ ] Add as a toggleable language extra (`lua/features/extras.lua` / `docs/wiki/extras.md`) so machines that don't need data-science tooling stay lightweight.

### Plotting & UI Inspection
- [ ] Integrate inline plot rendering (`matplotlib`, `ggplot2`, etc.) with the existing `vim.ui.img` / preview infrastructure.
- [ ] Explore custom **Volt** UI panels ([`lua/plugins/ui/volt.lua`](../lua/plugins/ui/volt.lua)) for interactive data inspection:
  - Data frame summary / column stats table.
  - Regression output / diagnostics table.
  - Lightweight terminal sparklines or quick-plot viewer.

### AI-Assisted Analysis
- [ ] Connect the Phase 3 internal Neovim agent so it can inspect active notebook/REPL cell outputs, tracebacks, and summary tables to help verify statistical assumptions, regression specifications, and interpretation.
