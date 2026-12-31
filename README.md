# nnnyaz.nvim

A Neovim plugin for [nnnyaz](https://github.com/TonyLocP/nnnyaz), the terminal
file manager. It opens nnnyaz in a floating window and opens the files you pick
in Neovim. Image previews work inside Neovim's `:terminal` by relaying graphics
to the outer terminal.

## Requirements

- Neovim 0.10 or newer (`nvim_ui_send` is used when available; Neovim 0.12+
  recommended)
- `nnnyaz` on `PATH`, built with graphics relay support (nnnyaz `main`; the
  relay is listed under Unreleased in the nnnyaz changelog)
- Linux or macOS

## Install

With lazy.nvim:

```lua
{
    "TonyLocP/nnnyaz.nvim",
    keys = {
        { "<leader>-", function() require("nnnyaz").open() end, desc = "Open nnnyaz" },
    },
}
```

Or with a local checkout:

```lua
{
    dir = "~/path/to/nnnyaz.nvim",
    name = "nnnyaz",
    keys = {
        { "<leader>-", function() require("nnnyaz").open() end, desc = "Open nnnyaz" },
    },
}
```

## Usage

Press `<leader>-` to open nnnyaz in a float, starting in the current buffer's
directory (or Neovim's working directory when the buffer has no file).

- `Enter` on a file opens it in Neovim and closes the float.
- `q` closes the float without opening anything.

## Image previews

Neovim's terminal does not draw kitty graphics or sixel data, so the plugin
starts a small loopback relay:

1. It opens a TCP server on `127.0.0.1` with a random port and token.
2. It starts nnnyaz with `NNNYAZ_IMAGE_PROTOCOL`, `NNNYAZ_GRAPHICS_PORT`,
   `NNNYAZ_GRAPHICS_TOKEN`, and `NNNYAZ_CELL_SIZE`.
3. nnnyaz connects, sends its preview frames over the socket, and waits for an
   ack before drawing placeholder cells.
4. The plugin forwards the frames to the outer terminal with `nvim_ui_send`,
   wraps them for tmux passthrough when inside tmux, and clears images when the
   float closes.

Supported terminals:

- Kitty graphics protocol: kitty, Ghostty, WezTerm
- Sixel: foot

When the terminal supports neither, nnnyaz still runs and shows a text
placeholder instead of the image.

## Statusline

The plugin hides Neovim's statusline while the float is open so the terminal
buffer name does not show at the bottom, and restores it when nnnyaz closes.

## License

MIT
