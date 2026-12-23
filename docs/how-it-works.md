# How it works

[← README](../README.md)

- **Reading:** `BufReadCmd` converts the notebook into `# %%` text. Cell identity, outputs and metadata live in
  extmarks, so they follow the cell as you edit.
- **Writing:** `BufWriteCmd` turns the text back into nbformat 4.
- **Running:** `python/bridge.py` starts or reuses a Jupyter server, registers your environment's Python as a
  kernel (in the plugin's own folder) and opens a session through the REST API. It then talks to the kernel over
  ZeroMQ and streams outputs back as JSON lines.
- **Images:** PNGs are sent to the terminal with the kitty graphics protocol and drawn as Unicode placeholders,
  which are ordinary text to Neovim. Image ids use a range of their own and only those are ever deleted, so other
  image plugins are not affected.
- **Shutting down:** idle kernels are culled after an hour, and the server exits after two hours without
  activity. The server token is kept out of the command line and stored with mode `600` under
  `$XDG_STATE_HOME/ipynb-buffer.nvim`.
