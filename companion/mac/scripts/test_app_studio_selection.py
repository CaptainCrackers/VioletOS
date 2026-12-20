#!/usr/bin/env python3
"""Exercise the editor's production selection policy without launching the app."""
from pathlib import Path
import subprocess
import tempfile

source = (Path(__file__).parents[1] / 'VioletAgent/BuilderView.swift').read_text()
policy = source.split('enum AppStudioSelection {', 1)[1].split('/// Studio App Editor sheet:', 1)[0]
tests = r'''
let apps = ["charms", "timer"]
precondition(AppStudioSelection.choose(available: apps, requested: "windowseat", current: "charms") == "")
precondition(AppStudioSelection.choose(available: apps, requested: "bunnybounce", current: "") == "")
precondition(AppStudioSelection.choose(available: apps, requested: "timer", current: "charms") == "timer")
precondition(AppStudioSelection.choose(available: apps, requested: nil, current: "timer") == "timer")
precondition(AppStudioSelection.choose(available: apps, requested: nil, current: "") == "charms")
precondition(AppStudioSelection.choose(available: [], requested: nil, current: "timer") == "")
print("App Studio selection passed 6 checks")
'''
with tempfile.TemporaryDirectory() as folder:
    path = Path(folder) / 'selection.swift'
    path.write_text('enum AppStudioSelection {' + policy + tests)
    subprocess.run(['swift', str(path)], check=True)

# New app uses the existing guided conversation. The manual editor remains
# available for a named installed app, and does not own this entry point.
shell = (Path(__file__).parents[1] / 'VioletAgent/Sidebar.swift').read_text()
assert 'Button(action: newApp) { Label("New app"' in source
assert 'studioRequest = StudioRequest(create: true)' not in source
assert 'newApp: startNewApp,' in shell
entry = shell.split('private func startNewApp() {', 1)[1].split('private func begin(', 1)[0]
assert 'workspace.setChatHidden(false)' in entry
assert 'begin(.newApp)' in entry
assert entry.index('let unfinished = draft.text') < entry.index('begin(.newApp)') < entry.index('draft.text = unfinished')
assert 'case .newApp:\n            started = actions.send(NewAppChat.ask)' in shell
assert 'studioRequest = StudioRequest(app: pkg)' in source
print('New app guided chat wiring and draft preservation passed')
