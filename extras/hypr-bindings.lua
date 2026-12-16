-- Player (cliamp) shortcuts for Hyprland (Omarchy).
-- Append this block to ~/.config/hypr/bindings.lua. Check the keys are free first:
--   omarchy menu keybindings --print

-- Player (cliamp) shortcuts BEGIN
-- These go straight to cliamp, so they work even when another app owns the media keys.
o.bind("SUPER + ALT + M", "Player card", "omarchy-shell -q shell toggle mavrick.cliamp")
o.bind("SUPER + ALT + P", "Player play / pause", "omarchy-shell -q player toggle", { locked = true })
o.bind("SUPER + ALT + N", "Player next track", "omarchy-shell -q player next", { locked = true })
o.bind("SUPER + ALT + B", "Player previous track", "omarchy-shell -q player prev", { locked = true })
o.bind("SUPER + ALT + X", "Player stop", "omarchy-shell -q player stop", { locked = true })
o.bind("SUPER + ALT + Z", "Player shuffle on / off", "omarchy-shell -q player shuffle")
o.bind("SUPER + ALT + O", "Player repeat mode", "omarchy-shell -q player repeat")
-- Player (cliamp) shortcuts END
