-- crane_digest: pin a Docker image ref to its current manifest digest.
--
-- Runs `crane digest <name:tag>` (go-containerregistry) and appends the digest
-- it reports right now:
--
--     name:tag  →  name:tag@sha256:…
--
-- A ref that is already pinned (…@sha256:hex) is re-resolved and the stale pin
-- is replaced. Resolution is async; once it lands, a greyed-out ghost
-- suggestion appears at the ref (the same hl-group as Nvim's built-in ghost
-- completion, `ComplHint` by default). `<Tab>`/`<CR>` accepts, `<Esc>` or any
-- cursor move dismisses. `preview = false` applies the digest directly.
--
-- Normal mode:  <leader>id        expands the ref around the cursor, so the
--                                 cursor may sit on the start/middle/end.
-- Visual mode:  <leader>id        the ref containing the selection; a partial
--                                 selection expands to the full ref. `V` acts
--                                 like normal mode.
-- :CraneDigest                    same as the mapping (cmdline accepts a
--                                 visual range too).
-- :CraneDigest name:tag           resolve {ref} and write `name:tag@sha256:…`
--                                 over the token under the cursor. The
--                                 cmdline completes with refs in the buffer.

local api = vim.api
local fn = vim.fn

local M = {}

local NS = api.nvim_create_namespace("crane_digest")
local AUG = api.nvim_create_augroup("crane_digest", { clear = true })

-- Reference grammar handled (subset of the docker/crane grammar):
--   [host[:port]/]name[/path…]:tag[@sha256:hex]
-- Host/path/tag parts may also use `.`, `-`, `_`. `crane` defaults a missing
-- tag to `latest`, we require an explicit `:tag` instead — otherwise the YAML
-- key `image:` would happily be resolved as the image `image` (latest).

local REFCHAR = "[A-Za-z0-9_@:/.-]" -- one character of a reference
local SEGMENT = "^[A-Za-z0-9._-]+$" -- one name/tag/path segment
local PORT = "^%d+$"
local TAG_PAT = "^[A-Za-z0-9_][A-Za-z0-9._%-]*$"
-- separators that can never END a reference (`image:` YAML key, `app:@`, …)
local TRAIL = { [":"] = true, ["@"] = true, ["/"] = true, ["."] = true, ["-"] = true, ["_"] = true }

local state = {
  cmd = "crane", -- binary to run: name on $PATH or absolute path
  timeout = 15000, -- ms before the `crane digest` call is killed
  key = "<leader>id", -- mapping lhs (normal+visual); false to disable
  preview = true, -- ghost suggestion + <Tab> before applying; false = apply
  hl = "ComplHint", -- greyed-out highlight of the ghost suggestion
  cache = true, -- remember ref → digest for the session
  keys = { accept = { "<Tab>", "<CR>" }, cancel = { "<Esc>" } },
}

local pending = {} -- [bufnr] = currently shown suggestion
local cache = {} -- [ref] = digest
local gen = {} -- [bufnr] = monotonic counter to discard stale resolutions

--- @class crane_digest.Pending
--- @field buf integer
--- @field row integer          0-based line
--- @field s integer            0-based inclusive byte col of the ref span
--- @field e integer            0-based exclusive byte col of the ref span
--- @field ref_text string      exact text of the span when it was pinned
--- @field ref string           ref resolved with crane (no digest)
--- @field gen integer          generation, bumped on every re-trigger
--- @field digest? string       "sha256:…" once crane answered
--- @field extmark? integer     id of the ghost extmark
--- @field win integer          window to move the cursor to after accepting
--- @field overlay_col? integer ghost overlays an existing stale pin
--- @field maps string[]        lhs of the temporary buffer maps

--------------------------------------------------------------------------------
-- Reference parsing

local function isref(ch)
  return ch ~= nil and ch:match(REFCHAR) ~= nil
end

