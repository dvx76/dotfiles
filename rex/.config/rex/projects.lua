-- projects.lua: native project picker (⌘⇧O).
--
-- Step 1: pick a git repo under ~/dev. Each row shows the repo name, its
--         group (parent folders) on the right, and for open sessions the
--         state of their agents (⏸ waiting, ⟳ working, ✓ done, ✗ error) and
--         the git branch (● = uncommitted changes). Order: sessions with an
--         agent waiting on you, pinned projects (★), open sessions, then by
--         how often and how recently you opened them.
--         Pins live in ~/.local/state/rex/projects/pinned, outside the
--         dotfiles repo so repo names stay private (one path relative to
--         ~/dev per line); toggle them from step 2.
-- Step 2: pick what to open there: switch to the session, a new tab with a
--         shell / Claude / OpenCode, a split, a layout, or a new worktree with
--         Claude in it.
--
-- A project's session is the one labelled after its folder (or parent/folder
-- when two repos share a folder name), same as bin/project-picker.
-- The repo list comes from `bin/project-picker --list`, cached in
-- ~/.local/state/rex/projects/repos and refreshed in the background.

local HOME     = os.getenv("HOME")
local ROOT     = os.getenv("PROJECTS_ROOT") or (HOME .. "/dev")
local LISTER   = HOME .. "/.config/rex/bin/project-picker"
local STATE    = HOME .. "/.local/state/rex/projects"
local CACHE    = STATE .. "/repos"
local HISTORY  = STATE .. "/history"
local PINNED   = STATE .. "/pinned"
local SHELL    = "com.superlogical.terminal.shell"
local TERMINAL = "com.superlogical.terminal"

---------------------------------------------------------------------------
-- small helpers

