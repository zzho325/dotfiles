-- tmux-style bindings: every sequence starts with the \ prefix, as in tmux.conf.

---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------

local prefix = "\\"
-- local.lua (untracked) returns { repo = "/path/to/bare/repo" } for \ w, and optionally
-- agent_reviews(), a map of PR number to { status = "ready"|"running"|"failed" } for \ g.
local ok, local_config = pcall(dofile, os.getenv("HOME") .. "/.config/rex/local.lua")
local_config = ok and local_config or {}
local repo = local_config.repo
local codex_bot = "chatgpt-codex-connector"

-- Tools are called by full path because Rex's server has no Homebrew in PATH.
local gh = "/opt/homebrew/bin/gh"
local jj = "/opt/homebrew/bin/jj"

local function bind(key, action, args)
  rex.bind(prefix .. ">" .. key, action, args)
end

---------------------------------------------------------------------------
-- Actions
---------------------------------------------------------------------------

rex.action {
  name = "popup",
  title = "Open Floating Terminal",
  args = { command = "array?" },
  run = function(ctx, args)
    local _, err = rex.session.new_layer {
      session_id = ctx.session_id,
      bounds = { 0.1, 0.1, 0.8, 0.8 },
      focus = true,
      layout = rex.layout.block {
        flavor = "com.superlogical.terminal.shell",
        options = { command = args.command },
      },
    }
    if err then error(err, 0) end
  end,
}

rex.action {
  name = "worktree_session",
  title = "Open Worktree…",
  run = function()
    if not repo then error("set repo in ~/.config/rex/local.lua", 0) end
    local res = rex.exec { "git", "-C", repo, "worktree", "list", "--porcelain" }
    if not res.ok then error(res.stderr, 0) end
    local items = {}
    for path in res.stdout:gmatch("worktree ([^\n]+)") do
      if path ~= repo then
        table.insert(items, { id = path, title = path:match("([^/]+)$"), subtitle = path })
      end
    end
    local path = rex.ui.pick { title = "Worktrees", items = items }
    if not path then return end
    local name = path:match("([^/]+)$")

    local list, err = rex.call("session.list")
    if not list then error(err, 0) end
    for _, s in ipairs(list.sessions or {}) do
      if s.label == name then
        rex.client.queue("session.select", { session_id = s.session_id })
        return
      end
    end

    local created, err2 = rex.call("session.create", {
      label = name,
      initial_windows = {
        { layout = rex.layout.block {
          flavor = "com.superlogical.terminal.shell",
          options = { cwd = path },
        } },
      },
    })
    if not created then error(err2, 0) end
    rex.client.queue("session.select", { session_id = created.session_id })
  end,
}

local pr_fields = [[
fragment pr on PullRequest {
  number url additions deletions headRefName
  reviews(last: 50) { nodes { state author { login } } }
  reactions(content: THUMBS_UP, first: 20) { nodes { user { login } } }
  commits(last: 1) { nodes { commit { statusCheckRollup { contexts(first: 100) { nodes {
    ... on CheckRun { status conclusion }
    ... on StatusContext { state }
  } } } } } }
}]]

