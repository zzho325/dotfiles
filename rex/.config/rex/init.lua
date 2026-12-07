-- tmux-style bindings: every sequence starts with the \ prefix, as in tmux.conf.

---------------------------------------------------------------------------
-- Settings
---------------------------------------------------------------------------

local prefix = "\\"
-- local.lua (untracked) returns { repo = "/path/to/bare/repo" } for \ w.
local ok, local_config = pcall(dofile, os.getenv("HOME") .. "/.config/rex/local.lua")
local repo = ok and local_config.repo or nil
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

-- Returns a picker row for the branch's PR, or nil when it has no open PR.
local function open_pr_item(branch, dir)
  local res = rex.exec({
    gh, "pr", "view", branch, "--json",
    "number,state,url,additions,deletions,changedFiles,statusCheckRollup,reviews",
  }, { cwd = dir })
  if not res or not res.ok then return nil end
  local p = rex.json.decode(res.stdout)
  if p.state ~= "OPEN" then return nil end

  local ci = "ci"
  local pending = false
  for _, c in ipairs(p.statusCheckRollup or {}) do
    local done = c.conclusion or c.state
    if done == "FAILURE" or done == "ERROR" or done == "TIMED_OUT" or done == "CANCELLED" then
      ci = "✗ ci"
      break
    elseif done ~= "SUCCESS" and done ~= "SKIPPED" and done ~= "NEUTRAL" then
      pending = true
    end
  end
  if ci == "ci" and not pending and #(p.statusCheckRollup or {}) > 0 then
    ci = "✓ ci"
  end

  local codex, review = "codex", "review"
  for _, r in ipairs(p.reviews or {}) do
    if r.state == "APPROVED" then review = "✓ review" end
    if r.author.login:find(codex_bot, 1, true) and r.state == "COMMENTED" then
      codex = "! codex"
    end
  end
  if codex == "codex" then
    local reactions = rex.exec({
      gh, "api", "repos/{owner}/{repo}/issues/" .. p.number .. "/reactions",
      "--jq", ".[] | select(.content == \"+1\") | .user.login",
    }, { cwd = dir })
    if reactions and reactions.ok and reactions.stdout:find(codex_bot, 1, true) then
      codex = "✓ codex"
    end
  end

  return {
    id = p.url,
    title = "#" .. p.number,
    detail = branch,
    subtitle = string.format(
      "%s · %s · %s   +%d/-%d %d files",
      ci, codex, review, p.additions, p.deletions, p.changedFiles
    ),
  }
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

    local items, seen = {}, {}
    for _, branch in ipairs(branches) do
      local item = not seen[branch] and open_pr_item(branch, dir)
      seen[branch] = true
      if item then table.insert(items, item) end
    end
    local url = rex.ui.pick { title = "PRs", items = items }
    if url then rex.exec { "open", url } end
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
bind("q", "pane.go_to")
bind("x", "client.close")
bind("z", "pane.zoom")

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
bind("p", "popup")
bind("m", "popup", { command = { "zsh", "-lc", "source ~/.envrc && ~/bin/monitor" } })
