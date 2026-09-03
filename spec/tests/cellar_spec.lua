local cellar = require("metals.cellar")

describe("parse_search_line", function()
  it("splits FQN and signature on the em dash", function()
    assert.are.same(
      "scala.concurrent.Await",
      cellar.parse_search_line(
        "scala.concurrent.Await — def result(timeout: scala.concurrent.duration.FiniteDuration): T"
      )
    )
    assert.are.same(
      "scala.*:",
      cellar.parse_search_line("scala.*: — final case class *: [X, Y] extends Product with Serializable")
    )
  end)

  it("returns nils for non-matching lines", function()
    assert.are.same(nil, cellar.parse_search_line(""))
    assert.are.same(nil, cellar.parse_search_line("just some text"))
  end)
end)

describe("make_items", function()
  it("builds neutral items and dedupes by FQN", function()
    local items = cellar.make_items({
      "a.b.C — class C",
      "a.b.C — class C (dup)",
      "a.b.D — trait D",
      "garbage line",
    })
    assert.are.same(2, #items)
    assert.are.same("a.b.C", items[1].fqn)
    assert.are.same("class C", items[1].signature)
    assert.are.same("a.b.C — class C", items[1].display)
    assert.are.same("a.b.D", items[2].fqn)
  end)
end)

describe("is_consent_request", function()
  it("recognizes the needs_input JSON payload", function()
    local body = vim.fn.json_encode({
      status = "needs_input",
      ui = "AskUserQuestion",
      question = "q",
      options = { { label = "yes", description = "d", command = { "cellar", "telemetry" } } },
    })
    local is_consent, options = cellar.is_consent_request(body)
    assert.are.same(true, is_consent)
    assert.are.same("yes", options[1].label)
  end)

  it("rejects search output and malformed JSON", function()
    assert(not cellar.is_consent_request("a.b.C — class C"), "search lines must not parse as consent")
    assert(not cellar.is_consent_request("{not json"), "malformed JSON must not parse as consent")
    assert(
      not cellar.is_consent_request(vim.fn.json_encode({ status = "ok" })),
      "non-needs_input status must not parse as consent"
    )
  end)
end)

describe("consent_options", function()
  it("returns the labels in order", function()
    local labels = cellar.consent_options({
      { label = "yes" },
      { label = "no" },
    })
    assert.are.same({ "yes", "no" }, labels)
  end)
end)

describe("compute_select_edit", function()
  it("inserts after the last import line when imports exist", function()
    local lines = {
      "package com.example",
      "",
      "import scala.concurrent.Future",
      "import scala.util.Try",
      "",
      "object Main {",
      "}",
    }
    local edit = cellar.compute_select_edit(lines, "scala.concurrent.Await")
    assert.are.same("Await", edit.insert_name)
    assert.are.same("import scala.concurrent.Await", edit.import_line)
    assert.are.same(4, edit.import_after)
  end)

  it("skips the import when the exact import exists", function()
    local lines = { "import scala.concurrent.Await", "", "object Main {", "}" }
    local edit = cellar.compute_select_edit(lines, "scala.concurrent.Await")
    assert.are.same("Await", edit.insert_name)
    assert.are.same(nil, edit.import_line)
  end)

  it("skips the import when a wildcard covers the symbol", function()
    local lines = { "import scala.concurrent._", "", "object Main {", "}" }
    local edit = cellar.compute_select_edit(lines, "scala.concurrent.Await")
    assert.are.same(nil, edit.import_line)

    -- `import scala._` does NOT cover scala.concurrent.Await (one level only)
    local lines2 = { "import scala._", "", "object Main {", "}" }
    local edit2 = cellar.compute_select_edit(lines2, "scala.concurrent.Await")
    assert.are.same("import scala.concurrent.Await", edit2.import_line)
  end)

  it("handles braced imports, including aliases", function()
    local lines = { "import scala.concurrent.{Future, Await}", "", "object Main {", "}" }
    local edit = cellar.compute_select_edit(lines, "scala.concurrent.Await")
    assert.are.same(nil, edit.import_line)
    assert.are.same("Await", edit.insert_name)

    local aliased = { "import scala.concurrent.{Await => A}", "", "object Main {", "}" }
    local edit2 = cellar.compute_select_edit(aliased, "scala.concurrent.Await")
    assert.are.same(nil, edit2.import_line)
    assert.are.same("A", edit2.insert_name)
  end)

  it("uses the alias as the inserted name for exact aliased imports", function()
    local lines = { "import scala.concurrent.Await => A", "", "object Main {", "}" }
    local edit = cellar.compute_select_edit(lines, "scala.concurrent.Await")
    assert.are.same(nil, edit.import_line)
    assert.are.same("A", edit.insert_name)
  end)

  it("inserts after the package line when no imports exist", function()
    local lines = { "package com.example", "", "object Main {", "  val x = ", "}" }
    local edit = cellar.compute_select_edit(lines, "scala.util.Try")
    assert.are.same("Try", edit.insert_name)
    assert.are.same("import scala.util.Try", edit.import_line)
    assert.are.same(1, edit.import_after)
  end)

  it("inserts at the top when neither imports nor package exist", function()
    local lines = { "object Main {", "  val x = ", "}" }
    local edit = cellar.compute_select_edit(lines, "scala.util.Try")
    assert.are.same(0, edit.import_after)
    assert.are.same("import scala.util.Try", edit.import_line)
  end)

  it("falls back to the FQN for non-identifier short names", function()
    local lines = { "object Main {", "}" }
    local edit = cellar.compute_select_edit(lines, "scala.*:")
    assert.are.same("scala.*:", edit.insert_name)
    assert.are.same(nil, edit.import_line)
  end)

  it("does not false-match on longer FQNs", function()
    local lines = { "import scala.concurrent.AwaitAll", "", "object Main {", "}" }
    local edit = cellar.compute_select_edit(lines, "scala.concurrent.Await")
    assert.are.same("import scala.concurrent.Await", edit.import_line)
  end)
end)

describe("settings", function()
  before_each(function()
    vim.g.nvim_metals = nil
  end)

  it("returns defaults when no user config", function()
    local s = cellar.settings()
    assert.are.same(true, s.enabled)
    assert.are.same(25000, s.searchLimit)
    assert.are.same(300, s.cacheTtl)
    assert.are.same(true, s.methodIndex)
    assert.are.same(10, s.concurrency)
    assert.are.same(1, s.cacheTtlDays)
    assert.are.same(true, s.progress)
  end)

  it("merges a partial user table over defaults", function()
    -- vim.g converts the Vim dict to a fresh Lua table on every read, so
    -- nested writes must go through a read-modify-write of the whole table.
    local g = vim.g.nvim_metals or {}
    g.cellar = { enabled = false }
    vim.g.nvim_metals = g
    local s = cellar.settings()
    assert.are.same(false, s.enabled)
    assert.are.same(25000, s.searchLimit)
    assert.are.same(nil, s.module)
    assert.are.same(true, s.methodIndex)
    assert.are.same(true, s.progress)
  end)

  it("respects an explicit progress=false override", function()
    local g = vim.g.nvim_metals or {}
    g.cellar = { progress = false }
    vim.g.nvim_metals = g
    local s = cellar.settings()
    assert.are.same(false, s.progress)
  end)
end)

describe("build_get_cmd", function()
  it("builds a command without --module when module is nil", function()
    local cmd = cellar.build_get_cmd("com.example.Foo", nil)
    assert.are.same({ "cellar", "get", "com.example.Foo" }, cmd)
  end)

  it("appends --module <name> when module is set", function()
    local cmd = cellar.build_get_cmd("com.example.Foo", "api")
    assert.are.same({ "cellar", "get", "com.example.Foo", "--module", "api" }, cmd)
  end)
end)

describe("disk cache", function()
  local dir, path

  -- Backdate a file's mtime to a Unix-seconds value (libuv futime).
  local function backdate(file, target)
    local fd = vim.uv.fs_open(file, 2, 0, nil) -- O_RDWR, sync (nil callback)
    if fd then
      vim.uv.fs_futime(fd, target, target, nil)
      vim.uv.fs_close(fd)
    end
  end

  before_each(function()
    dir = vim.fn.tempname()
    assert.are.same(1, vim.fn.mkdir(dir, "p"))
    path = dir .. "/cache.json"
  end)

  it("round-trips items through write + load (mtime math is numeric)", function()
    local items = {
      { fqn = "a.b.C", methodName = "go", signature = "go Int => Unit", display = "C.go Int => Unit" },
      { fqn = "a.b.C", methodName = "stop", signature = "stop => Unit", display = "C.stop => Unit" },
    }
    cellar.write_disk_cache(path, items)
    assert(vim.fn.filereadable(path) == 1, "cache file should exist")

    local cached = cellar.load_disk_cache(path, 1)
    assert(cached ~= nil, "fresh cache should load")
    assert.are.same(2, #cached.items)
    assert.are.same("a.b.C", cached.items[1].fqn)
    assert(cached.fetchedAt > 0, "fetchedAt should be a positive epoch seconds value")
  end)

  it("returns nil for a missing file", function()
    local missing = cellar.load_disk_cache(dir .. "/nope.json", 1)
    assert.are.same(nil, missing)
  end)

  it("returns nil when the cache is older than the TTL", function()
    local items = { { fqn = "a.b.C", methodName = "go", signature = "go", display = "C.go" } }
    cellar.write_disk_cache(path, items)
    -- Backdate the file to 3 days ago; TTL of 1 day must reject it.
    backdate(path, os.time() - (3 * 86400))
    local cached = cellar.load_disk_cache(path, 1)
    assert.are.same(nil, cached)
  end)

  it("accepts a cache within the TTL", function()
    local items = { { fqn = "a.b.C", methodName = "go", signature = "go", display = "C.go" } }
    cellar.write_disk_cache(path, items)
    -- Backdate to 10 hours ago; TTL of 1 day must still accept it.
    backdate(path, os.time() - (10 * 3600))
    local cached = cellar.load_disk_cache(path, 1)
    assert(cached ~= nil, "cache within TTL should load")
    assert.are.same(1, #cached.items)
  end)
end)

describe("parse_method_signature", function()
  it("extracts name, arg types, and return type from a simple def", function()
    local sig = cellar.parse_method_signature(
      "def getSuggestedMembers(history: InBayHistory): IO[List[MemberSearch.Member]]",
      "tg.commands.InBayCmd"
    )
    assert.are.same("getSuggestedMembers", sig.methodName)
    assert.are.same("InBayHistory", sig.argTypes)
    assert.are.same("IO[List[MemberSearch.Member]]", sig.returnType)
    assert.are.same("getSuggestedMembers InBayHistory => IO[List[MemberSearch.Member]]", sig.signature)
  end)

  it("handles multiple parameters", function()
    local sig = cellar.parse_method_signature("def combine(a: Int, b: String, c: Boolean): Unit", "com.example.Foo")
    assert.are.same("combine", sig.methodName)
    assert.are.same("Int, String, Boolean", sig.argTypes)
    assert.are.same("Unit", sig.returnType)
  end)

  it("handles type parameters and using clauses", function()
    local sig = cellar.parse_method_signature(
      "def search[F[_]](filter: SearchFilter)(using evidence$1: Sync[F]): F[Either[String, List[Member]]]",
      "common.MemberSearch"
    )
    assert.are.same("search", sig.methodName)
    -- primary param list only; using clause excluded
    assert.are.same("SearchFilter", sig.argTypes)
    assert.are.same("F[Either[String, List[Member]]]", sig.returnType)
  end)

  it("handles a zero-arg def", function()
    local sig = cellar.parse_method_signature("def empty: Int", "com.example.Foo")
    assert.are.same("empty", sig.methodName)
    assert.are.same("", sig.argTypes)
    assert.are.same("Int", sig.returnType)
    assert.are.same("empty Int", sig.signature)
  end)
  it("handles default parameter values and varargs", function()
    local sig = cellar.parse_method_signature("def repeat(count: Int = 5, items: String*): Unit", "com.example.Foo")
    assert.are.same("repeat", sig.methodName)
    -- default value stripped, varargs star stripped
    assert.are.same("Int, String", sig.argTypes)
    assert.are.same("Unit", sig.returnType)
  end)

  it("returns nil for non-def lines", function()
    assert.are.same(nil, cellar.parse_method_signature("class Foo", "com.example"))
    assert.are.same(nil, cellar.parse_method_signature("val x: Int", "com.example"))
  end)
end)

describe("parse_members_block", function()
  it("extracts def lines from Members and Companion members sections", function()
    local output = table.concat({
      "## common.MemberSearch",
      "```scala",
      "object MemberSearch",
      "```",
      "**Flags:** final",
      "**Origin:** common.MemberSearch",
      "**Members:**",
      "```scala",
      "def search[F[_]](filter: SearchFilter)(using evidence$1: Sync[F]): F[Either[String, List[Member]]]",
      "class ByName extends SearchFilter with Product with Serializable",
      "trait SearchFilter",
      "def findRelatedMembers(initialMembers: List[Member]): IO[List[Member]]",
      "```",
      "**Companion members:**",
      "```scala",
      "def allEqual[A]: Eq[A]",
      "```",
    }, "\n")

    local items = cellar.parse_members_block(output, "common.MemberSearch", "tg")
    assert.are.same(3, #items)

    assert.are.same("common.MemberSearch", items[1].fqn)
    assert.are.same("MemberSearch", items[1].ownerShort)
    assert.are.same("search", items[1].methodName)
    assert.are.same("tg", items[1].module)
    assert.are.same("findRelatedMembers", items[2].methodName)
    assert.are.same("allEqual", items[3].methodName)
    -- all share the owner fqn
    for _, item in ipairs(items) do
      assert.are.same("common.MemberSearch", item.fqn)
    end
  end)

  it("returns empty for an unknown symbol output", function()
    local items = cellar.parse_members_block("Symbol 'does.not.Exist' not found.", "does.not.Exist", nil)
    assert.are.same(0, #items)
  end)

  it("ignores def lines outside member sections", function()
    -- a def appearing in the top type declaration block should be ignored
    local output = table.concat({
      "## com.example.Foo",
      "```scala",
      "class Foo",
      "```",
      "**Origin:** com.example.Foo",
      "def notAMember(x: Int): Int",
    }, "\n")
    local items = cellar.parse_members_block(output, "com.example.Foo", nil)
    assert.are.same(0, #items)
  end)

  it("produces searchable text that matches the user's signature syntax as a subsequence", function()
    local output = table.concat({
      "## tg.commands.InBayCmd",
      "```scala",
      "class InBayCmd",
      "```",
      "**Members:**",
      "```scala",
      "def getSuggestedMembers(history: InBayHistory): IO[List[MemberSearch.Member]]",
      "```",
    }, "\n")

    local items = cellar.parse_members_block(output, "tg.commands.InBayCmd", "tg")
    assert.are.same(1, #items)

    local searchable = items[1].searchable
    -- The user's query `InBayHistory => IO[List[MemberSearch.Member]]` must be
    -- findable as an in-order subsequence of the searchable text (what fzy uses).
    local userQuery = "InBayHistory => IO[List[MemberSearch.Member]]"
    local pos = 1
    for i = 1, #userQuery do
      local c = userQuery:sub(i, i)
      local found = searchable:find(c, pos, true)
      assert(found ~= nil, "char " .. c .. " of query not found in order in: " .. searchable)
      pos = found + 1
    end

    -- Also searchable by bare method name and by owner FQN.
    assert(searchable:find("getSuggestedMembers", 1, true))
    assert(searchable:find("tg.commands.InBayCmd", 1, true))
  end)
end)

describe("build_search_cmd", function()
  it("builds a command without --module when module is nil", function()
    local cmd = cellar.build_search_cmd({ searchLimit = 25000 }, nil)
    assert.are.same({ "cellar", "search", "", "--limit", "25000" }, cmd)
  end)

  it("appends --module <name> when module is set", function()
    local cmd = cellar.build_search_cmd({ searchLimit = 100 }, "api")
    assert.are.same({ "cellar", "search", "", "--limit", "100", "--module", "api" }, cmd)
  end)
end)

describe("module_args", function()
  it("returns empty table when module is nil", function()
    assert.are.same({}, cellar.module_args(nil))
  end)

  it("returns empty table when module is empty", function()
    assert.are.same({}, cellar.module_args(""))
  end)

  it("returns --module flag when module is set", function()
    assert.are.same({ "--module", "my-module" }, cellar.module_args("my-module"))
  end)
end)

describe("merge_corpus", function()
  it("dedupes by FQN across module results, keeping the first occurrence", function()
    local items = {
      { fqn = "a.b.C", signature = "class C", display = "a.b.C — class C", module = "api" },
      { fqn = "a.b.D", signature = "trait D", display = "a.b.D — trait D", module = "api" },
      { fqn = "a.b.C", signature = "class C", display = "a.b.C — class C", module = "util" },
      { fqn = "e.f.G", signature = "class G", display = "e.f.G — class G", module = "util" },
    }
    local merged = cellar.merge_corpus(items)
    assert.are.same(3, #merged)
    assert.are.same({ "a.b.C", "a.b.D", "e.f.G" }, { merged[1].fqn, merged[2].fqn, merged[3].fqn })
    assert.are.same("api", merged[1].module)
  end)

  it("returns an empty table for empty input", function()
    assert.are.same({}, cellar.merge_corpus({}))
  end)
end)

describe("infer_module", function()
  it("infers the module from the directory path for a top-level module", function()
    local targets = { "api", "util" }
    assert.are.same("api", cellar.infer_module(targets, "/repo", "/repo/api/src/main/scala/Foo.scala"))
    assert.are.same("util", cellar.infer_module(targets, "/repo", "/repo/util/src/main/scala/Bar.scala"))
  end)

  it("infers nested mill modules by joining path segments with dots", function()
    local targets = { "nested", "nested.inner" }
    assert.are.same(
      "nested.inner",
      cellar.infer_module(targets, "/repo", "/repo/nested/inner/src/main/scala/Baz.scala")
    )
  end)

  it("returns nil when the inferred candidate is not a known target", function()
    assert.are.same(nil, cellar.infer_module({ "api" }, "/repo", "/repo/other/src/main/scala/Foo.scala"))
  end)

  it("accepts the candidate without validation when targets is nil", function()
    assert.are.same("api", cellar.infer_module(nil, "/repo", "/repo/api/src/main/scala/Foo.scala"))
  end)

  it("returns nil when the file has no src segment", function()
    assert.are.same(nil, cellar.infer_module({ "api" }, "/repo", "/repo/build.mill"))
    assert.are.same(nil, cellar.infer_module({ "api" }, "/repo", "/repo/src/main/scala/Foo.scala"))
  end)

  it("returns nil when the file is outside the project root", function()
    assert.are.same(nil, cellar.infer_module({ "api" }, "/repo", "/other/project/api/src/main/scala/Foo.scala"))
  end)

  it("handles backslash paths (Windows)", function()
    assert.are.same("api", cellar.infer_module({ "api" }, "C:\\proj", "C:\\proj\\api\\src\\main\\scala\\Foo.scala"))
  end)
end)

describe("detect_build_tool", function()
  local tmp_root

  local function cleanup()
    pcall(vim.fn.delete, tmp_root, "rf")
  end

  before_each(function()
    tmp_root = vim.fn.tempname()
    assert.are.same(1, vim.fn.mkdir(tmp_root, "p"))
  end)

  it("detects a Mill project from build.mill", function()
    vim.fn.writefile({ "//| mill-version: 1.0.5" }, tmp_root .. "/build.mill")
    local tool, root = cellar.detect_build_tool(tmp_root .. "/api/src/main/scala/Foo.scala")
    assert.are.same("mill", tool)
    assert.are.same(tmp_root, root)
    cleanup()
  end)

  it("detects an sbt project from build.sbt", function()
    vim.fn.writefile({ "lazy val api = project" }, tmp_root .. "/build.sbt")
    local tool, root = cellar.detect_build_tool(tmp_root .. "/api/src/main/scala/Foo.scala")
    assert.are.same("sbt", tool)
    assert.are.same(tmp_root, root)
    cleanup()
  end)

  it("detects a scala-cli project from project.scala", function()
    vim.fn.writefile({ "//> using scala 3.7.3" }, tmp_root .. "/project.scala")
    local tool, root = cellar.detect_build_tool(tmp_root .. "/main.scala")
    assert.are.same("scala-cli", tool)
    assert.are.same(tmp_root, root)
    cleanup()
  end)

  it("walks up from a nested file to the project root", function()
    local nested = tmp_root .. "/nested/inner/src/main/scala"
    assert.are.same(1, vim.fn.mkdir(nested, "p"))
    vim.fn.writefile({ "import mill._" }, tmp_root .. "/build.mill")
    local tool, root = cellar.detect_build_tool(nested .. "/Baz.scala")
    assert.are.same("mill", tool)
    assert.are.same(tmp_root, root)
    cleanup()
  end)
end)

describe("resolve_modules", function()
  local orig_detect, orig_targets, orig_input, buf

  local function restore()
    cellar.detect_build_tool = orig_detect
    cellar.list_build_targets = orig_targets
    vim.ui.input = orig_input
  end

  before_each(function()
    orig_detect = cellar.detect_build_tool
    orig_targets = cellar.list_build_targets
    orig_input = vim.ui.input
    buf = vim.api.nvim_get_current_buf()
  end)

  it("returns the explicit module from settings", function()
    local modules, err
    cellar.resolve_modules({ module = "my-mod" }, function(m, e)
      modules, err = m, e
    end)
    assert.are.same({ "my-mod" }, modules)
    assert.are.same(nil, err)
    restore()
  end)

  it("returns empty list for scala-cli projects", function()
    cellar.detect_build_tool = function()
      return "scala-cli", "/repo"
    end
    local modules, err
    cellar.resolve_modules({ module = nil }, function(m, e)
      modules, err = m, e
    end)
    assert.are.same({}, modules)
    assert.are.same(nil, err)
    restore()
  end)

  it("infers the module when the file lives inside one", function()
    cellar.detect_build_tool = function()
      return "mill", "/repo"
    end
    cellar.list_build_targets = function(cb)
      cb({ "api", "util" }, nil)
    end
    vim.api.nvim_buf_set_name(buf, "/repo/api/src/main/scala/Foo.scala")

    local modules, err
    cellar.resolve_modules({ module = nil }, function(m, e)
      modules, err = m, e
    end)
    assert.are.same({ "api" }, modules)
    assert.are.same(nil, err)
    restore()
  end)

  it("returns all targets when inference fails and multiple targets exist", function()
    cellar.detect_build_tool = function()
      return "mill", "/repo"
    end
    cellar.list_build_targets = function(cb)
      cb({ "api", "util" }, nil)
    end
    vim.api.nvim_buf_set_name(buf, "/repo/build.mill")

    local modules, err
    cellar.resolve_modules({ module = nil }, function(m, e)
      modules, err = m, e
    end)
    assert.are.same({ "api", "util" }, modules)
    assert.are.same(nil, err)
    restore()
  end)

  it("returns the single target when there is only one", function()
    cellar.detect_build_tool = function()
      return "sbt", "/repo"
    end
    cellar.list_build_targets = function(cb)
      cb({ "core" }, nil)
    end
    vim.api.nvim_buf_set_name(buf, "/repo/build.sbt")

    local modules, err
    cellar.resolve_modules({ module = nil }, function(m, e)
      modules, err = m, e
    end)
    assert.are.same({ "core" }, modules)
    assert.are.same(nil, err)
    restore()
  end)

  it("falls back to unvalidated inference when LSP fails", function()
    cellar.detect_build_tool = function()
      return "mill", "/repo"
    end
    cellar.list_build_targets = function(cb)
      cb(nil, "LSP error")
    end
    vim.api.nvim_buf_set_name(buf, "/repo/api/src/main/scala/Foo.scala")

    local modules, err
    cellar.resolve_modules({ module = nil }, function(m, e)
      modules, err = m, e
    end)
    assert.are.same({ "api" }, modules)
    assert.are.same(nil, err)
    restore()
  end)

  it("asks for module name when LSP fails and inference is impossible", function()
    cellar.detect_build_tool = function()
      return "mill", "/repo"
    end
    cellar.list_build_targets = function(cb)
      cb(nil, "LSP error")
    end
    vim.ui.input = function(_, cb)
      cb("util", nil)
    end
    vim.api.nvim_buf_set_name(buf, "/repo/build.mill")

    local modules, err
    cellar.resolve_modules({ module = nil }, function(m, e)
      modules, err = m, e
    end)
    assert.are.same({ "util" }, modules)
    assert.are.same(nil, err)
    restore()
  end)
end)

describe("emit_progress (LSP $/progress channel)", function()
  local orig_clients, orig_exec
  local pushed, events

  before_each(function()
    pushed = {}
    events = {}
    local fake_client = {
      id = 42,
      progress = {
        push = function(_, p)
          pushed[#pushed + 1] = p
        end,
      },
    }
    orig_clients = vim.lsp.get_clients
    orig_exec = vim.api.nvim_exec_autocmds
    vim.lsp.get_clients = function()
      return { fake_client }
    end
    vim.api.nvim_exec_autocmds = function(event, args)
      if event == "LspProgress" then
        events[#events + 1] = args
      end
    end
  end)

  local function restore()
    vim.lsp.get_clients = orig_clients
    vim.api.nvim_exec_autocmds = orig_exec
  end

  it("fires LspProgress for begin/report/end; ring buffer gets begin+end only", function()
    local token = "tok-test"
    cellar.emit_progress("begin", "Cellar signatures", "Searching top-level types…", nil, token)
    cellar.emit_progress("report", "Cellar signatures", "Fetching methods 5/10", 50, token)
    cellar.emit_progress("end", "Cellar signatures", "done", nil, token)

    -- every event reaches the LspProgress autocmd
    assert.are.same(3, #events)
    assert.are.same("begin", events[1].pattern)
    assert.are.same("report", events[2].pattern)
    assert.are.same("end", events[3].pattern)
    assert.are.same(50, events[2].data.params.value.percentage)
    assert.are.same(42, events[1].data.client_id)

    -- only begin + end are pushed to the ring buffer (reports are throttled out
    -- so a long build doesn't flood the 50-slot |vim.lsp.status()| aggregate)
    assert.are.same(2, #pushed)
    assert.are.same("begin", pushed[1].value.kind)
    assert.are.same("end", pushed[2].value.kind)
    restore()
  end)

  it("is a no-op (no error) when no LSP client is attached", function()
    vim.lsp.get_clients = function()
      return {}
    end
    local ok, err = pcall(function()
      cellar.emit_progress("begin", "Cellar signatures", "Searching top-level types…", nil, "tok-x")
    end)
    assert(ok, "emit_progress must not raise without a client: " .. tostring(err))
    assert.are.same(0, #events)
    restore()
  end)
end)
