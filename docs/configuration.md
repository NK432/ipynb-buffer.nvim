# Configuration

[← README](../README.md)

Defaults:

```lua
require("ipynb-buffer").setup({
  keys = { -- all other actions: false (see keymaps.md)
    run_and_next = "<S-CR>",
    run = "<C-CR>",
    interrupt = "<C-c>",
    next_cell = "]]",
    prev_cell = "[[",
  },
  -- Python that runs the kernel. nil: the active environment ($VIRTUAL_ENV, $CONDA_PREFIX), else
  -- python3 on $PATH. Or a path, or function(notebook_path) -> path.
  python = nil,
  format = {
    on_save = false,
    fn = nil, -- function(bufnr, lang) to use your own formatter
  },
  max_output_lines = 12, -- inline output lines per cell
  highlights = {}, -- colours, see below
  image = {
    enabled = "auto", -- true: skip the terminal check; false: no images
    scale = 1,        -- size of plots
    max_width = 80,   -- in cells
    max_height = 18,
  },
  markdown = true, -- highlight markdown cells
  math = {
    enabled = true,
    cjk_font = "ipxm", -- CJKutf8 font for non-ASCII text inside formulas
  },
})
```

All keys: [Keymaps and commands](keymaps.md).

## Formatting

`:Ipynb format` puts each cell into a hidden buffer of its own language and formats it with whatever you have
set up for `python` and `markdown` files: [conform.nvim](https://github.com/stevearc/conform.nvim) if it has
formatters for them, otherwise LSP (including none-ls). `%magic` and `!shell` lines and `%%` cells are kept.
Cells are formatted one at a time, so do not use a formatter that removes "unused" imports.

## Snippets and completion

Notebook buffers have the filetype `python`. `require("ipynb-buffer").lang()` returns the language of the cell
under the cursor (`"python"`, `"markdown"` or `"text"`, `nil` outside notebooks). For markdown snippets in
markdown cells with LuaSnip:

```lua
require("luasnip").setup({
  ft_func = function()
    return { require("ipynb-buffer").lang() or vim.bo.filetype }
  end,
})
```

## Highlights

The colours follow your colour scheme. Change any of them with `highlights` (same fields as `nvim_set_hl()`):

```lua
require("ipynb-buffer").setup({
  highlights = {
    IpynbHeader = { bg = "#2d3f76", fg = "#ffffff", bold = true },         -- "# %%" band
    IpynbHeaderMarkdown = { bg = "#3b4a3a", fg = "#c3e88d", bold = true }, -- "# %% [markdown]" band
  },
})
```

| Group                 | Used for                              |
| --------------------- | ------------------------------------- |
| `IpynbHeader`         | Header band of code and raw cells     |
| `IpynbHeaderMarkdown` | Header band of markdown cells         |
| `IpynbCount`          | Cell number, execution count          |
| `IpynbMarkdown`       | Markdown text                         |
| `IpynbOut`            | Output text                           |
| `IpynbStderr`         | stderr output                         |
| `IpynbError`          | Error line, failed cell               |
| `IpynbErrorDim`       | Traceback                             |
| `IpynbGutter`         | Output gutter                         |
| `IpynbRunning`        | Running cell                          |
| `IpynbQueued`         | Queued or interrupted cell            |
| `IpynbOk`             | Finished cell                         |
| `IpynbBarIdle`        | Bar of cells not run in this session  |
