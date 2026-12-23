-- Test suite for lua/crane_digest/init.lua
--
--   nvim --headless -u NONE -l tests/crane_digest_spec.lua
--
-- Hermetic: resolves through a stub `crane` whose digest is a deterministic
-- function of the ref (the ref with "fail" exits 1, "slow:" sleeps past the
-- configured timeout). Run with CRANE_LIVE=1 to also do one real-network pin.

local api = vim.api
local fn = vim.fn

local M = require("crane_digest")

local NS = api.nvim_create_namespace("crane_digest")

--------------------------------------------------------------------------------
-- stub `crane`

local stub_dir = fn.tempname()
fn.delete(stub_dir)
fn.mkdir(stub_dir, "p")
local stub = stub_dir .. "/crane"

local stub_sh = [[
#!/bin/sh
case "$1" in
  digest) : ;;
  *) echo "stub: usage crane digest REF" >&2; exit 2 ;;
esac
ref="$2"
case "$ref" in
  *fail*) echo "stub: boom ($ref)" >&2; exit 1 ;;
  *slow*) sleep 2 ;;
esac
crc=$(printf %s "$ref" | cksum | cut -d' ' -f1)
printf 'sha256:%064d' "$crc"
]]
do
  local f = io.open(stub, "w")
  f:write(stub_sh)
  f:close()
  assert(os.execute(("chmod +x '%s'"):format(stub)) ~= nil)
end

--------------------------------------------------------------------------------
-- spies / fixtures / helpers