--- Expand the (possibly partial) reference span on {line} to the full ref.
--- The cursor/selection may land on the start, middle or end of the ref; the
--- span grows outwards over reference characters only, so quotes, YAML keys,
--- commas etc. never leak in.
--- @param line string
--- @param from integer 0-based inclusive byte col
--- @param to integer 0-based inclusive byte col
--- @return {s:integer, e:integer, text:string}?, string?      (span, error)
local function find_ref(line, from, to)
  local s, e = from + 1, to + 1 -- 1-based inclusive
  if s > e then
    s, e = e, s
  end
  if s > #line then
    return nil, "cursor is not on a name:tag reference"
  end

  -- the selection may start/end on a space or quote: pull the edges onto ref
  -- characters first
  while s <= e and not isref(line:sub(s, s)) do
    s = s + 1
  end
  while e >= s and not isref(line:sub(e, e)) do
    e = e - 1
  end
  if s > e then
    return nil, "cursor is not on a name:tag reference"
  end

  -- grow outwards to the full ref
  while s > 1 and isref(line:sub(s - 1, s - 1)) do
    s = s - 1
  end
  while e < #line and isref(line:sub(e + 1, e + 1)) do
    e = e + 1
  end

  -- drop trailing separators that cannot end a ref (`image:` YAML key, …)
  while e >= s and TRAIL[line:sub(e, e)] do
    e = e - 1
  end

  local text = line:sub(s, e)
  if text == "" then
    return nil, "cursor is not on a name:tag reference"
  end
  -- growing from two separate words (e.g. a selection across a space) would
  -- produce a span with whitespace — not a single reference
  if text:find("%s") then
    return nil, "selection spans more than one token, not a single reference"
  end
  return { s = s - 1, e = e, text = text } -- 0-based half-open span
end

--- Validate a ref body: `comp(:port)?(/comp)*` — segment checks instead of a
--- regex, because Lua patterns cannot quantify a `(...)` group.
--- @param name string
--- @return boolean
local function valid_name(name)
  local first, rest = name:match("^([^/]+)(.*)$")
  if not first then
    return false
  end
  local host, port = first:match("^(.+):(%d+)$") -- optional registry :port
  local body = host or first
  if not body:match(SEGMENT) then
    return false
  end
  if port and not port:match(PORT) then
    return false
  end
  -- `rest` must be exactly a run of `/segment` (no trailing slash, no `//`)
  return (rest:gsub("/[^/]+", "")) == ""
end

--- Split `name[:tag]… [@sha256:hex]` text. Returns nil when there is no `:tag`.
--- @param text string
--- @return {ref:string, name:string, tag:string, digest:string?}?
local function split_ref(text)
  if text == "" then
    return nil
  end
  local name, digest = text:match("^(.-)@(sha256:[0-9a-fA-F]+)$")
  if not name then
    name = text
  end
  local base, tag = name:match("^(.+):([A-Za-z0-9._-]+)$")
  if not base or base == "" then
    return nil
  end
  if valid_name(base) and tag:match(TAG_PAT) then
    return { ref = name, name = base, tag = tag, digest = digest }
  end
end

--------------------------------------------------------------------------------
-- Notifications / crane

local function notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "crane-digest" })
end

--- Run `crane digest <ref>` and call back with (err, "sha256:…").
--- @param ref string
--- @param cb fun(err: string?, digest: string?)
local function crane(ref, cb)
  local ok, task = pcall(vim.system, { state.cmd, "digest", ref }, {
    text = true,
    timeout = state.timeout > 0 and state.timeout or nil,
  }, function(res)
    -- on_exit may run in a fast event context; defer to the main loop
    vim.schedule(function()
      local err ---@type string?
      if res.code ~= 0 then
        local msg = (res.stderr or res.stdout or ""):gsub("[\r\n]+$", "")
        if msg ~= "" then
          err = msg
        elseif res.signal then
          err = ("%s was killed (signal %s)"):format(state.cmd, tostring(res.signal))
        else
          err = ("%s exited with code %s"):format(state.cmd, tostring(res.code or "?"))
        end
      end
      local digest ---@type string?
      if not err then
        digest = ((res.stdout or ""):gsub("%s+", ""))
      end
      if not err and not digest:match("^sha256:[0-9a-f]+$") then
        err = "unexpected `crane digest` output: " .. (digest == "" and "(empty)" or digest)
        digest = nil
      end
      cb(err, digest)
    end)
  end)
  if not ok then
    cb(("could not run %s: %s"):format(state.cmd, tostring(task)), nil)
  end
