--
-- Big thanks to @akinsho, since most of this was copied and inspired from akinsho/flutter-tools.
--
local log = require("metals.log")
local cellar = require("metals.cellar")
local commands_table = require("metals.commands").commands_table

local has_telescope, telescope = pcall(require, "telescope")

if not has_telescope then
  local msg = "Telescope must be installed to use this functionality (https://github.com/nvim-telescope/telescope.nvim)"
  log.error_and_show(msg)
end

local actions = require("telescope.actions")
local action_state = require("telescope.actions.state")
local conf = require("telescope.config").values
local entry_display = require("telescope.pickers.entry_display")
local finders = require("telescope.finders")
local previewers = require("telescope.previewers")
local previewer_utils = require("telescope.previewers.utils")
local themes = require("telescope.themes")
local pickers = require("telescope.pickers")

local function execute_command(bufnr)
  local selection = action_state.get_selected_entry(bufnr)
  actions.close(bufnr)
  if selection then
    local cmd = selection.command
    local success, msg = pcall(cmd)
    if not success then
      vim.api.nvim_notify(msg, 2, {})
    end
  end
end

local function command_entry_maker(max_width)
  local make_display = function(en)
    local displayer = entry_display.create({
      separator = " - ",
      items = {
        { width = max_width },
        { remaining = true },
      },
    })

    return displayer({
      { en.label, "Type" },
      { en.hint, "Comment" },
    })
  end

  local function create_command(cmd_id)
    return require("metals")[cmd_id]
  end

  return function(entry)
    return {
      ordinal = entry.id,
      command = create_command(entry.id),
      hint = entry.hint,
      label = entry.label,
      display = make_display,
    }
  end
end

local function get_max_width(commands)
  local max = 0
  for _, value in ipairs(commands) do
    max = #value.label > max and #value.label or max
  end
  return max
end

local function commands(opts)
  opts = opts or themes.get_dropdown({
    previewer = false,
  })

  pickers
    .new(opts, {
      prompt_title = "Metals Commands",
      finder = finders.new_table({
        results = commands_table,
        entry_maker = command_entry_maker(get_max_width(commands_table)),
      }),
      sorter = conf.generic_sorter(opts),
      attach_mappings = function(_, map)
        map("i", "<CR>", execute_command)
        map("n", "<CR>", execute_command)

        -- If the return value of `attach_mappings` is true, then the other
        -- default mappings are still applies.
        -- Return false if you don't want any other mappings applied.
        -- A return value _must_ be returned. It is an error to not return anything.
        return true
      end,
    })
    :find()
end

--- Maps a neutral cellar item to a Telescope entry.
-- @param item { fqn = string, signature = string, display = string, searchable?: string, methodName?: string, module? = string }
local function item_to_entry(item)
  return {
    value = item.fqn,
    fqn = item.fqn,
    signature = item.signature,
    display = item.display,
    methodName = item.methodName,
    -- Module the symbol was found in (nil for scala-cli / no-module projects);
    -- used by the previewer to build the correct `cellar get --module` command.
    module = item.module,
    -- Fuzzy-filter target. For method entries this is the normalized
    -- `ownerFqn methodName argTypes => returnType` form, so users can search
    -- by method name OR by `argTypes => returnType`. Falls back to the
    -- display text for type-level (non-method) entries.
    ordinal = item.searchable or item.display,
  }
end

