--- Cellar signature picker core (picker-agnostic).
-- Shells out to the external `cellar` CLI to fetch the current project's
-- symbol corpus, offers the telemetry-consent flow, and applies a
-- selection (short name + import) to the current buffer.
--
-- Neutral item shape: { fqn = string, signature = string, display = string }
-- where display is the raw cellar line "fqn — signature".

local api = vim.api
local log = require("metals.log")
local util = require("metals.util")
local path_mod = require("metals.path")

local M = {}

local defaults = {
  enabled = true,
  searchLimit = 25000,
  cacheTtl = 300,
  timeout = 180000,
  -- Explicit module override (optional). When set, this value is used
  -- verbatim instead of auto-detecting from the project.
  module = nil,
  -- When true, the picker expands every type into its methods via `cellar get`
  -- so you can search by method name or signature (`argTypes => returnType`).
  -- First build is slow (one `cellar get` per unique type); results are cached
  -- to disk for `cacheTtlDays` so it only happens once. Set false for the
  -- fast type-only picker.
  methodIndex = true,
  -- Max concurrent `cellar get` invocations when building the method index.
  concurrency = 10,
  -- How many days to keep the on-disk method-index cache before rebuilding.
  cacheTtlDays = 1,
  -- When true, surface build progress through Neovim's LSP progress channel
  -- (the same `$/progress` mechanism Metals' own LSP progress uses): milestone
  -- `begin`/`end` events are pushed onto the LSP client's progress ring buffer
  -- (|vim.lsp.status()|) and `begin`/`report`/`end` events are emitted to the
  -- |LspProgress| autocmd for any subscriber. Set false to keep the build silent.
  progress = true,
}

local corpus = {
  items = nil,
  fetched_at = 0,
  key = nil,
  pending = {},
}
local inflight = {}

--- Returns the effective cellar settings.
-- Per-key defaults so a partial user table works, and the config cache is
-- never required (works before the Metals server has initialized).
function M.settings()
  local cellar = vim.g.nvim_metals and vim.g.nvim_metals.cellar or nil
  if type(cellar) ~= "table" then
    cellar = {}
  end
  local out = {}
  for k, v in pairs(defaults) do
    -- `== nil` check (not `or`) so explicit `false`/`0` user values stick.
    out[k] = (cellar[k] == nil) and v or cellar[k]
  end
  return out
end

--- @return boolean whether the `cellar` executable is on PATH.
function M.available()
  return util.has_bins("cellar")
end

local function escape_pattern(s)
  return (s:gsub("%.", "%%."))
end

--- Trims leading/trailing whitespace.
-- @param s string
-- @return string
local function trim(s)
  return (s:match("^%s*(.-)%s*$"))
end

--- Finds the index of the first `(` at `[]`-depth 0, starting at `startIdx`.
-- Skips past type-parameter groups like `[F[_]]` so we land on the first
-- real parameter list.
-- @param s string
-- @param startIdx integer
-- @return integer|nil
local function find_first_paren_at_top(s, startIdx)
  local depth = 0
  for i = startIdx, #s do
    local c = s:sub(i, i)
    if c == "[" then
      depth = depth + 1
    elseif c == "]" then
      depth = depth - 1
    elseif c == "(" and depth == 0 then
      return i
    end
  end
  return nil
end

--- Finds the index of the matching `)` for the `(` at `openIdx`.
-- @param s string
-- @param openIdx integer index of an opening paren
-- @return integer|nil
local function find_matching_paren(s, openIdx)
  local depth = 0
  for i = openIdx, #s do
    local c = s:sub(i, i)
    if c == "(" then
      depth = depth + 1
    elseif c == ")" then
      depth = depth - 1
      if depth == 0 then
        return i
      end
    end
  end
  return nil
end

--- Splits `s` on `sep` occurring at depth 0 (not inside ()/[]/{}).
-- @param s string
-- @return string[]
local function split_top_level(s, sep)
  local parts = {}
  local pdepth, bdepth, cdepth = 0, 0, 0
  local start = 1
  for i = 1, #s do
    local c = s:sub(i, i)
    if c == "(" then
      pdepth = pdepth + 1
    elseif c == ")" then
      pdepth = pdepth - 1
    elseif c == "[" then
      bdepth = bdepth + 1
    elseif c == "]" then
      bdepth = bdepth - 1
    elseif c == "{" then
      cdepth = cdepth + 1
    elseif c == "}" then
      cdepth = cdepth - 1
    elseif c == sep and pdepth == 0 and bdepth == 0 and cdepth == 0 then
      parts[#parts + 1] = s:sub(start, i - 1)
      start = i + 1
    end
  end
  parts[#parts + 1] = s:sub(start)
  return parts
end

--- Extracts the type from a single parameter declaration like `name: Type`.
-- Cuts off a top-level default value (` = ...`) and a trailing vararg `*`.
-- @param part string
-- @return string|nil
local function param_type(part)
  local pdepth, bdepth, cdepth = 0, 0, 0
  for i = 1, #part do
    local c = part:sub(i, i)
    if c == "(" then
      pdepth = pdepth + 1
    elseif c == ")" then
      pdepth = pdepth - 1
    elseif c == "[" then
      bdepth = bdepth + 1
    elseif c == "]" then
      bdepth = bdepth - 1
    elseif c == "{" then
      cdepth = cdepth + 1
    elseif c == "}" then
      cdepth = cdepth - 1
    elseif c == ":" and pdepth == 0 and bdepth == 0 and cdepth == 0 then
      local ty = part:sub(i + 1)
      -- cut at the first top-level `=` (a default value)
      local dp, bp, cp = 0, 0, 0
      for j = 1, #ty do
        local ch = ty:sub(j, j)
        if ch == "(" then
          dp = dp + 1
        elseif ch == ")" then
          dp = dp - 1
        elseif ch == "[" then
          bp = bp + 1
        elseif ch == "]" then
          bp = bp - 1
        elseif ch == "{" then
          cp = cp + 1
        elseif ch == "}" then
          cp = cp - 1
        elseif ch == "=" and dp == 0 and bp == 0 and cp == 0 then
          ty = ty:sub(1, j - 1)
          break
        end
      end
      ty = trim(ty)
      ty = (ty:match("^(.*)%*$") or ty)
      return trim(ty)
    end
  end
  return nil
end

--- Finds the index of the last `)` at top level (balanced across () and []).
-- This is the close of the final parameter/using list, just before the
-- return type.
-- @param s string
-- @return integer|nil
local function last_top_level_close_paren(s)
  local pdepth, bdepth = 0, 0
  local last = nil
  for i = 1, #s do
    local c = s:sub(i, i)
    if c == "(" then
      pdepth = pdepth + 1
    elseif c == ")" then
      pdepth = pdepth - 1
      if pdepth == 0 and bdepth == 0 then
        last = i
      end
    elseif c == "[" then
      bdepth = bdepth + 1
    elseif c == "]" then
      bdepth = bdepth - 1
    end
  end
  return last
end

--- Finds the index of the first top-level `:` (not inside ()/[]/{}).
-- @param s string
-- @return integer|nil
local function find_first_top_level_colon(s)
  local pdepth, bdepth, cdepth = 0, 0, 0
  for i = 1, #s do
    local c = s:sub(i, i)
    if c == "(" then
      pdepth = pdepth + 1
    elseif c == ")" then
      pdepth = pdepth - 1
    elseif c == "[" then
      bdepth = bdepth + 1
    elseif c == "]" then
      bdepth = bdepth - 1
    elseif c == "{" then
      cdepth = cdepth + 1
    elseif c == "}" then
      cdepth = cdepth - 1
    elseif c == ":" and pdepth == 0 and bdepth == 0 and cdepth == 0 then
      return i
    end
  end
  return nil
end

--- Parses a `cellar get` `def` member line into method fields.
-- The returned signature text uses the user-facing `args => return` form:
-- the primary (first) parameter list's types joined by ", ", then "=>",
-- then the return type. Type parameters `[F]` and implicit/using clauses
-- are intentionally excluded so the searchable text matches what a user
-- types.
-- @param line string a member line starting with `def `
-- @param ownerFqn string fully-qualified name of the owning type
-- @return table|nil { methodName, signature, argTypes, returnType }
function M.parse_method_signature(line, ownerFqn)
  local rest = line:match("^%s*def%s+(.*)$")
  if rest == nil then
    return nil
  end
  -- Method name runs from the start of `rest` to the first `(`, `[`, `:`,
  -- or whitespace. Scanning char-by-char (rather than a Lua char-class
  -- pattern) avoids the `\[` string-escape gotcha and handles symbolic names
  -- like `+`, `<init>`, and `apply`.
  local delimIdx = nil
  for i = 1, #rest do
    local c = rest:sub(i, i)
    if c == "(" or c == "[" or c == ":" or c == " " or c == "\t" then
      delimIdx = i
      break
    end
  end
  local name = delimIdx ~= nil and rest:sub(1, delimIdx - 1) or rest
  if name == "" then
    return nil
  end

  local paren = find_first_paren_at_top(rest, 1)
  local argTypes
  if paren ~= nil then
    local close = find_matching_paren(rest, paren)
    if close ~= nil then
      local inner = rest:sub(paren + 1, close - 1)
      local types = {}
      for _, part in ipairs(split_top_level(inner, ",")) do
        local ty = param_type(part)
        if ty ~= nil and ty ~= "" then
          types[#types + 1] = ty
        end
      end
      argTypes = table.concat(types, ", ")
    end
  end

  local retStart
  local lastClose = last_top_level_close_paren(rest)
  if lastClose ~= nil then
    retStart = lastClose + 1
  else
    local colon = find_first_top_level_colon(rest)
    retStart = (colon ~= nil) and (colon + 1) or nil
  end

  local returnType = ""
  if retStart ~= nil then
    local rt = rest:sub(retStart)
    rt = (rt:match("^:*(.*)$") or rt)
    returnType = trim(rt)
  end

  local sig = name
  if argTypes ~= nil and argTypes ~= "" then
    sig = sig .. " " .. argTypes .. " => " .. returnType
  else
    sig = sig .. " " .. returnType
  end

  return {
    methodName = name,
    signature = sig,
    argTypes = argTypes or "",
    returnType = returnType,
    ownerFqn = ownerFqn,
  }
end

--- Extracts the short (last) segment of a fully-qualified name.
-- @param fqn string
-- @return string
local function short_name(fqn)
  local last = fqn:match("([^%.]+)$")
  return last or fqn
end

--- Splits a cellar search line "FQN — signature" into its parts.
-- @param line string
-- @return fqn? string, signature? string
function M.parse_search_line(line)
  local fqn, sig = line:match("^(%S+)%s*—%s*(.*)$")
  if fqn == nil then
    return nil, nil
  end
  return fqn, sig
end

--- Builds neutral picker items from raw cellar search output lines.
-- @param lines string[]
-- @return items { fqn = string, signature = string, display = string }[]
function M.make_items(lines)
  local items = {}
  local seen = {}
  for _, line in ipairs(lines) do
    local fqn, sig = M.parse_search_line(line)
    if fqn ~= nil and not seen[fqn] then
      seen[fqn] = true
      items[#items + 1] = {
        fqn = fqn,
        signature = sig,
        display = line,
      }
    end
  end
  return items
end

--- Merges the item lists produced by per-module searches into one corpus,
-- deduping by FQN (first occurrence wins): shared dependencies appear on
-- every module's classpath, so the same symbol would otherwise show up
-- once per module.
-- @param items { fqn = string, signature = string, display = string, module? = string }[]
-- @return { fqn = string, signature = string, display = string, module? = string }[]
function M.merge_corpus(items)
  local out = {}
  local seen = {}
  for _, item in ipairs(items) do
    if item.fqn ~= nil and seen[item.fqn] == nil then
      seen[item.fqn] = true
      out[#out + 1] = item
    end
  end
  return out
end

--- Parses `cellar get <fqn>` stdout and extracts the `def` members from the
-- `**Members:**` and `**Companion members:**` sections into neutral method
-- items. Both sections share the owner FQN for import purposes (in Scala a
-- single `import` binds both the type and its companion object).
-- @param output string raw `cellar get` stdout
-- @param ownerFqn string the type whose members we are reading
-- @param module? string build module (tagged onto each item)
-- @return { fqn, signature, display, searchable, methodName, ownerShort, module? }[]
function M.parse_members_block(output, ownerFqn, module)
  local lines = vim.split(output, "\n", { plain = true })
  local items = {}
  local inMemberSection = false
  local inBlock = false
  for _, line in ipairs(lines) do
    local header = line:match("^%*%*(.-):%*%*")
    if header ~= nil then
      inMemberSection = (header:lower():find("member") ~= nil)
      inBlock = false
    elseif line:match("^```") then
      inBlock = not inBlock
    elseif inMemberSection and inBlock then
      if line:match("^%s*def%s") then
        local sig = M.parse_method_signature(line, ownerFqn)
        if sig ~= nil then
          items[#items + 1] = {
            fqn = ownerFqn,
            ownerShort = short_name(ownerFqn),
            methodName = sig.methodName,
            signature = sig.signature,
            display = short_name(ownerFqn) .. "." .. sig.signature,
            searchable = ownerFqn .. " " .. sig.signature,
            module = module,
          }
        end
      end
    end
  end
  return items
end

--- @param body string decoded JSON stdout
-- @return boolean, options? { label, description, command }[]
function M.is_consent_request(body)
  local ok, doc = pcall(vim.fn.json_decode, body)
  if not ok or type(doc) ~= "table" or doc.status ~= "needs_input" then
    return false
  end
  if type(doc.options) ~= "table" or #doc.options == 0 then
    return false
  end
  return true, doc.options
end

--- Extracts the 4 choice strings (labels) from cellar consent options.
-- @param options { label, description, command }[]
-- @return string[]
function M.consent_options(options)
  local labels = {}
  for _, o in ipairs(options) do
    labels[#labels + 1] = o.label
  end
  return labels
end

--- Asks the user which telemetry option to accept; runs the chosen
-- ungated `cellar telemetry ...` command.
-- @param options { label, description, command }[]
-- @param on_done fun(answered: boolean)
function M.ask_for_consent(options, on_done)
  vim.ui.select(options, {
    prompt = "Cellar telemetry consent:",
    format_item = function(o)
      return string.format("%s — %s", o.label, o.description)
    end,
  }, function(choice)
    if choice == nil then
      on_done(false)
      return
    end
    local index = vim.list_index(options, choice)
    vim.system(options[index].command, { cwd = vim.fn.getcwd() }):wait()
    on_done(true)
  end)
end

--- CLI args for the `--module` flag on `cellar` invocations.
-- Mill projects (and multi-module sbt builds) require `--module <name>`;
-- without it cellar errors with "--module is required for Mill projects".
-- @param module? string resolved build module name
-- @return string[] empty table, or `{ "--module", name }`.
function M.module_args(module)
  if module ~= nil and module ~= "" then
    return { "--module", module }
  end
  return {}
end

--- Builds the `cellar search` command for the symbol corpus.
-- Exposed for testing; the real invocation happens in `run_cellar_search`.
-- @param settings table effective cellar settings
-- @param module? string resolved build module name (nil = no --module flag)
-- @return string[]
function M.build_search_cmd(settings, module)
  local cmd = { "cellar", "search", "", "--limit", tostring(settings.searchLimit) }
  vim.list_extend(cmd, M.module_args(module))
  return cmd
end

--- Builds a `cellar get <fqn>` command for one type (used to read its members).
-- @param fqn string fully-qualified type name
-- @param module? string resolved build module name (nil = no --module flag)
-- @return string[]
function M.build_get_cmd(fqn, module)
  local cmd = { "cellar", "get", fqn }
  vim.list_extend(cmd, M.module_args(module))
  return cmd
end

--- Memoized cellar version string, used to key the on-disk method cache so a
-- cellar upgrade invalidates it.
local cellar_version = nil

--- @return string a stable cellar version token (falls back to `unknown`).
function M.cellar_version()
  if cellar_version ~= nil then
    return cellar_version
  end
  local out = vim.fn.system({ "cellar", "--version" })
  out = (out or ""):match("^%s*(.-)%s*$")
  cellar_version = (out ~= "" and out) or "unknown"
  return cellar_version
end

local function normalize_path(p)
  return (p:gsub("\\", "/"))
end

--- On-disk method-index cache directory.
-- @return string
local function cache_dir()
  return path_mod.join(util.nvim_metals_cache_dir, "cellar-methods")
end

--- Builds a stable cache file path from the cellar version, project root, and
-- resolved module list. Any change to the cellar version, the directory
-- cellar runs from, or the module set yields a distinct cache file.
-- @param root string project root (or cwd when none detected)
-- @param modules string[] resolved modules (empty for no --module)
-- @return string absolute path to the JSON cache file
function M.cache_path(root, modules)
  local key = M.cellar_version() .. "|" .. normalize_path(root) .. "|" .. table.concat(modules, ",")
  local h = vim.fn.sha256(key)
  return cache_dir() .. "/" .. h .. ".json"
end

--- Loads a method-index cache from disk if it exists and is fresh.
-- @param path string cache file path
-- @param ttlDays number max age in days
-- @return table|nil { items, fetchedAt } or nil when absent/expired
function M.load_disk_cache(path, ttlDays)
  -- getftime() returns last-modified time in seconds, or -1 when the file is
  -- missing/unreadable. (vim.loop.fs_stat().mtime is a {sec,nsec} table, not
  -- a number, so it can't be used in arithmetic directly.)
  local mtime = vim.fn.getftime(path)
  if mtime < 0 then
    return nil
  end
  local ageDays = (os.time() - mtime) / 86400
  if ageDays > ttlDays then
    return nil
  end
  local content = io.open(path, "r")
  if content == nil then
    return nil
  end
  local raw = content:read("*a") or ""
  content:close()
  if raw == "" then
    return nil
  end
  local ok, doc = pcall(vim.fn.json_decode, raw)
  if not ok or type(doc) ~= "table" or type(doc.items) ~= "table" then
    return nil
  end
  return { items = doc.items, fetchedAt = tonumber(doc.fetchedAt) or 0 }
end

--- Writes the method-index cache to disk.
-- @param path string cache file path
-- @param items table[]
function M.write_disk_cache(path, items)
  local dir = (path:match("^(.*)/%S+$")) or cache_dir()
  if not path_mod.exists(dir) then
    path_mod.mkdir(dir, { parents = true })
  end
  local fp = io.open(path, "w")
  if fp == nil then
    return
  end
  local ok, err = pcall(function()
    fp:write(vim.fn.json_encode({ items = items, fetchedAt = os.time() }))
  end)
  fp:close()
  if not ok then
    (require("metals.log")).warn("Cellar method cache write failed: " .. tostring(err))
  end
end

--- Detects the Scala build tool by looking for build markers, reusing the
-- same root-detection helper the rest of the plugin uses.
-- @param start_path string file or directory to start walking up from
--   (empty string = current working directory)
-- @return tool? string, root? string
--   tool is "mill" | "sbt" | "scala-cli" (or nil when no marker was found);
--   root is the detected project root directory.
function M.detect_build_tool(start_path)
  local rootdir = require("metals.rootdir")
  local mpath = require("metals.path")
  local start = (start_path ~= nil and start_path ~= "") and start_path or vim.fn.getcwd()
  local nesting = (vim.g.nvim_metals and vim.g.nvim_metals.find_root_dir_max_project_nesting) or 1
  local root = rootdir.find_root_dir({
    "build.mill",
    "build.sc",
    "build.sbt",
    "project/build.properties",
    "project.scala",
    ".scala-build",
  }, start, nesting)
  if root == nil then
    return nil, nil
  end
  if mpath.exists(mpath.join(root, "build.mill")) or mpath.exists(mpath.join(root, "build.sc")) then
    return "mill", root
  elseif
    mpath.exists(mpath.join(root, "build.sbt")) or mpath.exists(mpath.join(root, "project", "build.properties"))
  then
    return "sbt", root
  elseif mpath.exists(mpath.join(root, "project.scala")) or mpath.exists(mpath.join(root, ".scala-build")) then
    return "scala-cli", root
  end
  return nil, root
end

--- Infers the build module that owns `file_path` from its location relative
-- to the project root.
--
-- Relies on the conventional source layout used by Mill and sbt, where each
-- module's sources live under `<root>/<module-dir>/src/...`. For nested
-- Mill modules (`object a { object b }`) the module directory is
-- `<root>/a/b/` and the module name is `a.b`, so directory segments are
-- joined with `.`.
-- @param targets string[]? known build target names, used for validation;
--   nil = accept the inferred candidate without validation
-- @param root string project root directory
-- @param file_path string absolute file path
-- @return string|nil inferred module name, or nil when it cannot be
--   determined (no `src/` in the path, file directly under the root or
--   outside it, or the candidate is not among `targets`).
function M.infer_module(targets, root, file_path)
  if file_path == nil or file_path == "" or root == nil or root == "" then
    return nil
  end
  local norm_root = normalize_path(root)
  local norm_file = normalize_path(file_path)
  local prefix = norm_root
  if not prefix:match("/$") then
    prefix = prefix .. "/"
  end
  local rel = norm_file:match("^" .. (prefix:gsub("%.", "%%.")) .. "(.*)$")
  if rel == nil then
    return nil
  end
  -- Drop the file name itself: only directory segments can make up a module
  -- path. A file directly under the root (e.g. `build.mill`) has no module.
  local dir = rel:match("^(.*)/[^/]+$")
  if dir == nil then
    return nil
  end
  -- The module name is the path segments before the first `src` directory.
  local segments = {}
  for seg in dir:gmatch("[^/]+") do
    if seg == "src" then
      break
    end
    segments[#segments + 1] = seg
  end
  if #segments == 0 then
    return nil
  end
  local candidate = table.concat(segments, ".")
  if targets == nil or vim.tbl_contains(targets, candidate) then
    return candidate
  end
  return nil
end

--- Lists the workspace's build target names via Metals' LSP command
-- `metals.list-build-targets`. For Mill these are the dotted module names
-- (e.g. "api", "nested.inner"); for sbt, the project names. These are the
-- same values `cellar --module` expects.
-- @param cb fun(targets: string[]? | nil, err: string? | nil)
function M.list_build_targets(cb)
  local id = util.find_metals_client_id()
  local client = id ~= nil and vim.lsp.get_client_by_id(id) or nil
  if client == nil then
    cb(nil, "Metals LSP client not found; cannot list build targets.")
    return
  end
  client:request("workspace/executeCommand", { command = "metals.list-build-targets" }, function(err, result)
    if err ~= nil then
      cb(nil, "Could not list build targets: " .. tostring(err))
      return
    end
    if type(result) ~= "table" then
      cb(nil, "Could not list build targets: empty response.")
      return
    end
    local targets = {}
    for _, t in ipairs(result) do
      if type(t) == "string" then
        targets[#targets + 1] = t
      end
    end
    cb(targets, nil)
  end)
end

local function prompt_for_module_input(tool, cb)
  vim.ui.input({
    prompt = ("Enter the %s build module for the Cellar signature picker: "):format(tool),
  }, function(input)
    if input == nil or input == "" then
      cb(
        nil,
        ("Cellar requires a build module for %s projects. Set nvim_metals.cellar.module or retry and type a name."):format(
          tool
        )
      )
    else
      cb(input, nil)
    end
  end)
end

--- Resolves the build module(s) to pass to `cellar --module` for the current
-- context.
--
-- Resolution order:
--   1. `nvim_metals.cellar.module` (explicit user setting) -> that module only
--   2. inferred from the current file's path (validated against Metals'
--      build targets when available) -> that module only
--   3. otherwise every build target from Metals: the corpus is fetched for
--      each module and the results are merged, so the user never has to
--      pick a module
--   4. when the LSP is unavailable and the file's module cannot be inferred,
--      the user is asked to type a module name by hand
--
-- scala-cli (and unknown build tools) never get a module: cellar rejects
-- `--module` for scala-cli and auto-detects the build tool itself.
-- @param settings table effective cellar settings
-- @param cb fun(modules: string[]? | nil, err: string? | nil)
--   `modules` is an empty table when no `--module` flag should be passed.
function M.resolve_modules(settings, cb)
  if settings.module ~= nil and settings.module ~= "" then
    cb({ settings.module }, nil)
    return
  end

  local buf_name = api.nvim_buf_get_name(api.nvim_get_current_buf())
  local tool, root = M.detect_build_tool(buf_name)
  if tool ~= "mill" and tool ~= "sbt" then
    -- scala-cli / unknown: no module flag (see docstring).
    cb({}, nil)
    return
  end

  M.list_build_targets(function(targets, err)
    -- On LSP failure `targets` is nil, so `infer_module` falls back to the
    -- unvalidated path heuristic.
    local inferred = M.infer_module(targets, root, buf_name)
    if inferred ~= nil then
      cb({ inferred }, nil)
      return
    end

    if err == nil and targets ~= nil and #targets > 0 then
      -- Multi-module build and the current file's module cannot be
      -- determined: search every module and merge the results instead of
      -- asking the user to pick one.
      cb(targets, nil)
      return
    end

    -- LSP unavailable or returned nothing: ask for a module name by hand,
    -- since this project requires one and there is no target list to fan out.
    prompt_for_module_input(tool, function(input, perr)
      if perr == nil and input ~= nil then
        cb({ input }, nil)
      else
        cb(nil, perr)
      end
    end)
  end)
end

-- Telemetry consent is a one-time, machine-wide thing, but a multi-module
-- corpus fetch fans out several `cellar search` calls in parallel. Without
-- this guard each of them could hit the consent gate and pop its own prompt.
-- `in_progress` marks the search that owns the prompt; the others queue in
-- `waiters` and are settled by that flow's answer.
local consent_state = { in_progress = false, waiting = {} }

local CONSENT_DECLINED =
  "Cellar signature picker: telemetry consent was declined; run `cellar search` in a terminal once to accept it."
local CONSENT_STILL_GATED =
  "Cellar signature picker: cellar is still asking for telemetry consent after the consent command; run `cellar search` in a terminal once to accept it, then retry."

local function run_cellar_search(settings, module, on_done, retried)
  local cmd = M.build_search_cmd(settings, module)
  vim.system(cmd, { timeout = settings.timeout }, function(job)
    -- `vim.system` callbacks run in a *fast event* context where Vimscript
    -- functions (e.g. `vim.fn.json_decode`) are unavailable, so defer the
    -- handling to the main loop. The job table holds plain values, safe to
    -- capture across the tick.
    vim.schedule(function()
      -- Wrap so `on_done` is *always* called — if it is not, that module's
      -- inflight flag stays set and every future `fetch_corpus` for that
      -- module set hangs.
      local ok, err = pcall(function()
        if job.code == 0 then
          -- `job.stdout` is the raw output *string* in nvim ≥ 0.11 (no
          -- `get_stdout_lines` on the callback's job table), so split it into
          -- lines here; `parse_search_line` skips the empty trailing element.
          on_done(M.make_items(vim.split(job.stdout, "\n", { plain = true })), nil)
          return
        end

        if job.code == 2 then
          local is_consent, options = M.is_consent_request(job.stdout)
          if is_consent then
            if retried then
              -- exactly one retry: cellar is still gated after consent, so
              -- stop instead of re-prompting indefinitely
              on_done(nil, CONSENT_STILL_GATED)
              return
            end
            if consent_state.in_progress then
              -- A sibling search already owns the consent prompt; queue this
              -- one and let that flow settle it, so the user sees one prompt.
              consent_state.waiting[#consent_state.waiting + 1] = function(answered)
                if answered then
                  run_cellar_search(settings, module, on_done, true)
                else
                  on_done(nil, CONSENT_DECLINED)
                end
              end
              return
            end
            consent_state.in_progress = true
            M.ask_for_consent(options, function(answered)
              local waiters = consent_state.waiting
              consent_state.waiting = {}
              consent_state.in_progress = false
              if answered then
                -- one retry after consent
                run_cellar_search(settings, module, on_done, true)
              else
                on_done(nil, CONSENT_DECLINED)
              end
              for _, settle in ipairs(waiters) do
                settle(answered)
              end
            end)
            return
          end
        end

        -- `job.code` is nil when the process was killed by a signal
        -- (e.g. the `timeout` kill), so do not concatenate it raw.
        local code = job.code or ("signal " .. tostring(job.signal))
        on_done(nil, "Cellar signature picker: cellar exited with " .. code .. ":\n" .. job.stderr)
      end)
      if not ok then
        on_done(nil, "Cellar signature picker: internal error: " .. tostring(err))
      end
    end)
  end)
end

--- Runs a single `cellar get <fqn>` and parses its members into method items.
-- Telemetry consent is expected to have been settled by the initial
-- `cellar search`; a residual exit-2 here is treated as a plain error rather
-- than re-prompted (the consent flow lives in `run_cellar_search`).
-- @param settings table effective cellar settings
-- @param fqn string fully-qualified type name
-- @param module? string resolved build module name (nil = no --module flag)
-- @param on_done fun(items: table[]? | nil, err: string? | nil)
local function run_cellar_get(settings, fqn, module, on_done)
  local cmd = M.build_get_cmd(fqn, module)
  vim.system(cmd, { timeout = settings.timeout }, function(job)
    vim.schedule(function()
      local ok, err = pcall(function()
        if job.code == 0 then
          -- Unknown symbols exit 0 with a "not found" message; the parser
          -- yields no `def` lines for that, so this is a clean no-op.
          on_done(M.parse_members_block(job.stdout, fqn, module), nil)
          return
        end
        local code = job.code or ("signal " .. tostring(job.signal))
        on_done(nil, ("cellar get %s exited %s: %s"):format(fqn, code, tostring(job.stderr or "")))
      end)
      if not ok then
        on_done(nil, "Cellar signature picker: internal error: " .. tostring(err))
      end
    end)
  end)
end

--- Runs `worker(item, cb)` over `items` with at most `concurrency` in flight,
-- no ordering guarantee; calls `on_done` exactly once when every item has
-- settled. The worker's callback is invoked exactly once per item.
-- @param items any[]
-- @param concurrency integer
-- @param worker fun(item: any, cb: fun(): void)
-- @param on_done fun(): void
local function bounded_map(items, concurrency, worker, on_done)
  local total = #items
  if total == 0 then
    on_done()
    return
  end
  local index = 1
  local inFlight = 0
  local settled = 0

  local function start_next()
    while inFlight < concurrency and index <= total do
      local item = items[index]
      index = index + 1
      inFlight = inFlight + 1
      worker(item, function()
        inFlight = inFlight - 1
        settled = settled + 1
        if settled == total then
          on_done()
        else
          start_next()
        end
      end)
    end
  end
  start_next()
end

-- Runs `cellar search` for each resolved module in parallel, tags each
-- result item with the module it came from, and merges the results.
-- Partial failures degrade to the successes (logged); total failure reports
-- the first error.
-- @param settings table effective cellar settings
-- @param modules string[] resolved modules; empty = no `--module` flag
-- @param on_done fun(items: { fqn: string, signature: string, display: string, module?: string }[]? | nil, err: string? | nil)
local function search_modules(settings, modules, on_done)
  if #modules == 0 then
    run_cellar_search(settings, nil, on_done)
    return
  end

  local total = #modules
  local remaining = total
  local all_items = {}
  local failures = {}

  for _, module in ipairs(modules) do
    run_cellar_search(settings, module, function(items, err)
      if err == nil then
        for _, item in ipairs(items) do
          item.module = module
        end
        vim.list_extend(all_items, items)
      else
        failures[#failures + 1] = err
      end
      remaining = remaining - 1
      if remaining == 0 then
        if #failures == total then
          on_done(nil, failures[1])
        else
          if #failures > 0 then
            log.warn(
              "Cellar signature picker: "
                .. #failures
                .. " of "
                .. total
                .. " module searches failed:\n"
                .. table.concat(failures, "\n")
            )
          end
          on_done(M.merge_corpus(all_items), nil)
        end
      end
    end)
  end
end

--- Fetches method-level entries for a set of top-level types by running
-- `cellar get <fqn>` for each (bounded concurrency).  Parses each output's
-- `**Members:**` / `**Companion members:**` blocks and returns a flat, deduped
-- list of method items.
--
-- Dedup key: `fqn + "." + methodName` so that the same method name under
-- different owners is kept as separate entries.
-- @param type_items { fqn: string, module?: string }[]
-- @param settings table effective cellar settings (uses `concurrency` and `timeout`)
-- @param on_progress? fun(done: integer, total: integer): void
-- @param on_done fun(items: table[]? | nil, err: string? | nil)
function M.fetch_method_corpus(type_items, settings, on_progress, on_done)
  -- De-duplicate by FQN (the same type can appear in multiple module searches)
  local seen = {}
  local types = {}
  for _, item in ipairs(type_items) do
    if item.fqn ~= nil and seen[item.fqn] == nil then
      seen[item.fqn] = true
      types[#types + 1] = item
    end
  end

  local total = #types
  if total == 0 then
    on_done({}, nil)
    return
  end

  local concurrency = math.max(1, math.floor(settings.concurrency or 10))
  local all_methods = {}
  local method_seen = {}
  local failures = 0
  local done = 0

  local function worker(item, cb)
    run_cellar_get(settings, item.fqn, item.module, function(items, err)
      if err == nil and items ~= nil then
        for _, m in ipairs(items) do
          local key = m.fqn .. "." .. m.methodName
          if not method_seen[key] then
            method_seen[key] = true
            all_methods[#all_methods + 1] = m
          end
        end
      else
        failures = failures + 1
      end
      done = done + 1
      if on_progress ~= nil then
        on_progress(done, total)
      end
      cb()
    end)
  end

  bounded_map(types, concurrency, worker, function()
    if failures == total then
      on_done(nil, ("Cellar signature picker: all %d method fetches failed."):format(total))
    else
      if failures > 0 then
        log.warn(
          "Cellar signature picker: "
            .. #failures
            .. " of "
            .. total
            .. " method fetches failed (continuing with the rest).\n"
            .. table.concat(failures, "\n")
        )
      end
      on_done(all_methods, nil)
    end
  end)
end

local progress_seq = 0
local function next_progress_token()
  progress_seq = progress_seq + 1
  return "nvim-metals-cellar-" .. progress_seq
end

--- Surfaces Cellar build progress through Neovim's LSP progress channel — the
-- same `$/progress` mechanism the Metals server's own progress uses.
--
-- Mirrors what the built-in `$/progress` handler does for a real LSP client:
--   1. push the event onto the client's progress ring buffer (consumed by
--      |vim.lsp.status()| in a statusline), and
--   2. fire the |LspProgress| autocmd so any subscriber reacts.
--
-- This is exactly the channel Metals' own LSP progress uses, so the cellar
-- build shows up in the same place (and only the same place) as language-
-- server progress.
--
-- Report events (high-frequency) are kept out of the ring buffer so a long
-- build doesn't flood the 50-slot aggregate that |vim.lsp.status()| reads;
-- they still reach |LspProgress| subscribers. begin/end are pushed to the
-- ring buffer so a statusline shows the build start and completion.
-- Best-effort: wrapped in pcall so a display error can never break the
-- fetch pipeline.
-- @param kind string 'begin' | 'report' | 'end'
-- @param title string progress title (e.g. "Cellar signatures")
-- @param message? string detail line
-- @param percentage? number 0-100
-- @param token string stable token identifying this progress stream
local function emit_lsp_progress(kind, title, message, percentage, token)
  pcall(function()
    -- Prefer the Metals client so progress lands on the same channel as the
    -- language server's own `$/progress` notifications; fall back to any
    -- attached client so the event still has a real client id.
    local client = vim.lsp.get_clients({ name = "metals" })[1] or vim.lsp.get_clients()[1]
    if client ~= nil then
      local params = {
        token = token,
        value = {
          kind = kind,
          title = title,
          message = message,
          percentage = percentage,
        },
      }
      if kind ~= "report" and client.progress ~= nil then
        client.progress:push(params)
      end
      vim.api.nvim_exec_autocmds("LspProgress", {
        pattern = kind,
        modeline = false,
        data = { client_id = client.id, params = params },
      })
    end
  end)
end

--- Fetches the full method-level corpus (cached).
-- Pipeline: resolve modules → `cellar search ""` for top-level types →
-- `cellar get` each type (bounded concurrency) → parse `def` lines → flat list.
-- Cached in-memory (TTL) and on disk for `cacheTtlDays`.
-- @param on_done fun(items: { fqn: string, signature: string, display: string, searchable: string, methodName: string, ownerShort: string, module?: string }[]? | nil, err: string? | nil)
-- @param on_progress? fun(done: integer, total: integer): void
function M.fetch_corpus(on_done, on_progress)
  local settings = M.settings()
  local methodIndex = settings.methodIndex

  M.resolve_modules(settings, function(modules, err)
    if err ~= nil then
      on_done(nil, err)
      return
    end

    local root = vim.fn.getcwd()
    local key = table.concat(modules, ",")
    local diskPath = M.cache_path(root, modules)
    local progress_on = settings.progress ~= false
    -- Non-nil only during a fresh build; cache hits return before it is set,
    -- so they never surface a progress event.
    local progress_token = nil

    local function finish(items)
      corpus.items = items
      corpus.key = key
      corpus.fetched_at = vim.loop.hrtime() / 1e9
      -- Clear the in-flight marker so a later re-fetch (after the in-memory and
      -- disk caches have both expired) can start a fresh build instead of
      -- seeing a stale flag and queuing a callback that never fires.
      inflight[key] = nil
      if progress_on and progress_token ~= nil then
        emit_lsp_progress("end", "Cellar signatures", "done", nil, progress_token)
      end
      local done_callbacks = corpus.pending[key] or {}
      corpus.pending[key] = nil
      for _, cb in ipairs(done_callbacks) do
        cb(items, nil)
      end
    end

    local function fail(err_str)
      inflight[key] = nil
      if progress_on and progress_token ~= nil then
        emit_lsp_progress("end", "Cellar signatures", "failed", nil, progress_token)
      end
      local done_callbacks = corpus.pending[key] or {}
      corpus.pending[key] = nil
      for _, cb in ipairs(done_callbacks) do
        cb(nil, err_str)
      end
    end

    -- In-memory cache hit (fastest) — direct on_done, no pending needed.
    if
      corpus.items ~= nil
      and corpus.key == key
      and (vim.loop.hrtime() / 1e9 - corpus.fetched_at) < settings.cacheTtl
    then
      on_done(corpus.items, nil)
      return
    end

    -- From here on, `finish`/`fail` are the exit paths and both read
    -- `corpus.pending[key]`, so set it up before any cache check that may
    -- call `finish`.
    local pending = corpus.pending[key]
    if pending == nil then
      pending = {}
      corpus.pending[key] = pending
    end
    table.insert(pending, on_done)

    -- Disk cache hit
    if methodIndex then
      local cached = M.load_disk_cache(diskPath, settings.cacheTtlDays or 1)
      if cached ~= nil then
        finish(cached.items)
        return
      end
    end

    -- Fresh build: start the pipeline if not already running.
    if inflight[key] then
      return
    end
    inflight[key] = true

    if progress_on then
      progress_token = next_progress_token()
      emit_lsp_progress("begin", "Cellar signatures", "Searching top-level types…", nil, progress_token)
    end

    search_modules(settings, modules, function(type_items, search_err)
      if search_err ~= nil then
        fail(search_err)
        return
      end

      if not methodIndex then
        finish(type_items)
        return
      end

      if progress_on then
        emit_lsp_progress(
          "report",
          "Cellar signatures",
          ("Fetching methods for %d types…"):format(#type_items),
          nil,
          progress_token
        )
      end

      if on_progress ~= nil then
        on_progress(0, #type_items)
      end

      local last_report_at = 0
      M.fetch_method_corpus(type_items, settings, function(d, t)
        if on_progress ~= nil then
          on_progress(d, t)
        end
        if progress_on and progress_token ~= nil then
          local now = vim.loop.hrtime() / 1e9
          if now - last_report_at >= 1 or d == t then
            last_report_at = now
            emit_lsp_progress(
              "report",
              "Cellar signatures",
              ("Fetching methods %d/%d"):format(d, t),
              math.floor(100 * d / t),
              progress_token
            )
          end
        end
      end, function(method_items, method_err)
        if method_err ~= nil then
          fail(method_err)
          return
        end
        M.write_disk_cache(diskPath, method_items)
        finish(method_items)
      end)
    end)
  end)
end

--- Computes how to apply a selection to a buffer (pure, spec-covered).
-- @param lines string[] current buffer lines (1-based)
-- @param fqn string fully qualified symbol name
-- @return table { insert_name: string, import_line: string | nil, import_after: integer }
--   import_after: insert the import line after this line number; 0 = top.
function M.compute_select_edit(lines, fqn)
  local last = fqn:match("([^%.]+)$") or fqn
  local pkg = fqn:sub(1, #fqn - #last - 1)
  if fqn:find(".", 1, true) == nil then
    pkg = ""
  end

  -- Non-identifier short name (e.g. `scala.*:`): just insert the FQN.
  if not last:match("^[%a_][%w_]*$") then
    return { insert_name = fqn, import_line = nil, import_after = 0 }
  end

  local insert_name = last
  local already_imported = false
  local last_import_line = 0
  local last_package_line = 0

  local fqn_esc = escape_pattern(fqn)

  for i, line in ipairs(lines) do
    local import_target = line:match("^%s*import%s+(.*)$")
    if import_target then
      last_import_line = i

      -- Wildcard: `import pkg._` covers `pkg.X` (one level).
      local root = import_target:match("^([%w_$.]+)%._%s*$")
      if root ~= nil and root == pkg then
        already_imported = true
      end

      -- Exact: `import <fqn>` (optionally aliased `=> X`).
      local rest = import_target:match("^" .. fqn_esc .. "([^%w_%.].*)$")
      if rest == nil then
        rest = import_target:match("^" .. fqn_esc .. "%s*$")
        if rest ~= nil then
          rest = ""
        end
      end
      if rest ~= nil then
        already_imported = true
        local alias = rest:match("^%s*=>%s*([%w_]+)")
        if alias then
          insert_name = alias
        end
      end

      -- Braced: `import pkg.{ A, B => C }`.
      local braced_root, braced = import_target:match("^([%w_$.]+)%.{(.*)}$")
      if braced_root ~= nil and braced_root == pkg then
        for item in braced:gmatch("[^,{}]+") do
          local name = item:match("^%s*([%w_$.]+)%s*$")
          local alias
          if name == nil then
            name, alias = item:match("^%s*([%w_$.]+)%s*=>%s*([%w_]+)%s*$")
          end
          if name == last then
            already_imported = true
            if alias ~= nil then
              insert_name = alias
            end
          end
        end
      end
    end

    if line:match("^%s*package%s+[%w_%.]+%s*$") then
      last_package_line = i
    end
  end

  if already_imported then
    return { insert_name = insert_name, import_line = nil, import_after = 0 }
  end

  local import_after = last_import_line
  if import_after == 0 then
    import_after = last_package_line
  end

  return {
    insert_name = insert_name,
    import_line = "import " .. fqn,
    import_after = import_after,
  }
end

local function insert_at_cursor(bufnr, text)
  -- `unpack`, not `table.unpack` (LuaJIT is 5.1-compatible; house convention,
  -- see tvp/init.lua).
  local row, col = unpack(api.nvim_win_get_cursor(0))
  local line = api.nvim_buf_get_lines(bufnr, row - 1, row, false)[1] or ""
  api.nvim_buf_set_lines(bufnr, row - 1, row, false, {
    line:sub(1, col) .. text .. line:sub(col + 1),
  })
  api.nvim_win_set_cursor(0, { row, col + #text })
end

--- Applies a selection to the current buffer.
-- Scala/SBT buffer: insert the short name at the cursor + add the import
-- line when not already imported. Other filetypes: insert the FQN.
-- @param item { fqn = string, signature = string?, display = string? }
function M.select(item)
  local bufnr = api.nvim_get_current_buf()
  local ft = api.nvim_get_option_value("filetype", { buf = bufnr })

  local ok = pcall(function()
    if ft ~= "scala" and ft ~= "sbt" then
      insert_at_cursor(bufnr, item.fqn)
      return
    end

    local lines = api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local edit = M.compute_select_edit(lines, item.fqn)

    -- For method entries, insert `OwnerShort.methodName` so the user can
    -- immediately call it; for plain types, just the short name.
    local insert_text = item.methodName and (edit.insert_name .. "." .. item.methodName) or edit.insert_name

    if edit.import_line ~= nil then
      -- insert-before-index semantics: inserting at 0-based index
      -- `import_after` places the line after 1-based line
      -- `import_after` (0 = top of buffer).
      api.nvim_buf_set_lines(bufnr, edit.import_after, edit.import_after, false, {
        edit.import_line,
      })
    end

    insert_at_cursor(bufnr, insert_text)
  end)

  if not ok then
    log.error_and_show("Cellar signature picker: could not apply the selection to the buffer.")
  end
end

--- Public alias for the LSP-progress emitter (exposed for spec coverage).
-- Mirrors Neovim's built-in `$/progress` handler: pushes begin/end onto the
-- client's progress ring buffer (|vim.lsp.status()|) and fires the
-- |LspProgress| autocmd for every event. See the local `emit_lsp_progress`
-- for the full doc and caveats.
M.emit_progress = emit_lsp_progress

return M
