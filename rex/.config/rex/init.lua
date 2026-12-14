-- Project picker (cmd+shift+o): native picker of git repos under ~/dev, then
-- what to open there (session, tab, split, agent, worktree). See projects.lua.
require("projects")

-- Alt-tab (cmd+`): toggle between the last two focused panes.
require("alt-tab")

-- ⌘K opens the quick switcher on the Activity tab instead of Sessions.
rex.bind("cmd+k", "pane.view_activity")
