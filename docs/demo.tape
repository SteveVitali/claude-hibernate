# VHS tape (https://github.com/charmbracelet/vhs) for the README demo GIF.
# Render with:  vhs docs/demo.tape
# Assumes claude-hibernate on PATH and a few running Claude Code sessions.

Output docs/demo.gif

Set FontSize 16
Set Width 1200
Set Height 640
Set Theme "Catppuccin Mocha"
Set TypingSpeed 40ms

Type "claude-hibernate hibernate --all --dry-run"
Enter
Sleep 3.5s

Type "claude-hibernate hibernate --all"
Enter
Sleep 2.5s

Type "claude-hibernate list"
Enter
Sleep 3s

Type "# ...reboot happens here..."
Enter
Sleep 1.5s

Type "claude-hibernate wake --dry-run"
Enter
Sleep 3.5s

Type "claude-hibernate wake --launcher tmux"
Enter
Sleep 3s
