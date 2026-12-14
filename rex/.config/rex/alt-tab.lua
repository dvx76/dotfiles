-- Alt-tab: jump back and forth between the last two focused panes, across
-- tabs and sessions, using the server's focus history.
--
-- focus_history.reverse without a cursor steps back from where focus is now,
-- and the jump it makes is recorded as a new focus change, so calling it again
-- returns to where we started: a toggle, with no state of our own.

rex.action{
  name     = "alt_tab",
  title    = "Go to Previous Tab or Pane",
  keywords = "alt tab last recent previous toggle switch back",
  run      = function(ctx, args)
    local r, err = rex.call("focus_history.reverse", {})
    if err ~= nil then error(err, 0) end
    if r == nil or not r.reversed then return end

    -- The server moved focus, but the app doesn't switch to another session
    -- on its own. pcall: from the CLI there may be no client to ask.
    pcall(rex.client.queue, "session.select", {
      session_id = r.session_id,
      window_id  = r.window_id,
    })
  end,
}

rex.bind("cmd+`", "alt_tab")
