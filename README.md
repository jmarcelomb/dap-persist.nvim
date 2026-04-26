# dap-persist.nvim

Persistent breakpoints for [nvim-dap](https://github.com/mfussenegger/nvim-dap).

Breakpoints survive file edits — insert, delete, or change lines and your breakpoints follow along.

## How it works

When saving a breakpoint, `dap-persist` stores metadata alongside the line number:

- **TreeSitter anchors** — the enclosing function/class/scope names
- **Line offset** — how far the breakpoint is from the scope start
- **Context lines** — surrounding text as a fallback

When loading, it resolves the new line using a 4-tier strategy:

1. **TS anchor + exact text** — finds the scope, searches for the exact line text inside it
2. **TS anchor + offset** — if the line text changed, recalculates position from the scope start
3. **Context-lines scoring** — no TreeSitter? Matches surrounding lines across the file
4. **Fallback** — uses the saved line number

## Requirements

- Neovim >= 0.10 (for TreeSitter API)
- [nvim-dap](https://github.com/mfussenegger/nvim-dap)
- TreeSitter parsers for your languages (optional but recommended)

## Installation

### lazy.nvim

```lua
{
  "yourname/dap-persist.nvim",
  dependencies = { "mfussenegger/nvim-dap" },
  opts = {
    context_radius = 2,       -- number of context lines above/below
    data_path = nil,          -- custom path for the JSON file (defaults to stdpath("data") .. "/dap-helper.json")
  },
  config = function(_, opts)
    require("dap-persist").setup(opts)
  end,
}
```

### packer

```lua
use {
  "yourname/dap-persist.nvim",
  requires = { "mfussenegger/nvim-dap" },
  config = function()
    require("dap-persist").setup()
  end,
}
```

## Configuration

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `context_radius` | `number` | `2` | Number of lines above/below the breakpoint to save as context |
| `data_path` | `string` | `nil` | Custom path for the breakpoint JSON file |

## How it works (details)

**On save** (`BufWritePost` / `BufUnload`):
1. Collects all nvim-dap breakpoints for the buffer
2. For each breakpoint, walks the TreeSitter tree to find enclosing named scopes
3. Computes the line offset from the innermost scope start
4. Saves context lines above/below the breakpoint
5. Writes everything to a JSON file

**On load** (`BufReadPost` / `BufNewFile`):
1. Reads the JSON file
2. For each breakpoint, tries the 4-tier resolution
3. Sets the breakpoint at the resolved line

## License

MIT
