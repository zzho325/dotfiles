-- lua/user/lsp.lua
local M = {}

function M.setup()
	-- common on_attach: format on save
	local on_attach = function(client, bufnr)
		if client.supports_method and client.supports_method("textDocument/formatting") then
			vim.api.nvim_create_autocmd("BufWritePre", {
				buffer = bufnr,
				callback = function()
					-- prefer the new formatting API
					vim.lsp.buf.format({ bufnr = bufnr, async = false })
				end,
			})
		end
	end

	-- capabilities (for nvim-cmp)
	local capabilities = vim.lsp.protocol.make_client_capabilities()
	local ok_cmp, cmp_nvim_lsp = pcall(require, "cmp_nvim_lsp")
	if ok_cmp and cmp_nvim_lsp and cmp_nvim_lsp.default_capabilities then
		capabilities = cmp_nvim_lsp.default_capabilities(capabilities)
	end

	-- require mason & mason-lspconfig
	local mason_ok, mason = pcall(require, "mason")
	if not mason_ok then
		vim.notify("mason not installed — LSP setup aborted", vim.log.levels.WARN)
		return
	end
	local mlsp_ok, mason_lspconfig = pcall(require, "mason-lspconfig")
	if not mlsp_ok then
		vim.notify("mason-lspconfig not installed — LSP setup aborted", vim.log.levels.WARN)
		return
	end
	-- ensure these servers are installed via mason
	mason.setup()
	mason_lspconfig.setup({
		ensure_installed = { "rust_analyzer", "gopls", "ts_ls", "eslint", "lua_ls" },
		automatic_enable = false,
	})

	vim.lsp.config("*", {
		on_attach = on_attach,
		capabilities = capabilities,
	})

	vim.lsp.config("rust_analyzer", {
		cmd = { "rust-analyzer" },
		filetypes = { "rust" },
		root_markers = { "Cargo.toml", ".git" },
		settings = {
			["rust-analyzer"] = {
				cargo = { allFeatures = true },
				checkOnSave = { command = "clippy" },
			},
		},
	})

	vim.lsp.config("gopls", {
		cmd = { "gopls", "-remote=auto" },
		cmd_env = {
			GOFLAGS = "-mod=readonly",
			GOMEMLIMIT = "6GiB",
		},
		filetypes = { "go", "gomod", "gowork", "gotmpl" },
		root_dir = function(bufnr, on_dir)
			if vim.bo[bufnr].buftype ~= "" then
				return
			end

			local filename = vim.api.nvim_buf_get_name(bufnr)
			if filename == "" then
				return
			end

			local root = vim.fs.root(
				vim.fs.abspath(filename),
				{ "go.work", "go.mod", ".git" }
			)
			if root then
				on_dir(root)
			end
		end,
		settings = {
			gopls = {
				gofumpt = true,
				staticcheck = true,
				usePlaceholders = true,
			},
		},
	})

	vim.lsp.config("ts_ls", {
		cmd = { "typescript-language-server", "--stdio" },
		filetypes = {
			"javascript", "javascriptreact",
			"typescript", "typescriptreact",
		},
		root_markers = { "package.json", "tsconfig.json", ".git" },
	})

	vim.lsp.config("eslint", {
		cmd = { "vscode-eslint-language-server", "--stdio" },
		filetypes = {
			"javascript", "javascriptreact",
			"typescript", "typescriptreact",
		},
		root_markers = {
			{ ".eslintrc.js", ".eslintrc.json", "package.json" },
			".git",
		},
		settings = {
			eslint = {
				workingDirectory = { mode = "auto" },
				format = { enable = false },
			},
		},
	})

	vim.lsp.config("lua_ls", {
		cmd = { "lua-language-server" },
		filetypes = { "lua" },
		root_markers = { ".git", ".config", "lua" },
		settings = {
			Lua = {
				format = { enable = true },
				diagnostics = {
					enable = true,
					globals = { "vim" },
				},
				workspace = { checkThirdParty = false },
				telemetry = { enable = false },
			},
		},
	})

	vim.lsp.enable({ "rust_analyzer", "gopls", "ts_ls", "eslint", "lua_ls" })

	-- FileType-specific options (preserve your tab/shiftwidth rules)
	vim.api.nvim_create_autocmd("FileType", {
		pattern = { "javascript", "typescript", "javascriptreact", "typescriptreact" },
		callback = function()
			vim.bo.shiftwidth = 2
			vim.bo.tabstop = 2
			vim.bo.expandtab = true
		end,
	})

	-- Diagnostic display
	vim.diagnostic.config({
		virtual_text = {
			prefix = "●",
			source = "if_many",
			spacing = 2,
		},
		signs = true,
		underline = true,
		update_in_insert = false,
		severity_sort = true,
	})

	-- Optional: small LspAttach logger while you verify things
	vim.api.nvim_create_autocmd("LspAttach", {
		callback = function(args)
			local client = vim.lsp.get_client_by_id(args.data.client_id)
			vim.notify(("LspAttach: %s (id=%d) root=%s"):format(
				client.name, client.id, (client.config and client.config.root_dir) or "<nil>"
			), vim.log.levels.DEBUG)
		end,
	})
end

return M
