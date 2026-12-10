# Vigil 1.3

macOS 14 or later · Intel and Apple silicon

- Vigil no longer gets slower as your T3 history grows. Reading T3 used to parse every thread's timestamps on the main thread at each check and could keep a CPU core busy. It now reads only threads updated in the last 24 hours, plus any that are still running, waiting or have live subagents.
- Agent checks now run every 10 seconds by default, with new 15 s and 30 s options. A saved choice is kept. Opening the panel still checks right away, and `vigil status` and agent sleep requests read T3 fresh first.
- Low battery mode now checks agents every 30 seconds by default (it was 10). A saved choice is kept.
- The panel's once-a-second time labels update only while the panel or Settings is open.
- Settings search: click the magnifier at the top right of Settings, or press `/`, then type. Matches from every tab appear; pick one, or press Return for the first, to jump to that setting.
- New Menu Bar option, Hide full limits: a limit at 100% leaves the menu bar until it resets. The panel and `vigil limits` still show it.
- Devin shows 100% used when its weekly limit is used up. It used to show “Weekly usage not reported” until the reset, because Devin's usage file leaves out a remaining value of zero.
