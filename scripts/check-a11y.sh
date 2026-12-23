#!/usr/bin/env bash
# CC-18 — the accessibility CI gate.
#
# Static invariants only. The behavioural half of CC-11 (VoiceOver actually reading a screen sensibly,
# Reduce Motion actually suppressing autoplay) is device-only and cannot run here — that stays a manual pass.
# What CAN be enforced in CI is the shape of the mistakes we have actually made, so they cannot recur
# silently. Every rule below is precise: it fires on a specific construct, not a heuristic, because a noisy
# a11y gate gets muted and then protects nothing.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0

# 1. A focus section that carries an accessibility identifier must stay a CONTAINER.
#
#    This is the Explore-rail bug (UX-08 triage, 2026-08-05): an accessibility modifier applied to a
#    multi-child view makes SwiftUI collapse the subtree into ONE leaf element, so every scope/genre/recipe
#    filter vanished from the accessibility tree while still rendering and taking focus normally. It was
#    invisible to VoiceOver for an unknown length of time and only surfaced because nine UI tests failed.
#    `.accessibilityElement(children: .contain)` keeps the children reachable.
if python3 - <<'PY'; then
import pathlib, sys
hits = []
for root in (pathlib.Path('App/Den'), pathlib.Path('App/DenMobile')):
  for f in root.rglob('*.swift'):
    lines = f.read_text().splitlines()
    for i, line in enumerate(lines):
        if '.focusSection()' not in line:
            continue
        window = '\n'.join(lines[i:i + 4])
        if '.accessibilityIdentifier(' in window and 'children: .contain' not in window:
            hits.append(f"{f}:{i + 1}")
for h in hits:
    print(f"   {h}")
sys.exit(1 if hits else 0)
PY
  :
else
  echo "❌ CC-18: a focus section carries an accessibilityIdentifier without .accessibilityElement(children: .contain)"
  echo "   SwiftUI collapses that subtree into one element — its children disappear from VoiceOver."
  fail=1
fi

# 2. A bare ProgressView used as a whole-screen state must be labelled.
#
#    An unlabelled spinner announces nothing, so a wait reads as a dead screen (found on the player's
#    buffering overlay during CC-11 batch 3).
#    NB the window is read into a variable rather than piped: under `set -o pipefail`, `grep -q` exits the
#    moment it matches, which SIGPIPEs the `tail`/`head` feeding it, and the pipeline then reports that
#    141 as its status — so a correctly-labelled spinner failed this check at random (measured: 2 in 6
#    identical runs). A gate that fails on unchanged files is the noise this file's preamble warns about.
if grep -rnE "ProgressView\(\)" App/Den/Screens App/Den/Player App/DenMobile 2>/dev/null \
   | while IFS=: read -r file line _; do
       window=$(sed -n "${line},$((line + 8))p" "$file")
       case "$window" in *accessibilityLabel*|*accessibilityHidden*) ;; *) echo "   $file:$line" ;; esac
     done | grep . ; then
  echo "❌ CC-18: an unlabelled ProgressView — a wait with no announcement reads as a dead screen"
  fail=1
fi

# 3. A control whose label is a bare SF Symbol must be named.
#
#    A Button (or tab item) whose whole label is `Image(systemName:)` gets the symbol's name as its VoiceOver
#    label — "gearshape", "trash" — or nothing at all. Caught in both shapes the app writes: one line
#    (`.tabItem { Image(systemName: "gearshape") }`) and a block whose only view is the image, where every
#    other line is a modifier. The label may sit on the image or on the control just after the block.
if python3 - <<'PY'; then
import pathlib, re, sys
opener = re.compile(r'(\bButton\b.*|\blabel:|\.tabItem)\s*\{\s*$')
inline = re.compile(r'(\bButton\b[^{]*|\blabel:|\.tabItem)\s*\{\s*Image\(systemName:[^{}]*\}')
hits = []
files = sorted(pathlib.Path('App/Den').rglob('*.swift')) + sorted(pathlib.Path('App/DenMobile').rglob('*.swift'))
for f in files:
    lines = f.read_text().splitlines()
    for i, line in enumerate(lines):
        if inline.search(line):
            if 'accessibilityLabel' not in '\n'.join(lines[i:i + 10]):
                hits.append(f"{f}:{i + 1}")
            continue
        if not opener.search(line) or i + 1 >= len(lines):
            continue
        if not lines[i + 1].strip().startswith('Image(systemName:'):
            continue
        j = i + 2
        while j < len(lines) and lines[j].strip().startswith('.'):
            j += 1
        if j >= len(lines) or not lines[j].strip().startswith('}'):
            continue   # the block holds more than the image — a text label speaks for it
        if 'accessibilityLabel' not in '\n'.join(lines[i:j + 8]):
            hits.append(f"{f}:{i + 1}")
for h in hits:
    print(f"   {h}")
sys.exit(1 if hits else 0)
PY
  :
else
  echo "❌ CC-18: an icon-only control with no accessibilityLabel — VoiceOver reads the symbol's name"
  fail=1
fi

# 4. DenKit ships no resources.
#
#    Not accessibility, but the same class of silent drift and cheap to check here: the 47.6 MB corpus this
#    app used to bundle is gone, and a re-added resource would put megabytes back into the binary for a
#    reader that no longer exists.
if [ -d Sources/DenKit/Resources ]; then
  echo "❌ CC-18: DenKit has resources again — the corpus is den-atlas's, not the app's"
  fail=1
fi

if [ $fail -eq 0 ]; then
  echo "✅ a11y invariants: focus sections stay containers, spinners and icon-only controls are labelled, DenKit ships no corpus"
fi
exit $fail
