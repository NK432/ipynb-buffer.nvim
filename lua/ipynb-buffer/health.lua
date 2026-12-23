-- :checkhealth ipynb-buffer
local M = {}

function M.check()
  local h = vim.health
  local ib = require("ipynb-buffer")

  h.start("Neovim")
  if vim.fn.has("nvim-0.12") == 1 then
    h.ok("Neovim " .. tostring(vim.version()))
  else
    h.error("Neovim 0.12 or newer is required")
  end

  h.start("Python / Jupyter")
  local buf = vim.api.nvim_get_current_buf()
  local st = ib._state[buf]
  local path = st and st.path or vim.fn.getcwd() .. "/x.ipynb"
  local py = st and st.python or ib.python_for(path)
  if py == "" or vim.fn.executable(py) == 0 then
    h.error("no Python found", "activate an environment, or set `python` in setup()")
  else
    h.info(("Python for %s: %s"):format(vim.fn.fnamemodify(path, ":~:h"), py))
    local function has(p, m)
      return vim.system({ p, "-c", "import importlib.util as u, sys; sys.exit(u.find_spec(sys.argv[1]) is None)", m }):wait().code == 0
    end
    if has(py, "ipykernel") then
      h.ok("ipykernel is installed there")
    else
      h.error("no ipykernel in " .. py, {
        "activate the environment before starting Neovim, or choose one with :Ipynb env",
        py .. " -m pip install ipykernel",
      })
    end
    local server = ib.server_python(py)
    if server then
      h.ok("Jupyter server: " .. server)
    else
      h.error("no Jupyter server found", "install jupyterlab in that environment, or anywhere on $PATH (e.g. pipx install jupyterlab)")
    end
  end

  h.start("Images (plots and math)")
  local ok_img, why = require("ipynb-buffer.image").supported()
  if ok_img then
    h.ok("images can be drawn in this terminal")
  else
    h.warn("no images, plots are shown as [image] and math as LaTeX source: " .. why)
  end

  h.start("Markdown cells")
  for _, lang in ipairs({ "markdown", "markdown_inline" }) do
    local ok, r = pcall(vim.treesitter.language.add, lang)
    if ok and r then h.ok("treesitter parser: " .. lang) else h.warn("treesitter parser missing: " .. lang, ":TSInstall " .. lang) end
  end
  if ib.config.math.enabled then
    for _, exe in ipairs({ "pdflatex", "pdftocairo" }) do
      if vim.fn.executable(exe) == 1 then
        h.ok(exe .. " found")
      else
        h.warn(exe .. " not found: math is shown as LaTeX source",
          exe == "pdflatex" and "install TeX Live (texlive-latexextra)" or "install poppler")
      end
    end
  else
    h.info("math rendering disabled (math.enabled = false)")
  end
end

return M
