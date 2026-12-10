-- Rex config, migrated from Herdr, Ghostty and iTerm2.
-- No source key bindings needed a Rex binding; Rex defaults stay in effect.
-- cmd+k keeps Rex's session picker (user's choice).

-- New Worktree ------------------------------------------------------------------
-- Enter an issue or PR number, a branch name, or a short description; opens a
-- tab in the repo's session (session label = repo folder name, created if
-- missing). The repo comes from the focused pane's directory (worktrees
-- included), else the session's label, else a picker. "…(Pick Repo)" always
-- asks. The tab runs bin/rex-wt, which fetches origin, creates or reuses the
-- worktree under ~/Developer/worktrees/<repo>/, and starts Claude (with the
-- issue/PR link prefilled when there is one).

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

  local input, why, detail = rex.ui.input{
    title = repo.slug .. ": issue/PR number, branch, or description",
    placeholder = "e.g. 5207, task/tidy-ci, tidy ci caches; empty makes one up", confirm = "Open worktree",
  }
  if input == nil then return no_answer(why, detail) end
  input = input:gsub("^%s+", ""):gsub("%s+$", "")
  local num = input:match("^#?(%d+)$")
  local tab = num and ("#" .. num) or (input == "" and "new worktree") or input:sub(1, 28)

  local layout = rex.layout.block{
    flavor = "com.superlogical.terminal.shell",
    options = { command = { RexWt, "open", repo.path, num or input }, cwd = repo.path },
  }

  local sid, wid = session_by_label(repo.name), nil
  if sid then
    local w, werr = rex.call("session.new_window", {
      session_id = sid, layout = layout, window_label = tab, focus = true,
    })
    if not w then error("new tab: " .. tostring(werr), 0) end
    wid = w.window_id
  else
    local res, cerr = rex.call("session.create", {
      label = repo.name,
      initial_windows = { { layout = layout, window_label = tab } },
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
  title = "New Worktree",
  description = "Enter an issue/PR number, branch, or description for the current repo and open its worktree in a new tab.",
  category = "Git",
  keywords = "github issue pull request pr branch worktree",
  run = function(ctx) new_worktree(ctx, false) end,
}

rex.action{
  name = "gh_worktree_pick",
  title = "New Worktree (Pick Repo)",
  description = "Pick a repo, enter an issue/PR number, branch, or description, and open its worktree in a new tab.",
  category = "Git",
  keywords = "github issue pull request pr branch worktree repo",
  run = function(ctx) new_worktree(ctx, true) end,
}

-- Clean Worktrees --------------------------------------------------------------
-- Lists worktrees under ~/Developer/worktrees with their PR state. Ones whose PR
-- is merged or closed (or that hold no commits) and have no local changes come
-- pre-ticked. Ticked worktrees have their Rex tabs closed, then a tab runs
-- `rex-wt remove`, which never forces: a worktree with changes is kept. The tab
-- closes itself on success and stays open to show anything it kept.

local function blocks_in(dir)
  local found = {}
  local list = rex.call("session.list")
  for _, s in ipairs((list and list.sessions) or {}) do
    local bl = rex.call("session.list_blocks", { session_id = s.session_id })
    for _, b in ipairs((bl and bl.blocks) or {}) do
      local p = rex.call("block.method", { session_id = s.session_id, block_id = b.block_id, method = "process" })
      local cwd = p and ((p.foreground and p.foreground.cwd) or (p.ancestors and p.ancestors[1] and p.ancestors[1].cwd))
      if cwd and (cwd == dir or cwd:sub(1, #dir + 1) == dir .. "/") then
        found[#found + 1] = { session_id = s.session_id, block_id = b.block_id }
      end
    end
  end
  return found
end

rex.action{
  name = "gh_worktree_clean",
  title = "Clean Worktrees",
  description = "Remove worktrees whose PRs are merged or closed, and close their tabs.",
  category = "Git",
  keywords = "github worktree cleanup remove prune merged branch",
  run = function(ctx)
    local r, err = rex.exec({ RexWt, "stale" }, { timeout = 25 })
    if not r then error("rex-wt stale: " .. tostring(err), 0) end
    if not r.ok then error("rex-wt stale: " .. r.stderr, 0) end

    local items, tabs = {}, {}
    for line in r.stdout:gmatch("[^\n]+") do
      local path, repo, branch, state, safe, note = line:match("^([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t?(.*)$")
      if path then
        tabs[path] = blocks_in(path)
        local extra = {}
        if note ~= "" then extra[#extra + 1] = note end
        if #tabs[path] > 0 then extra[#extra + 1] = #tabs[path] .. " Rex pane(s) open" end
        items[#items + 1] = {
          id = path,
          title = repo .. ": " .. branch,
          subtitle = state .. (#extra > 0 and (" · " .. table.concat(extra, ", ")) or ""),
          detail = safe == "1" and "safe" or nil,
          icon = "branch",
          selected = safe == "1",
        }
      end
    end
    if #items == 0 then
      -- Not an error: say so in the palette, where Enter or Esc dismisses it.
      rex.ui.pick{
        title = "Clean Worktrees", confirm = "OK",
        items = { { id = "none", title = "Nothing to clean", subtitle = "No worktrees under ~/Developer/worktrees", icon = "branch" } },
      }
      return
    end

    local picked, why, detail = rex.ui.pick{
      title = "Remove worktrees", placeholder = "Ticked = merged or closed, no local changes",
      items = items, multiple = true, confirm = "Remove",
    }
    if picked == nil then return no_answer(why, detail) end
    if #picked == 0 then return end

    -- Close tabs first so nothing is left running in a deleted directory.
    for _, path in ipairs(picked) do
      for _, b in ipairs(tabs[path] or {}) do
        rex.call("block.close", b)
      end
    end

    -- --tab: the tab closes on success, and waits for Enter when something was kept.
    local argv = { RexWt, "remove", "--tab" }
    for _, path in ipairs(picked) do argv[#argv + 1] = path end
    local w, werr = rex.call("session.new_window", {
      session_id = ctx.session_id,
      window_label = "cleanup",
      focus = true,
      layout = rex.layout.block{
        flavor = "com.superlogical.terminal.shell",
        options = { command = argv, cwd = os.getenv("HOME") },
      },
    })
    if not w then error("cleanup tab: " .. tostring(werr), 0) end
  end,
}

-- Close Tab (worktree-aware) ---------------------------------------------------
-- Cmd+W on a tab's only pane, in a worktree under ~/Developer/worktrees, asks
-- whether to remove the worktree too (same as wtrm / `rex-wt done`). A worktree
-- with uncommitted changes is never offered for removal, and no prompt shows
-- while another pane in any tab is still in the worktree. Anywhere else Cmd+W
-- stays the built-in client.close. The tab's close button is not intercepted.

local function window_of(view, block_id)
  for _, w in ipairs((view and view.windows) or {}) do
    local blocks = {}
    for _, layer in ipairs(w.layers or {}) do
      for _, b in ipairs(layer.blocks or {}) do blocks[#blocks + 1] = b.block_id end
    end
    for _, id in ipairs(blocks) do
      if id == block_id then return w, #blocks end
    end
  end
end

local function block_cwd(block_id)
  local p = rex.block.call("com.superlogical.terminal", "process", { block_id = block_id })
  return p and ((p.foreground and p.foreground.cwd) or (p.ancestors and p.ancestors[1] and p.ancestors[1].cwd))
end

rex.action{
  name = "close_worktree_aware",
  title = "Close (Offer Worktree Removal)",
  description = "Close the focused pane or tab; closing a worktree tab offers to remove the worktree.",
  category = "Git",
  keywords = "close tab worktree remove wtrm",
  run = function(ctx)
    if not (ctx.session_id and ctx.block_id) then return rex.client.queue("client.close") end
    local win, nblocks = window_of(rex.call("session.view", { session_id = ctx.session_id }), ctx.block_id)
    if not win or nblocks > 1 then return rex.client.queue("client.close") end

    local cwd = block_cwd(ctx.block_id)
    local r = cwd and rex.exec({ RexWt, "wt-info", cwd }, { timeout = 5 })
    if not (r and r.ok) then return rex.client.queue("client.close") end
    local top, branch, changed = r.stdout:match("^([^\t]+)\t([^\t]+)\t(%d+)")
    if not top then return rex.client.queue("client.close") end
    for _, b in ipairs(blocks_in(top)) do
      if b.block_id ~= ctx.block_id then return rex.client.queue("client.close") end
    end

    local items
    if tonumber(changed) > 0 then
      items = {
        { id = "keep", title = "Close tab, keep worktree", icon = "branch",
          subtitle = changed .. " uncommitted change(s): removal refused" },
      }
    else
      items = {
        { id = "remove", title = "Close tab and remove worktree", icon = "branch", subtitle = top },
        { id = "keep", title = "Close tab, keep worktree", icon = "branch" },
      }
    end
    local picked, why, detail = rex.ui.pick{ title = "Close " .. branch, items = items, confirm = "Close" }
    if picked == nil then return no_answer(why, detail) end

    local closed, cerr = rex.call("session.close_window", { session_id = ctx.session_id, window_id = win.window_id })
    if not closed then error("close tab: " .. tostring(cerr), 0) end
    if picked ~= "remove" then return end

    -- Same as `rex-wt done`: never forced, branch deleted only when merged.
    local res, err = rex.exec({ RexWt, "remove", top }, { timeout = 60 })
    if not res then error("rex-wt remove: " .. tostring(err), 0) end
    local lines = {}
    for line in ((res.stdout or "") .. (res.stderr or "")):gmatch("[^\n]+") do
      line = line:gsub("^%s+", "")
      if not line:find("^→") then lines[#lines + 1] = line end
    end
    -- Rex has no toast API: a macOS notification, passed as argv so no quoting is needed.
    rex.exec({
      "/usr/bin/osascript",
      "-e", "on run argv",
      "-e", "display notification (item 2 of argv) with title (item 1 of argv)",
      "-e", "end run",
      res.ok and ("Worktree removed: " .. branch) or ("Worktree kept: " .. branch),
      table.concat(lines, "\n"),
    }, { timeout = 5 })
  end,
}

rex.bind("cmd+w", "close_worktree_aware")
