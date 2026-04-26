--- dap-persist.nvim
--- Persistent breakpoints for nvim-dap with TreeSitter-aware relocation.
---
--- When a file changes (lines added/removed/edited), breakpoints are
--- automatically relocated using a 4-tier resolution strategy:
---   1. TreeSitter scope anchor + exact text match
---   2. TreeSitter scope anchor + line offset
---   3. Surrounding context-lines scoring
---   4. Fallback to saved line number

local M = {}

M.VERSION = "0.1.0"

local data_path = vim.fn.stdpath("data") .. "/dap-persist.json"
local context_radius = 2

local SKIP_TYPES = {
  program = true,
  module = true,
  source_file = true,
  chunk = true,
  translation_unit = true,
  compilation_unit = true,
  document = true,
  script = true,
}

local function read_json()
  if vim.fn.filereadable(data_path) ~= 1 then return {} end
  local ok, data = pcall(vim.fn.json_decode, vim.fn.readfile(data_path))
  return ok and data or {}
end

local function write_json(data)
  vim.fn.writefile({ vim.fn.json_encode(data) }, data_path)
end

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function get_context(bufnr, line)
  local above, below = {}, {}
  for i = 1, context_radius do
    local l = line - i
    if l >= 1 then
      local lc = vim.fn.getbufline(bufnr, l)
      if lc and #lc > 0 then table.insert(above, 1, trim(lc[1])) end
    end
  end
  for i = 1, context_radius do
    local lc = vim.fn.getbufline(bufnr, line + i)
    if lc and #lc > 0 then table.insert(below, trim(lc[1])) end
  end
  return above, below
end

local function find_innermost(node, row, col)
  if not node then return nil end
  local sr, sc, er, ec = node:range()
  if row < sr or (row == sr and col < sc) then return nil end
  if row > er or (row == er and col > ec) then return nil end
  for child in node:iter_children() do
    local found = find_innermost(child, row, col)
    if found then return found end
  end
  return node
end

local function get_parser_root(bufnr)
  local ok, parser = pcall(vim.treesitter.get_parser, bufnr)
  if not ok or not parser then return nil end
  local ok2, trees = pcall(function() return parser:parse() end)
  if not ok2 or not trees or #trees == 0 then return nil end
  return trees[1]:root()
end

