-- Rex config, migrated from Herdr, Ghostty and iTerm2.
-- No source key bindings needed a Rex binding; Rex defaults stay in effect.
-- cmd+k keeps Rex's session picker (user's choice).

-- New Worktree from Issue/PR ---------------------------------------------------
-- Enter an issue or PR number; opens a tab in the repo's session (session label
-- = repo folder name, created if missing). The repo comes from the focused
-- pane's directory (worktrees included), else the session's label, else a
-- picker. "…(Pick Repo)" always asks. The tab runs bin/rex-wt, which fetches
-- origin, creates or reuses the worktree under ~/Developer/worktrees/<repo>/,
-- and starts Claude with the link prefilled.

local RexWt = os.getenv("HOME") .. "/.config/rex/bin/rex-wt"

local function session_by_label(label)
  local r = rex.call("session.list")
  for _, s in ipairs((r and r.sessions) or {}) do
    if s.label == label then return s.session_id end
  end
end

local function session_label(sid)
  local r = rex.call("session.list")
  for _, s in ipairs((r and r.sessions) or {}) do
    if s.session_id == sid then return s.label end
  end
end

local function list_repos()
  local r, err = rex.exec({ RexWt, "repos" }, { timeout = 15 })
  if not r then error("rex-wt repos: " .. tostring(err), 0) end
  if not r.ok then error("rex-wt repos: " .. r.stderr, 0) end
  local repos = {}
  for line in r.stdout:gmatch("[^\n]+") do
    local name, path, slug = line:match("^([^\t]+)\t([^\t]+)\t([^\t]+)$")
    if name then repos[#repos + 1] = { name = name, path = path, slug = slug } end
  end
  return repos
end

-- The repo the user is "in": focused pane's cwd, then the session label.
local function current_repo(ctx, repos)
  if ctx.session_id and ctx.block_id then
    local p = rex.block.call("com.superlogical.terminal", "process", { block_id = ctx.block_id })
    local cwd = p and ((p.foreground and p.foreground.cwd) or (p.ancestors and p.ancestors[1] and p.ancestors[1].cwd))
    if cwd then
      local r = rex.exec({ RexWt, "repo-of", cwd }, { timeout = 5 })
      local top = r and r.ok and r.stdout:match("^(.-)%s*$")
      for _, repo in ipairs(repos) do
        if repo.path == top then return repo end
      end
    end
  end
  local label = ctx.session_id and session_label(ctx.session_id)
  local hit
  for _, repo in ipairs(repos) do
    if repo.name == label then
      if hit then return nil end -- two repos share the name: ask
      hit = repo
    end
  end
  return hit
end

-- A prompt's nil answer: "cancelled" is a normal exit; report the others.
local function no_answer(why, detail)
  if why and why ~= "cancelled" then error("prompt " .. why .. (detail and (": " .. detail) or ""), 0) end
end

local function pick_repo(repos)
  local items = {}
  for i, repo in ipairs(repos) do
    items[#items + 1] = { id = tostring(i), title = repo.name, subtitle = repo.slug, icon = "folder" }
  end
  local picked, why, detail = rex.ui.pick{ title = "Repository", placeholder = "Search repos", items = items }
  if picked == nil then return no_answer(why, detail) end
  return repos[tonumber(picked)]
end

local function new_worktree(ctx, always_pick)
  local repos = list_repos()
  local repo = (not always_pick) and current_repo(ctx, repos) or pick_repo(repos)
  if not repo then return end

  local num, why, detail = rex.ui.input{
    title = repo.slug .. ": issue or PR number", placeholder = "e.g. 5207", confirm = "Open worktree",
  }
  if num == nil then return no_answer(why, detail) end
  num = num:gsub("^%s*#?", ""):gsub("%s+$", "")
  if not num:match("^%d+$") then error("not a number: " .. num, 0) end

  local layout = rex.layout.block{
    flavor = "com.superlogical.terminal.shell",
    options = { command = { RexWt, "open", repo.path, num }, cwd = repo.path },
  }

  local sid, wid = session_by_label(repo.name), nil
  if sid then
    local w, werr = rex.call("session.new_window", {
      session_id = sid, layout = layout, window_label = "#" .. num, focus = true,
    })
    if not w then error("new tab: " .. tostring(werr), 0) end
    wid = w.window_id
  else
    local res, cerr = rex.call("session.create", {
      label = repo.name,
      initial_windows = { { layout = layout, window_label = "#" .. num } },
    })
    if not res then error("new session: " .. tostring(cerr), 0) end
    sid = res.session_id
    wid = res.initial_windows and res.initial_windows[1] and res.initial_windows[1].window_id
  end

  -- session.select is the app's own action ("Go to Session"), so it is queued
  -- to the client; it runs after run() returns.
  rex.client.queue("session.select", { session_id = sid, window_id = wid })
end

rex.action{
  name = "gh_worktree",
  title = "New Worktree from Issue/PR",
  description = "Enter an issue or PR number for the current repo and open its worktree in a new tab.",
  category = "Git",
  keywords = "github issue pull request pr branch worktree",
  run = function(ctx) new_worktree(ctx, false) end,
}

rex.action{
  name = "gh_worktree_pick",
  title = "New Worktree from Issue/PR (Pick Repo)",
  description = "Pick a repo, enter an issue or PR number, and open its worktree in a new tab.",
  category = "Git",
  keywords = "github issue pull request pr branch worktree repo",
  run = function(ctx) new_worktree(ctx, true) end,
}