local function make_entries(items)
  local entries = {}
  for _, item in ipairs(items) do
    entries[#entries + 1] = item_to_entry(item)
  end
  return entries
end

--- Escape a string for safe use inside a Lua pattern.
-- @param s string
-- @return string
local function pat_escape(s)
  local specials = {
    ["("] = true,
    [")"] = true,
    ["."] = true,
    ["%"] = true,
    ["+"] = true,
    ["-"] = true,
    ["*"] = true,
    ["?"] = true,
    ["["] = true,
    ["]"] = true,
    ["^"] = true,
    ["$"] = true,
  }
  local out = {}
  for i = 1, #s do
    local c = s:sub(i, i)
    out[#out + 1] = (specials[c] and ("%" .. c)) or c
  end
  return table.concat(out)
end

--- Finds the 1-based line of a method definition inside a list of source lines.
-- Matches `def <name>` (tolerating leading modifiers such as `override` /
-- `private`) where the next non-space character is `(`, `[`, `:` or a space —
-- covering parameter lists, type-parameter lists, zero-arg and return-type
-- forms. Ignores call sites because they are not preceded by `def`.
-- @param lines string[] file contents, 1-based
-- @param name string method name
-- @return integer? 1-based line number, or nil when not found
local function find_def_line(lines, name)
  if name == nil or name == "" then
    return nil
  end
  local pat = "def%s+" .. pat_escape(name) .. "%s*(.)"
  for i, line in ipairs(lines) do
    local cap = line:match(pat)
    if cap == "(" or cap == "[" or cap == ":" or cap == " " then
      return i
    end
  end
  return nil
end

--- Heuristic check that a source file actually declares a top-level type with
-- the given short name (disambiguates same-named classes in other packages).
-- @param lines string[]
-- @param short string short class/object name
-- @return boolean
local function file_defines(lines, short)
  for _, line in ipairs(lines) do
    -- Lua patterns have no alternation, so each keyword is matched separately.
    -- A leading space keeps the keyword at a word boundary; the first token
    -- after it is the declared name (handles `case class`, modifiers like
    -- `sealed`/`abstract`, type params, etc.).
    for _, kw in ipairs({ "class", "object", "trait" }) do
      local rest = line:match("%s" .. kw .. "%s+(%S+)")
      if rest ~= nil and rest:sub(1, #short) == short then
        -- Whole-name check: next char (if any) must not be a word char, so
        -- `Foo` does not match a declared `FooBar`.
        local nextc = rest:sub(#short + 1, #short + 1)
        if nextc == "" or not nextc:match("%w") then
          return true
        end
      end
    end
  end
  return false
end

--- Renders a whole source file into the preview buffer, scrolled to `line`.
-- @param bufnr integer preview buffer id
-- @param path string absolute source file path
-- @param lines string[] file contents
-- @param line? integer 1-based line to scroll to (defaults to top)
local function render_source(bufnr, path, lines, line)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.api.nvim_buf_set_name(bufnr, path)
  vim.bo[bufnr].filetype = "scala"
  vim.bo[bufnr].syntax = "on"
  local target = math.min(line or 1, #lines)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_get_buf(win) == bufnr then
      pcall(vim.api.nvim_win_set_cursor, win, { target, 0 })
      break
    end
  end
end

--- Renders the `cellar get <fqn>` summary into the preview buffer (fallback
-- for dependency symbols and whenever no readable source file is available).
-- @param entry table telescope entry (fqn + module)
-- @param bufnr integer preview buffer id
local function render_cellar_get(entry, bufnr)
  local cmd = { "cellar", "get", entry.fqn }
  vim.list_extend(cmd, cellar.module_args(entry.module))
  previewer_utils.job_maker(cmd, bufnr, {
    callback = function(bnr)
      previewer_utils.highlighter(bnr, "scala")
    end,
  })
end

--- Locates the on-disk source for a symbol's owning class and the line of a
-- method, via the Metals LSP `workspace/symbol` request. When the symbol is a
-- project type (or a dependency Metals has indexed to a readable file) the
-- file is returned; otherwise `on_done(nil, nil, nil)` is called so the caller
-- can fall back to the `cellar get` summary.
-- @param client table an LSP client
-- @param fqn string owning type fully-qualified name
-- @param methodName? string method to scroll to
-- @param on_done fun(path: string?, lines: string[]?, method_line: integer?)
local function locate_source_via_lsp(client, fqn, methodName, on_done)
  local short = fqn:match("([^.]+)$") or fqn
  client:request("workspace/symbol", { query = short }, function(err, symbols)
    if err ~= nil or type(symbols) ~= "table" then
      on_done(nil, nil, nil)
      return
    end
    -- Unique candidate files, in result order.
    local seen = {}
    local candidates = {}
    for _, sym in ipairs(symbols) do
      local loc = sym and sym.location
      if loc ~= nil and loc.uri ~= nil and sym.name == short and seen[loc.uri] == nil then
        seen[loc.uri] = true
        candidates[#candidates + 1] = loc.uri
      end
    end
    local idx = 0
    local function try_next()
      idx = idx + 1
      if idx > #candidates then
        on_done(nil, nil, nil)
        return
      end
      local ok, fname = pcall(vim.uri_to_fname, candidates[idx])
      if not ok or fname == nil or not vim.fn.filereadable(fname) then
        try_next()
        return
      end
      local lines = vim.fn.readfile(fname)
      if not file_defines(lines, short) then
        try_next()
        return
      end
      on_done(fname, lines, find_def_line(lines, methodName))
    end
    try_next()
  end)
end

--- Hybrid previewer: shows the actual source file (scrolled to the method) for
-- project symbols that the Metals LSP can resolve to a readable file, and falls
-- back to the `cellar get` signature summary otherwise. Each entry carries the
-- module its symbol was found in (`.module`), so the fallback `--module` flag
-- is correct even in a merged multi-module corpus.
local function cellar_previewer()
  local function entry_key(entry)
    return entry.fqn .. "#" .. (entry.methodName or "")
  end

  return previewers.new_buffer_previewer({
    title = "Cellar",
    get_buffer_by_name = function(_, entry)
      return entry_key(entry)
    end,
    define_preview = function(self, entry, _)
      local bufnr = self.state.bufnr
      local key = entry_key(entry)
      -- telescope sets state.bufname to the key of the entry it is previewing;
      -- a mismatch means this render is stale (the user scrolled on).
      if self.state.bufname ~= key then
        return
      end

      local client = vim.lsp.get_clients({ name = "metals" })[1] or vim.lsp.get_clients()[1]
      if client == nil then
        render_cellar_get(entry, bufnr)
        return
      end

      locate_source_via_lsp(client, entry.fqn, entry.methodName, function(fname, lines, method_line)
        -- Stale-response guard: only paint if the user is still on this entry.
        if self.state.bufname ~= key then
          return
        end
        if fname ~= nil and lines ~= nil then
          render_source(bufnr, fname, lines, method_line)
        else
          render_cellar_get(entry, bufnr)
        end
      end)
    end,
  })
end

--- Opens the Cellar signature picker.
local function signatures()
  if not cellar.available() then
    log.warn_and_show(
      "The `cellar` CLI is not on your PATH, so the Cellar signature picker cannot run. See https://github.com/VirtusLab/cellar to install it."
    )
    return
  end

  local settings = cellar.settings()
  if not settings.enabled then
    log.warn_and_show("The Cellar signature picker is disabled. Set `cellar.enabled` to true to use it.")
    return
  end

  cellar.fetch_corpus(function(items, err)
    if err ~= nil then
      log.warn_and_show(err)
      return
    end

    pickers
      .new({}, {
        prompt_title = "Cellar Signatures",
        finder = finders.new_table({
          results = make_entries(items),
          -- Passthrough: our entries already carry value/display/ordinal.
          -- Without this, the default entry maker wraps each table and the
          -- ordinal becomes the table itself, which breaks fzy filtering.
          entry_maker = function(entry)
            return entry
          end,
        }),
        previewer = cellar_previewer(),
        sorter = conf.generic_sorter({}),
        attach_mappings = function(_, map)
          local function confirm(prompt_bufnr)
            local entry = action_state.get_selected_entry()
            actions.close(prompt_bufnr)
            if entry then
              cellar.select({
                fqn = entry.fqn,
                signature = entry.signature,
                display = entry.display,
                methodName = entry.methodName,
                module = entry.module,
              })
            end
          end
          map("i", "<CR>", confirm)
          map("n", "<CR>", confirm)
          return true
        end,
      })
      :find()
  end)
end

return telescope.register_extension({
  exports = {
    commands = commands,
    signatures = signatures,
  },
})