local function get_ancestors(bufnr, line)
  local root = get_parser_root(bufnr)
  if not root then return {} end

  local line_text = vim.fn.getbufline(bufnr, line)
  local col = 0
  if line_text and #line_text > 0 then
    local first_char = line_text[1]:find("%S")
    if first_char then col = first_char - 1 end
  end

  local node = find_innermost(root, line - 1, col)
  if not node then return {} end

  local anchors = {}
  local current = node
  while current do
    local node_type = current:type()
    if not SKIP_TYPES[node_type] then
      local name_nodes = current:field("name")
      if name_nodes and #name_nodes > 0 then
        local name_ok, name = pcall(vim.treesitter.get_node_text, name_nodes[1], bufnr)
        if name_ok and name and name ~= "" then
          table.insert(anchors, { type = node_type, name = name })
        end
      end
    end
    current = current:parent()
  end

  for i = 1, math.floor(#anchors / 2) do
    anchors[i], anchors[#anchors - i + 1] = anchors[#anchors - i + 1], anchors[i]
  end
  return anchors
end

local function find_scope(bufnr, anchors)
  if not anchors or #anchors == 0 then return nil end

  local root = get_parser_root(bufnr)
  if not root then return nil end

  local innermost = anchors[#anchors]
  local outer_map = {}
  for i = 1, #anchors - 1 do
    outer_map[anchors[i].type .. "::" .. anchors[i].name] = true
  end

  local matches = {}

  local function search(node)
    if node:type() == innermost.type then
      local name_nodes = node:field("name")
      if name_nodes and #name_nodes > 0 then
        local name_ok, name = pcall(vim.treesitter.get_node_text, name_nodes[1], bufnr)
        if name_ok and name == innermost.name then
          if #outer_map == 0 then
            table.insert(matches, node)
            return
          end
          local remaining = {}
          for k, v in pairs(outer_map) do remaining[k] = v end
          local parent = node:parent()
          while parent do
            local p_name_nodes = parent:field("name")
            if p_name_nodes and #p_name_nodes > 0 then
              local pn_ok, pn = pcall(vim.treesitter.get_node_text, p_name_nodes[1], bufnr)
              if pn_ok and pn then
                remaining[parent:type() .. "::" .. pn] = nil
              end
            end
            parent = parent:parent()
          end
          if next(remaining) == nil then
            table.insert(matches, node)
          end
        end
      end
    end
    for child in node:iter_children() do
      search(child)
    end
  end

  search(root)

  if #matches == 1 then
    return matches[1]
  end
  return nil
end

local function score_candidate(bufnr, candidate_line, text, ctx_above, ctx_below)
  local lc = vim.fn.getbufline(bufnr, candidate_line)
  if not lc or #lc == 0 then return -1 end
  if trim(lc[1]) ~= trim(text) then return -1 end

  local total = 10

  for i, ctx_line in ipairs(ctx_above) do
    local acl = vim.fn.getbufline(bufnr, candidate_line - i)
    if acl and #acl > 0 and trim(acl[1]) == ctx_line then
      total = total + 5
    end
  end
  for i, ctx_line in ipairs(ctx_below) do
    local bcl = vim.fn.getbufline(bufnr, candidate_line + i)
    if bcl and #bcl > 0 and trim(bcl[1]) == ctx_line then
      total = total + 5
    end
  end
  return total
end

local function resolve_line(bufnr, bp)
  local saved_line = bp.line
  local text = bp._line_text
  local anchors = bp._anchors
  local offset = bp._offset
  local ctx_above = bp._ctx_above or {}
  local ctx_below = bp._ctx_below or {}

  if anchors and #anchors > 0 then
    local scope = find_scope(bufnr, anchors)
    if scope then
      local scope_start_row, _, scope_end_row = scope:range()
      local scope_start = scope_start_row + 1
      local scope_end = scope_end_row + 1

      if text then
        local best_line = nil
        local best_score = -1
        for l = scope_start, scope_end do
          local sc = score_candidate(bufnr, l, text, ctx_above, ctx_below)
          if sc > best_score then
            best_score = sc
            best_line = l
          end
        end
        if best_line and best_score >= 10 then return best_line end
      end

      if offset then
        local candidate = scope_start + offset
        if candidate >= scope_start and candidate <= scope_end then
          return candidate
        end
      end
    end
  end

  if text then
    local best_line = nil
    local best_score = -1
    local buf_lines = vim.api.nvim_buf_line_count(bufnr)
    for l = 1, buf_lines do
      local sc = score_candidate(bufnr, l, text, ctx_above, ctx_below)
      if sc > best_score then
        best_score = sc
        best_line = l
      end
    end
    if best_line and best_score >= 10 then return best_line end

    local trimmed = trim(text)
    for l = 1, buf_lines do
      local lc = vim.fn.getbufline(bufnr, l)
      if lc and #lc > 0 and trim(lc[1]) == trimmed then
        return l
      end
    end
  end

  return saved_line
end

function M.save_breakpoints(bufnr)
  if vim.bo[bufnr].modified then return end
  local ok, bp_mod = pcall(require, "dap.breakpoints")
  if not ok then return end
  local bps = bp_mod.get(bufnr)
  local data = read_json()
  local file = vim.api.nvim_buf_get_name(bufnr)
  if bps and bps[bufnr] and #bps[bufnr] > 0 then
    for _, bp in ipairs(bps[bufnr]) do
      local line = vim.fn.getbufline(bufnr, bp.line)
      bp._line_text = line and #line > 0 and line[1] or nil
      bp._anchors = get_ancestors(bufnr, bp.line)
      bp._offset = nil
      if bp._anchors and #bp._anchors > 0 then
        local scope = find_scope(bufnr, bp._anchors)
        if scope then
          local scope_start_row = select(1, scope:range())
          bp._offset = (bp.line - 1) - scope_start_row
        end
      end
      bp._ctx_above, bp._ctx_below = get_context(bufnr, bp.line)
    end
    data[file] = data[file] or {}
    data[file]["breakpoints"] = bps[bufnr]
  elseif data[file] then
    data[file]["breakpoints"] = nil
    if not next(data[file]) then data[file] = nil end
  end
  write_json(data)
end

function M.load_breakpoints(bufnr)
  local ok, bp_mod = pcall(require, "dap.breakpoints")
  if not ok then return end
  local data = read_json()
  local file = vim.api.nvim_buf_get_name(bufnr)
  local entry = data[file] and data[file]["breakpoints"]
  if not entry then return end
  for _, bp in ipairs(entry) do
    local line = resolve_line(bufnr, bp)
    bp_mod.set(bp, bufnr, line)
  end
end

function M.setup(opts)
  opts = opts or {}
  context_radius = opts.context_radius or 2
  if opts.data_path then
    data_path = opts.data_path
  end

  vim.api.nvim_create_autocmd("BufUnload", {
    group = vim.api.nvim_create_augroup("dap-persist-save", { clear = true }),
    callback = function(args) M.save_breakpoints(args.buf) end,
  })

  vim.api.nvim_create_autocmd("BufWritePost", {
    group = vim.api.nvim_create_augroup("dap-persist-save-write", { clear = true }),
    callback = function(args) M.save_breakpoints(args.buf) end,
  })

  vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile" }, {
    group = vim.api.nvim_create_augroup("dap-persist-load", { clear = true }),
    callback = function(args) M.load_breakpoints(args.buf) end,
  })
end

return M