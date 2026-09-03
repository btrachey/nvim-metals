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

--- Buffer previewer running `cellar get <fqn>`, cached per symbol.
-- Each entry carries the module its symbol was found in (`.module`), so the
-- preview uses the correct `--module` even in a merged multi-module corpus.
local function cellar_previewer()
  return previewers.new_buffer_previewer({
    title = "Cellar Get",
    get_buffer_by_name = function(_, entry)
      return entry.fqn
    end,
    define_preview = function(self, entry, _)
      local bufnr = self.state.bufnr
      -- self.state.bufname is the previously previewed symbol; the named
      -- buffer is reused without clearing, so skip already-loaded symbols.
      if self.state.bufname ~= entry.fqn then
        local cmd = { "cellar", "get", entry.fqn }
        vim.list_extend(cmd, cellar.module_args(entry.module))
        previewer_utils.job_maker(cmd, bufnr, {
          callback = function(bnr)
            previewer_utils.highlighter(bnr, "scala")
          end,
        })
      end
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
