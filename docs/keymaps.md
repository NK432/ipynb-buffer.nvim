# Keymaps and commands

[← README](../README.md)

Every action is a command, and gets a key (in notebook buffers only) when you set one. The first five are the
defaults. The other keys are suggestions: copy the lines you want.

```lua
require("ipynb-buffer").setup({
  keys = {
    run_and_next = "<S-CR>",            -- run cell, go to the next (creates one at the end)
    run = "<C-CR>",                     -- run cell
    interrupt = "<C-c>",                -- interrupt
    next_cell = "]]",                   -- next cell
    prev_cell = "[[",                   -- previous cell
    -- not mapped by default
    run_all = "<leader>ja",             -- run all cells
    output = "<leader>jo",              -- toggle the output pane
    add_below = "<leader>jb",           -- new code cell below
    add_above = "<leader>jB",           -- new code cell above
    add_markdown_below = "<leader>jm",  -- new markdown cell below
    add_markdown_above = "<leader>jM",  -- new markdown cell above
    format = "<leader>jf",              -- format every cell
    env = "<leader>je",                 -- choose the Python environment
    restart = "<leader>jr",             -- restart the kernel
    shutdown = "<leader>jq",            -- shut down this notebook's kernel
    stop = "<leader>jQ",                -- stop the Jupyter server (all kernels)
    browser = "<leader>jw",             -- open the live kernel in JupyterLab
    json = "<leader>jj",                -- show the file as JSON, and back
  },
})
```

Each name is also the command: `:Ipynb run_all`, `:Ipynb add_below` and so on. Set a default to `false` to
unmap it. `env` replaces a running kernel, and the choice is not remembered; its list
includes every environment you have used before.