-- Returns picker rows for the open PRs on branches, fetched in one GitHub request. agent_reviews
-- maps a PR number to its newest background agent review.
local function open_pr_items(branches, dir, agent_reviews)
  local remote = rex.exec({ "git", "remote", "get-url", "origin" }, { cwd = dir })
  local url = remote and remote.stdout or ""
  local owner, name = url:match("github%.com[:/]([^/]+)/(.-)%.git%s*$")
  if not owner or #branches == 0 then return {} end

  local queries = {}
  for i, branch in ipairs(branches) do
    table.insert(queries, string.format(
      "b%d: pullRequests(headRefName: %s, states: OPEN, first: 1) { nodes { ...pr } }",
      i, rex.json.encode(branch)
    ))
  end
  local query = string.format(
    "query { repository(owner: %s, name: %s) { %s } }\n%s",
    rex.json.encode(owner), rex.json.encode(name), table.concat(queries, "\n"), pr_fields
  )
  local res = rex.exec({ gh, "api", "graphql", "-f", "query=" .. query }, { cwd = dir })
  if not res or not res.ok then error(res and res.stderr or "gh not found", 0) end
  local repo = rex.json.decode(res.stdout).data.repository

  local items = {}
  for i in ipairs(branches) do
    local p = (repo["b" .. i] or {}).nodes and repo["b" .. i].nodes[1]
    if p then
      local ci, pending = "ci", false
      local commit = p.commits.nodes[1]
      local rollup = commit and commit.commit.statusCheckRollup
      local checks = rollup and rollup.contexts.nodes or {}
      for _, c in ipairs(checks) do
        local done = c.conclusion or c.state
        if done == "FAILURE" or done == "ERROR" or done == "TIMED_OUT"
          or done == "CANCELLED" then
          ci = "✗ ci"
          break
        elseif done ~= "SUCCESS" and done ~= "SKIPPED" and done ~= "NEUTRAL" then
          pending = true
        end
      end
      if ci == "ci" and not pending and #checks > 0 then ci = "✓ ci" end

      local agent_status = (agent_reviews[p.number] or {}).status
      local agent = ({ ready = "✓ agent", running = "… agent", failed = "✗ agent" })[agent_status]
        or "agent"

      local codex, review = "codex", "review"
      for _, r in ipairs(p.reviews.nodes) do
        if r.state == "APPROVED" then review = "✓ review" end
        if r.author and r.author.login:find(codex_bot, 1, true) and r.state == "COMMENTED" then
          codex = "! codex"
        end
      end
      for _, r in ipairs(p.reactions.nodes) do
        if codex == "codex" and r.user and r.user.login:find(codex_bot, 1, true) then
          codex = "✓ codex"
        end
      end

      table.insert(items, {
        id = p.url,
        title = "#" .. p.number .. "  " .. p.headRefName,
        detail = string.format("+%d/-%d", p.additions, p.deletions),
        subtitle = table.concat({ ci, agent, codex, review }, " · "),
      })
    end
  end
  return items
end

rex.action {
  name = "session_prs",
  title = "Open PR…",
  run = function(ctx)
    local proc = rex.block.call(
      "com.superlogical.terminal", "process", { block_id = ctx.block_id }
    )
    local dir = proc and proc.foreground and proc.foreground.cwd
    if not dir then return end

    -- Branches on the worktree's unmerged commits: jj bookmarks, else git branches.
    local branches = {}
    local stack = rex.exec({
      jj, "log", "-r", "trunk()..@", "--no-graph",
      "-T", 'local_bookmarks.map(|b| b.name() ++ "\\n").join("")',
    }, { cwd = dir })
    if stack and stack.ok then
      for name in stack.stdout:gmatch("%S+") do table.insert(branches, name) end
    else
      stack = rex.exec(
        { "git", "log", "origin/main..HEAD", "--format=%D" },
        { cwd = dir }
      )
      for ref in (stack and stack.ok and stack.stdout or ""):gmatch("[^,\n]+") do
        local name = ref:gsub("^%s*HEAD %-> ", ""):gsub("^%s+", "")
        if name ~= "" and name ~= "HEAD" and not name:match("^origin/")
          and not name:match("^tag: ") then
          table.insert(branches, name)
        end
      end
    end

    local agent_reviews = local_config.agent_reviews and local_config.agent_reviews() or {}

    local unique, seen = {}, {}
    for _, branch in ipairs(branches) do
      if not seen[branch] then table.insert(unique, branch) end
      seen[branch] = true
    end
    local items = open_pr_items(unique, dir, agent_reviews)
    local url = rex.ui.pick { title = "PRs", items = items }
    if url then rex.exec { "open", url } end
  end,
}