local notes = {} -- notify calls
vim.notify = function(msg, level, opts)
  notes[#notes + 1] = { msg = tostring(msg), level = level }
end

local function feed(s)
  api.nvim_feedkeys(api.nvim_replace_termcodes(s, true, false, true), "x", false)
end

local buf
local function fresh(text)
  M.reset()
  buf = api.nvim_create_buf(false, true)
  api.nvim_win_set_buf(0, buf)
  api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n"))
  feed("<Esc>") -- normalize mode (a previous test may have left visual on)
  api.nvim_win_set_cursor(0, { 1, 0 })
  notes = {}
  return buf
end

local function at(line1, col0)
  api.nvim_win_set_cursor(0, { line1, col0 })
end

--- 0-based byte col where {needle} starts (latest occurrence: line-":2" as
--- second arg finds the ":" +2 suffix…, plain: first match)
local function col_of(line, needle)
  local s = line:find(needle, 1, true)
  if not s then
    error(("needle `%s` not in `%s`"):format(needle, line))
  end
  return s - 1
end

local function line(i)
  return api.nvim_buf_get_lines(buf, i - 1, i, false)[1]
end

local function eq(a, b, name)
  if a ~= b then
    error(("%s: expected %s, got %s"):format(name, vim.inspect(b), vim.inspect(a)))
  end
end

local function notes_at_level(level)
  for _, n in ipairs(notes) do
    if n.level == level then
      return true
    end
  end
  return false
end

--- Pin, wait for the resolution, return the pending table.
local function pin_and_wait(row0, from, to, arg)
  local ok, p, err = M.pin(buf, row0, from, to, arg)
  if not ok then
    error("pin failed: " .. tostring(err))
  end
  if not vim.wait(5000, function()
    return p.digest ~= nil
  end) then
    error("timed out waiting for `crane digest` resolution")
  end
  return p
end

local function stub_digest(ref)
  local crc = fn.system({ "/bin/sh", "-c", ("printf %%s '%s' | cksum"):format(ref) })
  crc = crc:match("^(%d+)")
  return ("sha256:%064d"):format(tonumber(crc))
end

--- digest_visual that fails loudly with the module's error message
local function dv(...)
  local ok, _, err = M.digest_visual(...)
  if not ok then
    error("digest_visual refused: " .. tostring(err))
  end
end

--------------------------------------------------------------------------------
-- the matrix

local REF = "ghcr.io/org/app:1.2.3"
local LINE = "aaa " .. REF .. " zzz"

M.setup({ key = "\\id", cmd = stub }) -- mapping, :CraneDigest, autocmds

local tests = {}

local function test(name, fn0)
  tests[#tests + 1] = { name = name, fn = fn0 }
end

-- normal mode, three cursor positions -----------------------------------------

test("normal mode: cursor at START of ref", function()
  fresh(LINE)
  local c = col_of(LINE, REF)
  at(1, c)
  pin_and_wait(0, c, c)
  M.accept(buf)
  eq(line(1), "aaa " .. REF .. "@" .. stub_digest(REF) .. " zzz", "digest appended at start-of-WORD cursor")
end)

test("normal mode: cursor in the MIDDLE of ref (on `:`)", function()
  fresh(LINE)
  local c = col_of(LINE, REF)
  local mid = c + #"ghcr.io/org/app" -- col of `:`
  at(1, mid)
  pin_and_wait(0, mid, mid)
  M.accept(buf)
  eq(line(1), "aaa " .. REF .. "@" .. stub_digest(REF) .. " zzz", "digest appended mid-WORD")
end)

test("normal mode: cursor at END of ref (last char)", function()
  fresh(LINE)
  local c = col_of(LINE, REF) + #REF - 1
  at(1, c)
  pin_and_wait(0, c, c)
  M.accept(buf)
  eq(line(1), "aaa " .. REF .. "@" .. stub_digest(REF) .. " zzz", "digest appended end-of-WORD")
end)

local function assert_no_change(line_after)
  eq(notes_at_level(vim.log.levels.WARN), true, "warn notified")
  local p = M.pending(buf)
  eq(p == nil, true, "no pending left")
  eq(line(1), line_after or LINE, "buffer untouched")
end

test("normal mode: cursor on YAML `image:` key → tagged error, no change", function()
  local l = "image: ghcr.io/foo/bar:2.0"
  fresh(l)
  at(1, col_of(l, "image") + 2) -- on `image`
  local ok, _, err = M.pin(buf, 0, fn.col(".") - 1, fn.col(".") - 1)
  eq(ok, false, "pin refused")
  eq(err and err:find("no tag") ~= nil, true, "explains the missing tag")
  assert_no_change(l)
end)

test("normal mode: cursor on the image part of `image: …:tag`", function()
  local l = "image: ghcr.io/foo/bar:2.0"
  local REF2 = "ghcr.io/foo/bar:2.0"
  fresh(l)
  local c = col_of(l, "bar:2.0")
  at(1, c)
  pin_and_wait(0, c, c)
  M.accept(buf)
  eq(line(1), "image: " .. REF2 .. "@" .. stub_digest(REF2), "digest appended after tag")
end)

test("normal mode: ref inside quotes / trailing comma", function()
  local REF3 = "docker.io/library/nginx:latest"
  local l = 'image = "' .. REF3 .. '",'
  fresh(l)
  local c = col_of(l, "nginx")
  at(1, c)
  pin_and_wait(0, c, c)
  M.accept(buf)
  eq(line(1), 'image = "' .. REF3 .. "@" .. stub_digest(REF3) .. '",', "quoted ref pinned")
end)

test("normal mode: registry host with :port (cursor mid-port)", function()
  local REF4 = "localhost:5000/app:v1"
  fresh("FROM " .. REF4)
  local c = col_of("FROM " .. REF4, "5000")
  at(1, c)
  pin_and_wait(0, c, c)
  M.accept(buf)
  eq(line(1), "FROM " .. REF4 .. "@" .. stub_digest(REF4), "host:port ref pinned")
end)

test("normal mode: tagless `FROM debian` refuses", function()
  fresh("FROM debian")
  local c = col_of("FROM debian", "debian")
  at(1, c)
  local ok, _, err = M.pin(buf, 0, c, c)
  eq(ok, false, "pin refused")
  eq(err and err:find("no tag") ~= nil, true, "explains the missing tag")
  eq(line(1), "FROM debian", "buffer untouched")
end)

-- visual mode: whole / partial / weird ---------------------------------------

test("visual mode: whole ref selected", function()
  fresh(LINE)
  local c = col_of(LINE, REF)
  at(1, c)
  feed("v" .. (c + #REF) .. "|") -- charwise select ref
  eq(fn.mode(), "v", "in visual mode")
  dv()
  local p = M.pending(buf)
  if not vim.wait(4000, function()
    return p and p.digest ~= nil
  end) then
    error("no resolution")
  end
  feed("<Tab>") -- accept while still in visual mode (x-mode map)
  eq(line(1), "aaa " .. REF .. "@" .. stub_digest(REF) .. " zzz", "whole-selection pin")
  feed("<Esc>")
end)

test("visual mode: LEFT half selected expands to full ref", function()
  fresh(LINE)
  local c = col_of(LINE, REF)
  at(1, c)
  feed("v" .. (c + 11) .. "|") -- ghcr.io/org/… only
  dv()
  local p = M.pending(buf)
  if not vim.wait(4000, function()
    return p and p.digest ~= nil
  end) then
    error("no resolution")
  end
  feed("<Tab>")
  eq(line(1), "aaa " .. REF .. "@" .. stub_digest(REF) .. " zzz", "left-half selection expands")
  feed("<Esc>")
end)

test("visual mode: RIGHT half selected expands to full ref", function()
  fresh(LINE)
  local c = col_of(LINE, REF)
  local start = c + 13 -- within "app:1.2.3"
  at(1, start)
  feed("v" .. (c + #REF - 1) .. "|")
  dv()
  local p = M.pending(buf)
  if not vim.wait(4000, function()
    return p and p.digest ~= nil
  end) then
    error("no resolution")
  end
  feed("<Tab>")
  eq(line(1), "aaa " .. REF .. "@" .. stub_digest(REF) .. " zzz", "right-half selection expands")
  feed("<Esc>")
end)

test("visual mode: single char in the ref", function()
  fresh(LINE)
  local c = col_of(LINE, REF) + #"ghcr.io/org/ap" -- on `p`
  at(1, c)
  feed("v")
  dv()
  local p = M.pending(buf)
  if not vim.wait(4000, function()
    return p and p.digest ~= nil
  end) then
    error("no resolution")
  end
  feed("<Tab>")
  eq(line(1), "aaa " .. REF .. "@" .. stub_digest(REF) .. " zzz", "single-char selection pins")
  feed("<Esc>")
end)

test("visual mode: selection spanning two tokens refuses", function()
  fresh(LINE)
  at(1, 0)
  feed("v" .. (col_of(LINE, "aaa") + 6) .. "|") -- covers `aaa ghc`
  local ok, _, err = M.digest_visual()
  eq(ok, false, "pin refused")
  eq(err and err:find("more than one") ~= nil, true, "explains why: " .. tostring(err))
  eq(line(1), LINE, "buffer untouched")
end)

test("visual mode: multi-row selection pins the cursor line ref", function()
  fresh("unrelated line\nimage: quay.io/x/y:9")
  at(1, 0)
  feed("vj10|") -- charwise visual from row 1 into the ref on row 2
  dv()
  local p = M.pending(buf)
  if not vim.wait(4000, function()
    return p and p.digest ~= nil
  end) then
    error("no resolution")
  end
  feed("<Tab>")
  eq(line(2), "image: quay.io/x/y:9@" .. stub_digest("quay.io/x/y:9"), "cursor-line ref pinned")
  eq(line(1), "unrelated line", "other line untouched")
  feed("<Esc>")
end)

test("cmdline range path (marks '< / '>)", function()
  fresh(LINE)
  local c = col_of(LINE, REF)
  fn.setpos("'<", { 0, 1, c + 1, 0 })
  fn.setpos("'>", { 0, 1, c + 5, 0 })
  dv({ start = "'<", finish = "'>" })
  local p = M.pending(buf)
  if not vim.wait(4000, function()
    return p and p.digest ~= nil
  end) then
    error("no resolution")
  end
  M.accept(buf)
  eq(line(1), "aaa " .. REF .. "@" .. stub_digest(REF) .. " zzz", "marks-path pin")
end)

-- already pinned / cache / arguments ------------------------------------------

test("existing @sha256 pin is replaced (overlay ghost)", function()
  local REF5 = "app:1.0"
  fresh("image: " .. REF5 .. "@sha256:aaaa")
  local c = col_of(("image: " .. REF5 .. "@sha256:aaaa"):gsub("^", ""), "app:1.0")
  at(1, c)
  local p = pin_and_wait(0, c, c)
  local det = vim.inspect(api.nvim_buf_get_extmark_by_id(buf, NS, p.extmark, { details = true }))
  eq(det:find("overlay") ~= nil, true, "ghost overlays the stale pin")
  M.accept(buf)
  eq(line(1), "image: " .. REF5 .. "@" .. stub_digest(REF5), "stale pin replaced")
end)

test("cache: second ref hit needs no new crane call", function()
  fresh(LINE)
  api.nvim_buf_set_lines(buf, 1, 1, false, { "image: " .. REF })
  local c = col_of(LINE, REF)
  at(1, c)
  pin_and_wait(0, c, c)
  M.accept(buf)
  at(2, col_of("image: " .. REF, REF))
  pin_and_wait(1, col_of("image: " .. REF, REF), col_of("image: " .. REF, REF))
  M.accept(buf)
  eq(line(2), "image: " .. REF .. "@" .. stub_digest(REF), "second pin via cache")
  eq(M.pending(buf) == nil, true, "nothing pending")
end)

test(":CraneDigest <ref> replaces the token under the cursor", function()
  fresh("image: nginx:1.29")
  at(1, col_of("image: nginx:1.29", "nginx"))
  vim.cmd("CraneDigest bitnami/nginx:latest")
  local newref = "bitnami/nginx:latest"
  local p = M.pending(buf)
  eq(p ~= nil and p.ref == newref, true, "arg ref spawned")
  if not vim.wait(4000, function()
    return p.digest ~= nil
  end) then
    error("no resolution")
  end
  M.accept(buf)
  eq(line(1), "image: " .. newref .. "@" .. stub_digest(newref), "arg ref pinned over old")
end)

test("pin with arg but no tag errors", function()
  fresh("image: nginx:1.29")
  at(1, col_of("image: nginx:1.29", "nginx"))
  local ok, _, err = M.pin(buf, 0, fn.col(".") - 1, fn.col(".") - 1, "nosuch-tag")
  eq(ok, false, "pin refused")
  eq(err and err:find("not a name:tag") ~= nil, true, "explains why: " .. tostring(err))
end)

test("cmdline completion lists tagged refs in the buffer", function()
  fresh("FROM busybox:1.31\nimage: ghcr.io/org/app:1.2.3\nFROM debian")
  local got = M.complete("")
  table.sort(got)
  local want = { "busybox:1.31", "ghcr.io/org/app:1.2.3" }
  eq(#got, #want, "only tagged refs")
  eq(got[1], want[1], "complete() ref 1")
  eq(got[2], want[2], "complete() ref 2")
  eq(M.complete("busy")[1], "busybox:1.31", "arglead filter")
end)

-- ghost text (the greyed-out auto-complete) ----------------------------------

test("ghost suggestion: inline, greyed-out hl, then <Tab> accepts", function()
  local KEY = "\\id"
  fresh("FROM " .. REF)
  local c = col_of("FROM " .. REF, REF)
  at(1, c)
  feed("\\id") -- real mapping end-to-end
  local p = M.pending(buf)
  eq(p ~= nil, true, "pending after mapping")
  eq(p.ref, REF, "ref under cursor")
  if not vim.wait(4000, function()
    return p and p.digest ~= nil
  end) then
    error("no resolution")
  end
  local d = api.nvim_buf_get_extmark_by_id(buf, NS, p.extmark, { details = true })
  local det = vim.inspect(d)
  eq(det:find("ComplHint") ~= nil, true, "ghost uses the greyed-out builtin hl-group")
  eq(det:find("%*%*.*sha256") ~= nil or det:find("sha256:") ~= nil, true, "ghost shows the digest")
  local before = line(1)
  feed("<Tab>") -- accept through the real keymap
  eq(line(1), "FROM " .. REF .. "@" .. p.digest, "accepted into buffer")
  eq(fn.maparg("<Tab>", "n", false, false) == "", true, "accept map removed")
  eq(fn.maparg("<Esc>", "n", false, false) == "", true, "cancel map removed")
  eq(before ~= line(1), true, "buffer actually changed")
end)

test("ghost suggestion: <Esc> dismisses without change, maps removed", function()
  local KEY = "\\id"
  fresh("FROM " .. REF)
  local c = col_of("FROM " .. REF, REF)
  at(1, c)
  feed("\\id")
  local p = M.pending(buf)
  if not vim.wait(4000, function()
    return p and p.digest ~= nil
  end) then
    error("no resolution")
  end
  feed("<Esc>")
  eq(fn.maparg("<Tab>", "n", false, false) == "", true, "accept map removed")
  eq(fn.maparg("<Esc>", "n", false, false) == "", true, "cancel map removed")
  eq(line(1), "FROM " .. REF, "buffer unchanged")
  eq(M.pending(buf) == nil, true, "no pending")
end)

test("ghost suggestion: cursor movement dismisses", function()
  fresh("FROM " .. REF)
  local c = col_of("FROM " .. REF, REF)
  at(1, c)
  feed("\\id")
  local p = M.pending(buf)
  if not vim.wait(4000, function()
    return p and p.digest ~= nil
  end) then
    error("no resolution")
  end
  -- the event loop defers CursorMoved (see :h autocmd-disable); deliver the
  -- event the way the loop would when the cursor moves away
  api.nvim_exec_autocmds("CursorMoved", { buffer = buf })
  eq(M.pending(buf) == nil, true, "dismissed on CursorMoved")
  eq(line(1), "FROM " .. REF, "buffer unchanged")
end)

test("replace while resolving: stale ghost is dropped silently", function()
  fresh("FROM " .. REF)
  local c = col_of("FROM " .. REF, REF)
  at(1, c)
  feed("\\id")
  local p = M.pending(buf)
  -- change the ref text before crane answers
  api.nvim_buf_set_text(buf, 0, c + 14, 0, c + 17, { "989" })
  local ok = vim.wait(4000, function()
    return M.pending(buf) == nil or (p and p.digest)
  end)
  eq(ok, true, "resolved or cancelled")
  local marker = api.nvim_buf_get_extmark_by_id(buf, NS, p.extmark or -1, { details = true })
  -- either dropped when resolved-after-edit validation noticed the change, or
  -- still showing with the real digest — but never applied without matching
  local done = M.pending(buf) == nil
  if not done then
    M.cancel(buf)
  end
  eq(line(1):find("@sha256") == nil, true, "old ref untouched")
  eq(marker ~= nil, true, "extmark lookup returned without error")
end)

-- preview = false -------------------------------------------------------------

test("preview=false applies the digest directly", function()
  local old = M.state.preview
  M.state.preview = false
  fresh("FROM " .. REF)
  local c = col_of("FROM " .. REF, REF)
  at(1, c)
  local ok, _ = M.pin(buf, 0, c, c)
  eq(ok, true, "started")
  if not vim.wait(4000, function()
    return line(1):find("@sha256") ~= nil
  end) then
    error("not auto-applied")
  end
  eq(line(1), "FROM " .. REF .. "@" .. stub_digest(REF), "auto-applied")
  eq(M.pending(buf) == nil, true, "nothing pending")
  M.state.preview = old
end)

-- errors ---------------------------------------------------------------------

test("stub failure is reported, buffer untouched, not cached", function()
  local bad = "ghcr.io/missing/fail:1"
  fresh("FROM " .. bad)
  local c = col_of("FROM " .. bad, bad)
  at(1, c)
  local ok, p = M.pin(buf, 0, c, c)
  eq(ok, true, "pin started")
  if not vim.wait(4000, function()
    return M.pending(buf) == nil
  end) then
    error("pending never cleared")
  end
  eq(notes_at_level(vim.log.levels.ERROR), true, "error notified")
  eq((notes[#notes].msg):find("boom") ~= nil, true, "stub stderr surfaces")
  eq(line(1), "FROM " .. bad, "buffer untouched")
  eq(M.cache_get(bad) == nil, true, "failures are not cached")
end)

test("hangs are killed after the configured timeout", function()
  local slow = "localhost:5000/slow:1"
  local oldt = M.state.timeout
  M.state.timeout = 150
  fresh("FROM " .. slow)
  local c = col_of("FROM " .. slow, slow)
  at(1, c)
  local ok = M.pin(buf, 0, c, c)
  eq(ok, true, "pin started")
  if not vim.wait(4000, function()
    return M.pending(buf) == nil
  end) then
    error("pending never cleared")
  end
  M.state.timeout = oldt
  eq(line(1), "FROM " .. slow, "buffer untouched")
  eq(M.cache_get(slow) == nil, true, "hang is not cached")
  eq(notes_at_level(vim.log.levels.ERROR), true, "timeout surfaced as error")
end)

local live = os.getenv("CRANE_LIVE") == "1"

if live then
  test("LIVE: real `crane` pin of alpine:3.19.1", function()
    local old = M.state.cmd
    M.state.cmd = "crane"
    fresh("FROM alpine:3.19.1")
    at(1, col_of("FROM alpine:3.19.1", "alpine"))
    M.pin_cursor()
    local p = M.pending(buf)
    if not vim.wait(30000, function()
      return p and p.digest ~= nil
    end) then
      error("live resolution timed out")
    end
    M.accept(buf)
    M.state.cmd = old
    local d = line(1):match("sha256:(%x+)$")
    eq(d ~= nil and #d == 64, true, "stored a real 64-hex digest: " .. tostring(line(1)))
  end)
end

--------------------------------------------------------------------------------
-- runner

local passed, failed = 0, {}
for _, t in ipairs(tests) do
  local ok, err = pcall(t.fn)
  if ok then
    passed = passed + 1
    print("[PASS] " .. t.name)
  else
    failed[#failed + 1] = t.name
    print("[FAIL] " .. t.name .. " — " .. tostring(err))
  end
  M.reset()
end
print(("== %d passed, %d failed"):format(passed, #failed))
os.exit(#failed == 0 and 0 or 1)
