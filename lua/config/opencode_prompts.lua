-- Preset prompts & templates for the internal Neovim agent (`<leader>ap`, or
-- `<M-p>` inside the floating prompt).
--
-- Append your own entries to this list. Fields:
--   name                string    label shown in the picker
--   desc?               string    short description shown beside the name
--   text                string    prompt text / template inserted into the float
--   include_context?    boolean   prepend `@file:line` (or `@file:a-b` in visual mode)
--   include_diagnostics? boolean  append diagnostics at the cursor / buffer
--   submit?             boolean   true to send immediately; false (default) pre-fills the float

return {
  {
    name = 'Locate in codebase',
    desc = 'Find matching files/lines and push results to the picker',
    text = 'Find where in this codebase: ',
  },
  {
    name = 'Explain',
    desc = 'Explain this code and show the explanation in Neovim',
    include_context = true,
    text = 'Explain this code concisely (purpose, key inputs/outputs, edge cases) and show it in Neovim.',
  },
  {
    name = 'Fill in implementation',
    desc = 'Complete this function or block in place',
    include_context = true,
    text = 'Fill in or complete this implementation based on its signature, comments, and surrounding code.',
  },
  {
    name = 'Fix diagnostics',
    desc = 'Fix errors/warnings at the cursor or in this file',
    include_context = true,
    include_diagnostics = true,
    text = 'Fix the diagnostics above.',
  },
  {
    name = 'Refactor / simplify',
    desc = 'Clean up the selected code or current block',
    include_context = true,
    text = 'Simplify and clean up this code while preserving behavior: ',
  },
  {
    name = 'Review changes',
    desc = 'Review current git diff and show summary in Neovim',
    text = 'Review the current git diff for bugs, edge cases, and regressions, and show a concise summary in Neovim.',
  },
}
