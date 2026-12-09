require "ash.clipboard"
require "ash.options"
require "ash.keymaps"
require "ash.plugins"
require("diffview").setup({ use_icons = false })
require "ash.cmp"
-- Registered before any colorscheme loads so every load gets a transparent background.
vim.cmd [[
  augroup TransparentBG
    autocmd!
    autocmd ColorScheme * highlight Normal guibg=none
    autocmd ColorScheme * highlight NormalNC guibg=none
    autocmd ColorScheme * highlight NonText guibg=none
    autocmd ColorScheme * highlight LineNr guibg=none
    autocmd ColorScheme * highlight EndOfBuffer guibg=none
  augroup END
]]
require "ash.auto-dark-mode"
require "ash.nvim-tree"
require "ash.fzf-lua"
require "ash.gitsigns"
vim.cmd [[packadd mason-lspconfig.nvim]]
require("ash.lsp").setup()

-- project level override
local proj_cfg = vim.fn.getcwd() .. "/.nvim.lua"
if vim.fn.filereadable(proj_cfg) == 1 then
	dofile(proj_cfg)
end