-- Panes are numbered like tmux's display-panes: top to bottom, then left to right.
rex.action {
  name = "focus_pane",
  title = "Focus Pane by Number",
  args = { index = "integer" },
  run = function(ctx, args)
    local view, err = rex.session.view { session_id = ctx.session_id }
    if not view then error(err, 0) end
    local panes = {}
    local function collect(node)
      if node.block_id and node.rect then
        table.insert(panes, node)
      end
      if node.split then
        collect(node.split.before)
        collect(node.split.after)
      end
    end
    for _, w in ipairs(view.windows or {}) do
      if w.window_id == view.active_window_id then
        for _, layer in ipairs(w.layers or {}) do
          if layer.kind == "tiled" and layer.layout then collect(layer.layout) end
        end
      end
    end
    table.sort(panes, function(a, b)
      if a.rect[2] ~= b.rect[2] then return a.rect[2] < b.rect[2] end
      return a.rect[1] < b.rect[1]
    end)
    local pane = panes[args.index]
    if pane then
      rex.session.focus_block { session_id = ctx.session_id, block_id = pane.block_id }
    end
  end,
}

---------------------------------------------------------------------------
-- Key bindings
---------------------------------------------------------------------------

-- General
bind(prefix, "pane.send_key", { key = "\\" })
bind("r", "client.config.reload")
bind("b", "client.sidebar.toggle")
bind("enter", "pane.copy_mode.enter")
bind("ctrl+l", "com.superlogical.terminal.clear")

-- Sessions
bind("s", "session.switch")
bind("w", "worktree_session")
bind("g", "session_prs")
bind("shift+n", "session.new")
bind("shift+4", "session.rename")
bind("shift+9", "session.previous")
bind("shift+0", "session.next")

-- Tabs (tmux windows)
bind("c", "client.tab.new")
bind("n", "client.tab.next")
bind("p", "client.tab.previous")
bind("tab", "client.navigate.back")
bind(",", "client.tab.rename")
bind("shift+7", "client.tab.close")
bind("[", "client.tab.move", { direction = "backward" })
bind("]", "client.tab.move", { direction = "forward" })
for index = 1, 9 do
  bind(tostring(index), "client.tab.goto", { index = index })
end

-- Panes
bind("shift+'", "pane.split", { direction = "down" })
bind("v", "pane.split", { direction = "right" })
bind("h", "pane.focus", { direction = "left" })
bind("j", "pane.focus", { direction = "down" })
bind("k", "pane.focus", { direction = "up" })
bind("l", "pane.focus", { direction = "right" })
bind("space", "pane.focus_previous")
for index = 1, 9 do
  bind("q>" .. index, "focus_pane", { index = index })
end
bind("x", "client.close")
bind("z", "pane.zoom")
bind("shift+1", "pane.move_to_new_tab")

-- Pane resize and move; repeat mode (\ ctrl+r, leave with enter or escape)
-- stands in for tmux's bind -r.
local pane_layout = {
  ["shift+h"] = { "pane.resize", { amount = 5, direction = "left" } },
  ["shift+j"] = { "pane.resize", { amount = 5, direction = "down" } },
  ["shift+k"] = { "pane.resize", { amount = 5, direction = "up" } },
  ["shift+l"] = { "pane.resize", { amount = 5, direction = "right" } },
  ["shift+,"] = { "pane.move", { direction = "up" } },
  ["shift+."] = { "pane.move", { direction = "down" } },
}
rex.mode("repeat", { exclusive = true })
bind("ctrl+r", "client.mode.enter", { name = "repeat" })
rex.bind("repeat/enter", "client.mode.exit")
rex.bind("repeat/escape", "client.mode.exit")
for key, action in pairs(pane_layout) do
  bind(key, action[1], action[2])
  rex.bind("repeat/" .. key, action[1], action[2])
end

-- Popups
bind("shift+p", "popup")
bind("m", "popup", { command = { "zsh", "-lc", "source ~/.envrc && ~/bin/monitor" } })