local function read_lines(path)
  local t, f = {}, io.open(path, "r")
  if f then
    for line in f:lines() do if line ~= "" then t[#t + 1] = line end end
    f:close()
  end
  return t
end

local function sh_quote(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function tilde(path)
  if path:sub(1, #HOME) == HOME then return "~" .. path:sub(#HOME + 1) end
  return path
end

---------------------------------------------------------------------------
-- repo list (cached)

local function refresh_cache()
  rex.exec.start({ "sh", "-c",
    'mkdir -p "$1" && "$2" --list > "$3.tmp" && mv "$3.tmp" "$3"',
    "sh", STATE, LISTER, CACHE }, { detach = true })
end

local function repos()
  local list = read_lines(CACHE)
  if #list == 0 then
    local r = rex.exec({ LISTER, "--list" }, { timeout = 20 })
    if r and r.ok then
      for line in r.stdout:gmatch("[^\n]+") do list[#list + 1] = line end
    end
  end
  refresh_cache()
  return list
end

-- Session label for each repo: the folder name, or parent/folder when
-- several repos share that folder name.
local function labels_for(list)
  local count = {}
  for _, p in ipairs(list) do
    local name = p:match("([^/]+)$")
    count[name] = (count[name] or 0) + 1
  end
  local labels = {}
  for _, p in ipairs(list) do
    local name = p:match("([^/]+)$")
    local parent = p:match("([^/]+)/[^/]+$")
    labels[p] = (count[name] > 1 and parent) and (parent .. "/" .. name) or name
  end
  return labels
end

---------------------------------------------------------------------------
-- frecency history: "relpath<TAB>count<TAB>last_epoch" per line

local function history_read()
  local h = {}
  for _, line in ipairs(read_lines(HISTORY)) do
    local p, c, t = line:match("^(.-)\t(%d+)\t(%d+)$")
    if p then h[p] = { count = tonumber(c), last = tonumber(t) } end
  end
  return h
end

local function history_bump(project)
  local h = history_read()
  local e = h[project] or { count = 0, last = 0 }
  e.count, e.last = e.count + 1, os.time()
  h[project] = e
  rex.exec({ "mkdir", "-p", STATE })
  local f = io.open(HISTORY, "w")
  if not f then return end
  for p, v in pairs(h) do f:write(p, "\t", v.count, "\t", v.last, "\n") end
  f:close()
end

---------------------------------------------------------------------------
-- pins: one project path (relative to ~/dev) per line, # for comments

local function pins_read()
  local set, order = {}, {}
  for _, line in ipairs(read_lines(PINNED)) do
    local p = line:match("^%s*(.-)%s*$")
    if p ~= "" and p:sub(1, 1) ~= "#" and not set[p] then
      set[p] = true
      order[#order + 1] = p
    end
  end
  return set, order
end

local function pin_toggle(project)
  local set, order = pins_read()
  rex.exec({ "mkdir", "-p", STATE })
  local f = io.open(PINNED, "w")
  if not f then return end
  f:write("# Pinned projects for the ⌘⇧O picker (paths relative to ~/dev).\n")
  for _, p in ipairs(order) do
    if p ~= project then f:write(p, "\n") end
  end
  if not set[project] then f:write(project, "\n") end
  f:close()
end

---------------------------------------------------------------------------
-- git: branch and whether the worktree has uncommitted changes

local function git_info(dir)
  local r = rex.exec({ "git", "-C", dir, "status", "--porcelain=v1", "--branch",
    "--untracked-files=normal" }, { timeout = 2 })
  if r == nil or not r.ok then return nil end
  local head, dirty = nil, false
  for line in r.stdout:gmatch("[^\n]+") do
    if line:sub(1, 3) == "## " then
      head = line:sub(4)
      head = head:match("^No commits yet on (.+)$") or head
      head = head:match("^(.-)%.%.%.") or head:match("^(%S+)") or head
      if head == "HEAD" then head = "detached" end
    else
      dirty = true
    end
  end
  if head == nil then return nil end
  return head .. (dirty and " ●" or "")
end

local function frecency(e)
  if not e then return 0 end
  local age = os.time() - e.last
  local w = age < 3600 and 4 or age < 86400 and 2 or age < 7 * 86400 and 1 or 0.5
  return e.count * w
end

---------------------------------------------------------------------------
-- sessions and agent state

local function view_of(session_id)
  return rex.session.view{ session_id = session_id }
end

local function focused_block(view)
  for _, w in ipairs(view and view.windows or {}) do
    if w.window_id == view.active_window_id then return w.focused_block_id end
  end
end

-- Root program-status record of every terminal in the session. Child records
-- (ids like "b9lvtny1e", e.g. Claude Code background tasks) are ignored so an
-- idle agent with a background job doesn't count as working.
local function agent_counts(session_id)
  local n = { blocked = 0, working = 0, done = 0, error = 0 }
  local blocks = rex.session.list_blocks{ session_id = session_id }
  for _, b in ipairs(blocks and blocks.blocks or {}) do
    if b.creator_name == TERMINAL then
      local st = rex.call("block.method", {
        session_id = session_id, block_id = b.block_id, method = "program_status",
      })
      for _, r in ipairs(st and st.records or {}) do
        if r.id == nil and n[r.state] then n[r.state] = n[r.state] + 1 end
      end
    end
  end
  return n
end

local function status_detail(n)
  local parts = {}
  if n.blocked > 0 then parts[#parts + 1] = "⏸ " .. n.blocked end
  if n.error   > 0 then parts[#parts + 1] = "✗ " .. n.error end
  if n.working > 0 then parts[#parts + 1] = "⟳ " .. n.working end
  if n.done    > 0 then parts[#parts + 1] = "✓ " .. n.done end
  if #parts == 0 then return nil end
  return table.concat(parts, "  ")
end

---------------------------------------------------------------------------
-- opening things

local function block(cwd, input, label)
  local options = { cwd = cwd }
  if input then options.initial_input = input .. "\r" end
  local l = rex.layout.block{ flavor = SHELL, options = options }
  if label then l.block.label = label end
  return l
end

local function show(session_id, window_id)
  if window_id == nil then
    local v = view_of(session_id)
    window_id = v and v.active_window_id or nil
  end
  rex.client.queue("session.select", { session_id = session_id, window_id = window_id })
end

-- Open `layout` as a new tab in the project's session, creating the session
-- (with the layout as its first tab) when it doesn't exist yet.
local function open_tab(p, layout, tab_label)
  if p.session_id == nil then
    local r, err = rex.call("session.create", {
      label = p.label,
      initial_windows = { { layout = layout, window_label = tab_label } },
    })
    if r == nil then error(err, 0) end
    show(r.session_id or (r.session and r.session.session_id))
    return
  end
  local r, err = rex.session.new_window{
    session_id = p.session_id, layout = layout, window_label = tab_label, focus = true,
  }
  if r == nil then error(err, 0) end
  show(p.session_id, r.window_id)
end

local function open_split(p, layout, direction)
  local v = view_of(p.session_id)
  local anchor = focused_block(v)
  if anchor == nil then return open_tab(p, layout) end
  local _, err = rex.session.new_split{
    session_id = p.session_id, anchor_id = anchor, direction = direction,
    side = "after", layout = layout, focus = true,
  }
  if err ~= nil then error(err, 0) end
  show(p.session_id)
end

local function ask_prompt(title)
  local text = rex.ui.input{
    title = title, placeholder = "Optional first prompt (empty for none)",
    confirm = "Start",
  }
  if text == nil then return nil end -- cancelled
  return text
end

local function agent_cmd(agent, prompt)
  if prompt and prompt ~= "" then return agent .. " " .. sh_quote(prompt) end
  return agent
end

---------------------------------------------------------------------------
-- step 2: what to open

local function choose_and_open(p)
  local open = p.session_id ~= nil
  local items = {}
  local function add(id, title, icon, subtitle)
    items[#items + 1] = { id = id, title = title, icon = icon, subtitle = subtitle }
  end
  if open then
    add("switch", "Switch to session", "terminal", p.subtitle)
  else
    add("switch", "Open session (shell)", "terminal", tilde(p.dir))
  end
  add("claude",        "New tab: Claude",                "code")
  add("claude_prompt", "New tab: Claude with a prompt…", "code")
  add("opencode",      "New tab: OpenCode",              "code")
  add("shell",         "New tab: shell",                 "plus")
  add("claude_shell",  "New tab: Claude + shell below",  "code")
  if open then
    add("split_right", "Split right: shell", "terminal", "beside the focused pane")
    add("split_below", "Split below: shell", "terminal", "under the focused pane")
  end
  add("worktree", "New worktree + Claude…", "branch", "wt switch -c <branch> -x claude")
  if p.pinned then
    add("unpin", "Unpin project", "star", "remove from the top of the list")
  else
    add("pin", "Pin project", "star", "always list it at the top")
  end

  local choice = rex.ui.pick{
    title = p.label, placeholder = "What to open", confirm = "Open", items = items,
  }
  if choice == nil then return end
  if choice == "pin" or choice == "unpin" then return pin_toggle(p.project) end
  history_bump(p.project)

  local dir = p.dir
  if choice == "switch" then
    if open then return show(p.session_id) end
    return open_tab(p, block(dir))
  elseif choice == "shell" then
    return open_tab(p, block(dir))
  elseif choice == "claude" then
    return open_tab(p, block(dir, "claude", "claude"), "claude")
  elseif choice == "opencode" then
    return open_tab(p, block(dir, "opencode", "opencode"), "opencode")
  elseif choice == "claude_prompt" then
    local prompt = ask_prompt("Claude in " .. p.label)
    if prompt == nil then return end
    local label = prompt ~= "" and prompt:sub(1, 40) or "claude"
    return open_tab(p, block(dir, agent_cmd("claude", prompt), "claude"), label)
  elseif choice == "claude_shell" then
    return open_tab(p, rex.layout.vertical(0.7,
      block(dir, "claude", "claude"), block(dir)), "claude")
  elseif choice == "split_right" then
    return open_split(p, block(dir), "horizontal")
  elseif choice == "split_below" then
    return open_split(p, block(dir), "vertical")
  elseif choice == "worktree" then
    local branch = rex.ui.input{
      title = "New worktree in " .. p.label, placeholder = "branch name",
      confirm = "Next",
    }
    if branch == nil or branch == "" then return end
    local prompt = ask_prompt("Claude in " .. branch)
    if prompt == nil then return end
    -- Typed into an interactive shell so the `wt` shell function cd's the
    -- tab into the worktree; after Claude exits you're left there.
    local cmd = "wt switch -c " .. sh_quote(branch) .. " -x claude"
    if prompt ~= "" then cmd = cmd .. " -- " .. sh_quote(prompt) end
    return open_tab(p, block(dir, cmd, "claude"), branch)
  end
end

---------------------------------------------------------------------------
-- step 1: which project

local function pick_project()
  local list = repos()
  if #list == 0 then error("no git repos found under " .. ROOT, 0) end
  local labels = labels_for(list)

  local sessions = {}
  local sl = rex.call("session.list", {})
  for _, s in ipairs(sl and sl.sessions or {}) do sessions[s.label] = s.session_id end

  local hist = history_read()
  local pinned = pins_read()
  local entries = {}
  for _, project in ipairs(list) do
    local label = labels[project]
    local group = project:match("^(.*)/[^/]+$")
    local short = project:match("([^/]+/[^/]+)$")
    -- A session may carry an older label for the project (e.g. parent/name
    -- from when the name was ambiguous, or the full path): accept those too.
    local sid = sessions[label]
    local found = label
    if sid == nil and short and sessions[short] then sid, found = sessions[short], short end
    if sid == nil and sessions[project] then sid, found = sessions[project], project end
    local e = {
      project = project, label = found, dir = ROOT .. "/" .. project,
      name = project:match("([^/]+)$"), pinned = pinned[project] or false,
      session_id = sid, score = frecency(hist[project]),
    }
    -- Right side: ★ for pins, then the group (parent folders).
    local right = {}
    if e.pinned then right[#right + 1] = "★" end
    if group then right[#right + 1] = group end
    e.detail = #right > 0 and table.concat(right, " ") or nil
    if e.pinned then e.score = e.score + 5000 end
    if e.session_id then
      -- Second line: agent states and git branch (● = uncommitted changes).
      local n = agent_counts(e.session_id)
      local line = {}
      line[#line + 1] = status_detail(n)
      line[#line + 1] = git_info(e.dir)
      e.subtitle = #line > 0 and table.concat(line, "  ·  ") or "open"
      -- Sessions with an agent waiting on you float to the very top.
      e.score = e.score + 1000 + (n.blocked + n.error) * 10000
    else
      e.subtitle = tilde(e.dir)
    end
    entries[#entries + 1] = e
  end
  table.sort(entries, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    return a.project:lower() < b.project:lower()
  end)

  local items, by_id = {}, {}
  for _, e in ipairs(entries) do
    by_id[e.project] = e
    items[#items + 1] = {
      id = e.project,
      title = e.name,
      subtitle = e.subtitle,
      icon = e.session_id and "terminal" or e.pinned and "star" or "folder",
      detail = e.detail,
    }
  end

  local choice = rex.ui.pick{
    title = "Open Project", placeholder = "Filter projects", confirm = "Choose",
    items = items,
  }
  if choice == nil then return nil end
  return by_id[choice]
end

rex.action{
  name     = "project_picker",
  title    = "Open Project…",
  keywords = "project workspace open repo session tab claude opencode worktree",
  run      = function(ctx, args)
    local p = pick_project()
    if p then choose_and_open(p) end
  end,
}

-- Same picker, but Return goes straight to the project's session (opening
-- one with a shell if needed), without the second step.
rex.action{
  name     = "project_switch",
  title    = "Switch to Project…",
  keywords = "project workspace switch go repo session",
  run      = function(ctx, args)
    local p = pick_project()
    if p == nil then return end
    history_bump(p.project)
    if p.session_id then return show(p.session_id) end
    open_tab(p, block(p.dir))
  end,
}

rex.bind("cmd+shift+o", "project_picker")
