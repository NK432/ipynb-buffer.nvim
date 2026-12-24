# ipynb-buffer.nvim

Edit and run Jupyter notebooks (`.ipynb`) in Neovim as **plain Python buffers**.

A notebook opens as ordinary Python with `# %%` cell markers, so your LSP, completion,
formatter, treesitter and every Vim motion work exactly as in a `.py` file. `:w` writes a
regular `.ipynb`, outputs included, that Jupyter, VS Code and GitHub open as usual.

![Markdown with rendered math, cell status, inline plots and the output pane](assets/screenshot.png)

```python
# %% [markdown]   1/2                                           markdown
# ## Fit a line
# The model is $y = ax + b$.

# %%   2/2                                                    ✓ 0.4s [1]
import numpy as np
x = np.linspace(0, 1, 50)
y = 2 * x + 1 + np.random.normal(0, 0.1, 50)
np.polyfit(x, y, 1)
  ╰─ array([1.98, 1.02])
```

## Features

- **No conversion step.** No jupytext pairing, no hidden `.py` copies. The `.ipynb` is read and written directly.
- **The raw file is one command away.** `:Ipynb json` shows the notebook as JSON, and switches back. The kernel keeps
  running.
- **Real Jupyter kernels.** Code runs in a normal Jupyter server (bound to `127.0.0.1` with a random token). `:Ipynb browser` opens the same live kernel in JupyterLab.
- **Execution status like VS Code.** Each cell shows `◐ 3.5s` while running, `○ queued`, `✓ 0.3s` or `✗` and its
  execution count, with a coloured bar down the cell.
- **Inline output** under each cell, plus an output pane with the full text and plots of every cell (a normal
  buffer you can search and yank from).
- **Plots inline**, drawn by the plugin itself in kitty and ghostty. No image plugin needed, and it gets along with
  the ones you have.
- **Markdown cells** highlighted as markdown (headings, emphasis, links, code, tables), with the `# ` prefix concealed.
- **LaTeX math** in markdown cells rendered as images. The source comes back when the cursor is on the line.
- **Your formatters, per cell.** `:Ipynb format` runs your Python formatter on code cells and your markdown
  formatter on markdown cells.
- **Your active environment.** The kernel runs in the venv or conda environment Neovim was started in;
  `:Ipynb env` switches it. The environment only needs `ipykernel`.

## Requirements

- Neovim **0.12+**
- `ipykernel` in the environment that runs your code: `pip install ipykernel`
- A Jupyter server, in that same environment or anywhere on `$PATH`: e.g. `pipx install jupyterlab`
  (`jupyter_server` is enough if you do not use `:Ipynb browser`)
- Optional:
  - A terminal with kitty graphics placeholders (kitty, ghostty) for plots and math. In tmux, also
    `set -g allow-passthrough on`. Elsewhere everything works except the images.
  - Treesitter parsers `markdown`, `markdown_inline` (and `latex`) for markdown highlighting and math.
  - `pdflatex` (TeX Live) and `pdftocairo` (poppler) for math rendering.

Tested on Linux; macOS should work. Run `:checkhealth ipynb-buffer` to see what is missing.

## Installation

The plugin must be loaded at startup, so that it can handle `*.ipynb` files. There are no plugin dependencies.

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{ "NK432/ipynb-buffer.nvim", lazy = false, opts = {} }
```

With `vim.pack`, built into Neovim 0.12:

```lua
vim.pack.add({ "https://github.com/NK432/ipynb-buffer.nvim" })
require("ipynb-buffer").setup()
```

<details>
<summary>mini.deps, vim-plug, paq-nvim, or no plugin manager</summary>

[mini.deps](https://github.com/nvim-mini/mini.deps):

```lua
MiniDeps.add("NK432/ipynb-buffer.nvim")
require("ipynb-buffer").setup()
```

[vim-plug](https://github.com/junegunn/vim-plug), in `init.vim`, then `:PlugInstall`:

```vim
call plug#begin()
Plug 'NK432/ipynb-buffer.nvim'
call plug#end()
lua require("ipynb-buffer").setup()
```

[paq-nvim](https://github.com/savq/paq-nvim), then `:PaqInstall`:

```lua
require("paq")({ "savq/paq-nvim", "NK432/ipynb-buffer.nvim" })
require("ipynb-buffer").setup()
```

No plugin manager:

```sh
git clone https://github.com/NK432/ipynb-buffer.nvim \
  ~/.local/share/nvim/site/pack/plugins/start/ipynb-buffer.nvim
nvim --headless -c 'helptags ALL' -c q
```

and in `init.lua`:

```lua
require("ipynb-buffer").setup()
```

</details>

## Usage

Activate your environment, start Neovim and open any `.ipynb`:

```sh
source .venv/bin/activate
nvim notebook.ipynb
```

The kernel starts when you run the first cell.

| Default  | Command               | Action                                            |
| -------- | --------------------- | ------------------------------------------------- |
| `<S-CR>` | `:Ipynb run_and_next` | Run cell, go to the next (creates one at the end) |
| `<C-CR>` | `:Ipynb run`          | Run cell                                          |
| `<C-c>`  | `:Ipynb interrupt`    | Interrupt                                         |
| `]]`     | `:Ipynb next_cell`    | Next cell                                         |
| `[[`     | `:Ipynb prev_cell`    | Previous cell                                     |

Only these are mapped, and only in notebook buffers. `<S-CR>` and `<C-CR>` need a terminal that can tell them
from `<CR>` (kitty, ghostty, wezterm, foot ...; in tmux, enable `extended-keys`).

Running everything, adding cells, formatting, switching environments and more are `:Ipynb` commands without a
default key: see **[all commands and example keymaps](docs/keymaps.md)**.

### Editing cells

Cells are just text:

- **New code cell:** type a line `# %%`, or `:Ipynb add_below` / `add_above`.
- **New markdown cell:** type `# %% [markdown]`, then lines starting with `# ` (added automatically on
  `<CR>` / `o`, and to pasted text and multi-line snippets).
- **Delete, split, merge or move:** delete the lines, add a marker, remove a marker, or cut and paste.

Outputs stay attached to their cell while you edit, and undo works across all of it. A cell moved by cut and
paste keeps its text and images, but not its outputs: run it again.

## Documentation

- [Keymaps and commands](docs/keymaps.md)
- [Configuration](docs/configuration.md): all options, formatters, snippets, highlights
- [How it works](docs/how-it-works.md)
- In Neovim: `:help ipynb-buffer`

## Limitations

- **Python kernels only** for now.
- **No widgets** (ipywidgets) and no HTML or JavaScript outputs. Text, errors and PNG images are shown.
- **Math macros:** a `\newcommand` in one formula is not available in other formulas.

## License

MIT
