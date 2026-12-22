# From the repository root, render the saved results with vhs.
Output ".build/depth/results.gif"
Set Shell "zsh"
Set Theme "Catppuccin Macchiato"
Set WindowBar Colorful
Set Margin 18
Set MarginFill "#151626"
Set BorderRadius 16
Set FontSize 18
Set Width 1224
Set Height 728
Set Padding 28
Set Framerate 15
Set WaitTimeout 30s
Set LoopOffset 74%
Hide
Type@1ms "unset NO_COLOR; PROMPT='%F{cyan}❯%f '; clear"
Enter
Wait+Line /^❯ *$/
Type@1ms "python3 -B Experiments/Workflows/Depth/replay.py --animate"
Show
Enter
Wait+Line /^❯ *$/
Sleep 5s