end

--------------------------------------------------------------------------------
-- Ghost suggestion

--- Where does the ghost go? Over an existing stale pin (replaces its display)
--- or inline right after the ref.
--- @param p crane_digest.Pending
--- @return string pos_name, integer col (0-based byte col)
local function ghost_target(p)
  if p.overlay_col then
    return "overlay", p.overlay_col
  end
  return "inline", p.e
end

--- (Re)lay the ghost extmark with {text}.
--- @param p crane_digest.Pending
--- @param text string
local function lay_ghost(p, text)
  local buf = p.buf
  pcall(api.nvim_buf_del_extmark, buf, NS, p.extmark)
  local lines = api.nvim_buf_get_lines(buf, p.row, p.row + 1, false)
  if not lines or #lines == 0 then
    return
  end
  local pos_name, col = ghost_target(p)
  p.extmark = api.nvim_buf_set_extmark(buf, NS, p.row, math.min(col, #lines[1]), {
    virt_text = { { text, state.hl } },
    virt_text_pos = pos_name,
    hl_mode = "combine",
    priority = 200,
  })
end

--------------------------------------------------------------------------------
-- Accept / dismiss

local function arm_maps(buf)
  local p = pending[buf]
  p.maps = {}
  for _, k in ipairs(state.keys.accept) do
    vim.keymap.set({ "n", "x" }, k, function()
      M.accept(buf)
    end, {
      buffer = buf,
      desc = "crane_digest: accept pin",
    })
    p.maps[#p.maps + 1] = k
  end
  for _, k in ipairs(state.keys.cancel) do
    vim.keymap.set("n", k, function()
      M.cancel(buf)
    end, {
      buffer = buf,
      desc = "crane_digest: dismiss pin",
    })
    p.maps[#p.maps + 1] = k
  end
end

local function free_maps(p)
  for _, k in ipairs(p.maps or {}) do
    pcall(vim.keymap.del, "n", k, { buffer = p.buf })
  end
end

--- Drop the pending suggestion (ghost text gone, temporary maps removed).
--- @param buf integer?
function M.cancel(buf)
  buf = buf or 0
  local p = pending[buf]
  if not p then
    return
  end
  pending[buf] = nil
  pcall(api.nvim_buf_del_extmark, buf, NS, p.extmark)
  free_maps(p)
end

--- Apply the pending suggestion: write `ref@sha256:…` over the ref span.
--- @param buf integer?
--- @return boolean, string? applied, error
function M.accept(buf)
  buf = buf or 0
  local p = pending[buf]
  if not p then
    return false, "no pending crane digest suggestion"
  end
  if not p.digest then
    notify(("crane: still resolving %s…"):format(p.ref))
    return false
  end
  local line = api.nvim_buf_get_lines(buf, p.row, p.row + 1, false)[1]
  if not line or line:sub(p.s + 1, p.e) ~= p.ref_text then
    -- the ref moved/changed while crane was running: nothing sensible to do
    M.cancel(buf)
    return false, "the reference changed while `crane digest` was running"
  end
  local new_ref = p.ref .. "@" .. p.digest

  pending[buf] = nil -- first: queued autocmds must see "nothing pending"
  pcall(api.nvim_buf_del_extmark, buf, NS, p.extmark)
  api.nvim_buf_set_text(buf, p.row, p.s, p.row, p.e, { new_ref })
  if p.win and api.nvim_win_is_valid(p.win) and api.nvim_win_get_buf(p.win) == buf then
    api.nvim_win_set_cursor(p.win, { p.row + 1, p.s + #new_ref })
  end
  free_maps(p)
  return true
end

--------------------------------------------------------------------------------
-- Resolving

--- Resolve and pin the reference on {buf} line {row} spanning byte cols
--- [from, to] (inclusive, 0-based). With {arg} the given `name:tag` is
--- resolved and written over the span instead.
--- @param buf integer 0 = current
--- @param row integer 0-based
--- @param from integer 0-based inclusive byte col
--- @param to integer 0-based inclusive byte col
--- @param arg? string explicit `name:tag` to resolve instead
--- @return boolean, crane_digest.Pending?, string? ok, pending, error
function M.pin(buf, row, from, to, arg)
  if buf == 0 or buf == nil then
    buf = api.nvim_get_current_buf()
  end
  if not api.nvim_buf_is_valid(buf) then
    return false, nil, "invalid buffer"
  end
  local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
  if not line then
    return false, nil, "line out of range"
  end

  local info, why = find_ref(line, from, to)
  if not info then
    notify(why, vim.log.levels.WARN)
    return false, nil, why
  end

  local split = split_ref(info.text)
  local arg_split = arg and split_ref(arg) or nil
  if arg and not arg_split then
    local err = ("`%s` is not a name:tag reference"):format(arg)
    notify(err, vim.log.levels.WARN)
    return false, nil, err
  end
  if not arg and not split then
    local err = ("no tag in `%s` — append one first, like `:1.25`"):format(info.text)
    notify(err, vim.log.levels.WARN)
    return false, nil, err
  end

  -- ref handed to crane: the explicit arg, or the ref w/o its stale pin
  local ref = arg_split and arg_split.ref or split.ref

  M.cancel(buf) -- replaces any pending suggestion before claiming a new one
  gen[buf] = (gen[buf] or 0) + 1
  local p = {
    buf = buf,
    row = row,
    s = info.s,
    e = info.e,
    ref_text = info.text,
    ref = ref,
    gen = gen[buf],
    win = api.nvim_get_current_win(),
    -- overlay an existing stale pin only when it belongs to the buffer ref
    -- itself (an explicit arg just appends after the old text)
    overlay_col = (not arg and split and split.digest) and (info.s + #split.ref) or nil,
  }
  pending[buf] = p
  arm_maps(buf)

  if state.preview then
    lay_ghost(p, "@…")
  end -- pending placeholder

  local already = state.cache and cache[ref] or nil
  if already then
    p.digest = already
    if state.preview then
      lay_ghost(p, "@" .. already)
    else
      M.accept(buf)
    end
    return true, p
  end

  if not state.preview then
    notify(("crane: resolving %s…"):format(ref))
  end
  crane(ref, function(err, digest)
    if state.cache and digest then
      cache[ref] = digest
    end
    if not (p.gen == gen[buf] and pending[buf] == p and api.nvim_buf_is_valid(buf)) then
      return -- superseded / dismissed / buffer gone
    end
    if err then
      M.cancel(buf)
      notify(("crane: %s"):format(err), vim.log.levels.ERROR)
      return
    end
    local l = api.nvim_buf_get_lines(buf, p.row, p.row + 1, false)[1]
    if not l or l:sub(p.s + 1, p.e) ~= p.ref_text then
      M.cancel(buf) -- ref changed under our feet while waiting
      return
    end
    p.digest = digest
    if state.preview then
      lay_ghost(p, "@" .. digest)
    else
      M.accept(buf)
    end
  end)
  return true, p
end

--------------------------------------------------------------------------------
-- Entry points

local function is_visual()
  local m = fn.mode()
  if m == "\22" then
    return true
  end -- blockwise
  local kind = m:sub(1, 1)
  if kind == "n" and #m > 1 then
    kind = m:sub(2, 2)
  end -- niV, nV…
  return kind == "v" or kind == "V"
end

--- Pin the ref under the cursor; with {arg}, resolve {arg} over it instead.
--- @param arg? string
--- @return boolean, string?  started, error
function M.pin_cursor(arg)
  local row, col = unpack(api.nvim_win_get_cursor(0))
  return M.pin(0, row - 1, col, col, arg)
end

--- Pin the ref containing the visual selection (character or block wise).
--- Uses marks `v` + `.` by default, or {opts.start}/{opts.finish} (e.g.
--- `'<` / `'>` when invoked from the cmdline). Multi-row selections pin the
--- ref under the cursor on its own line.
--- @param opts? {start: string?, finish: string?}
--- @return boolean, string?  started, error
function M.digest_visual(opts)
  opts = opts or {}
  local a = fn.getpos(opts.start or "v")
  local b = fn.getpos(opts.finish or ".")
  if a[2] == b[2] and a[2] > 0 then
    local from, to = a[3] - 1, b[3] - 1
    if from > to then
      from, to = to, from
    end
    return M.pin(0, a[2] - 1, from, to)
  end
  local row, col = unpack(api.nvim_win_get_cursor(0))
  return M.pin(0, row - 1, col, col)
end

--- Mode-aware entry point, used by the mapping.
--- @return boolean, string?  started, error
function M.trigger()
  if is_visual() then
    return M.digest_visual()
  end
  return M.pin_cursor()
end

--- Refs found in the current buffer, for `:CraneDigest` cmdline completion.
--- @param arglead string
--- @return string[]
function M.complete(arglead)
  local out, seen = {}, {}
  for _, l in ipairs(api.nvim_buf_get_lines(0, 0, -1, false)) do
    local start = 1
    while true do
      local s, e = l:find("[A-Za-z0-9_@:/.-]+", start)
      if not s then
        break
      end
      start = e + 1
      local text = l:sub(s, e)
      while TRAIL[text:sub(-1)] do
        text = text:sub(1, -2)
      end
      local split = split_ref(text)
      if split and not seen[split.ref] and text:sub(1, #arglead or 0) == (arglead or "") then
        seen[split.ref] = true
        out[#out + 1] = split.ref
      end
    end
  end
  return out
end

--------------------------------------------------------------------------------
-- Introspection (tests, debugging)

--- The pending suggestion of a buffer, if any.
--- @param buf integer? 0 = current
--- @return crane_digest.Pending?
function M.pending(buf)
  return pending[vim._resolve_bufnr(buf or 0)]
end

--- Live config (tests and tweaking).
M.state = state

--- Cached digest for a ref, if resolved before.
--- @param ref string
--- @return string?
function M.cache_get(ref)
  return state.cache and cache[ref] or nil
end

--- Drop all pending suggestions and cached digests (test convenience).
function M.reset()
  for buf in pairs(pending) do
    M.cancel(buf)
  end
  pending = {}
  cache = {}
  gen = {}
end

--------------------------------------------------------------------------------
-- Setup

--- @class crane_digest.SetupOpts
--- @field cmd? string         crane binary (default "crane")
--- @field timeout? integer    ms before `crane digest` is killed
--- @field key? string|false   mapping lhs, default "<leader>id"; false = off
--- @field preview? boolean    ghost suggestion before applying (default true)
--- @field hl? string          highlight group of the ghost (default ComplHint)
--- @field cache? boolean      remember ref → digest for the session
--- @field keys? {accept: string[]?, cancel: string[]?}

--- @param opts? crane_digest.SetupOpts
function M.setup(opts)
  local cfg = opts or {}
  for k, v in pairs(cfg) do
    state[k] = v
  end
  if cfg.keys and cfg.keys.accept then
    state.keys.accept = cfg.keys.accept
  end
  if cfg.keys and cfg.keys.cancel then
    state.keys.cancel = cfg.keys.cancel
  end

  if state.key then
    vim.keymap.set({ "n", "x" }, state.key, function()
      M.trigger()
    end, {
      desc = "Crane digest (pin image)",
    })
  end

  api.nvim_create_user_command("CraneDigest", function(o)
    if o.args ~= "" then
      M.pin_cursor(o.args)
    elseif o.range > 0 then
      M.digest_visual({ start = "'<", finish = "'>" })
    else
      M.pin_cursor()
    end
  end, {
    nargs = "?",
    range = true,
    desc = "Pin a Docker image ref with its `crane digest` sha256",
    complete = function(arglead)
      return M.complete(arglead)
    end,
  })

  -- while a suggestion is pending, wandering off dismisses it
  api.nvim_create_autocmd({ "CursorMoved", "InsertEnter", "ModeChanged", "BufUnload" }, {
    group = AUG,
    desc = "crane_digest: dismiss pending suggestion",
    callback = function(e)
      if pending[e.buf] then
        M.cancel(e.buf)
      end
    end,
  })

  if fn.executable(state.cmd) == 0 then
    notify(
      (state.cmd:find("[/\\%s]") and ("`%s`"):format(state.cmd) or "`%s` on $PATH"):format(state.cmd)
        .. " not found — append a tag like :1.0 and set `opts.cmd` otherwise",
      vim.log.levels.WARN
    )
  end
end

return M
