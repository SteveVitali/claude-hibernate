# VHS tape (https://github.com/charmbracelet/vhs) for the README demo GIF.
# Render from the repo root:  vhs docs/demo.tape
# Records against the sandbox built by docs/demo-env.sh (fake sessions under
# /tmp, test shims for ps/lsof) — never your real Claude state or processes.

Output docs/demo.gif

Set Shell bash
Set FontSize 14
Set Width 1560
Set Height 420
Set Padding 12
Set Theme "Catppuccin Mocha"
Set TypingSpeed 35ms

Hide
Type "source docs/demo-env.sh"
Enter
Sleep 1.5s
Type "clear"
Enter
Sleep 1s
Show

Type "claude-hibernate hibernate --all"
Enter
Sleep 2.5s

Type "claude-hibernate list"
Enter
Sleep 4s

Type "# ...shutdown, reboot..."
Enter
Sleep 2s

Hide
Type `cp /dev/null "$FAKE_PS_TABLE"`
Enter
Sleep 0.5s
Type "clear"
Enter
Sleep 1s
Show

Type "claude-hibernate wake --dry-run"
Enter
Sleep 5s
