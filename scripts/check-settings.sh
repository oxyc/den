#!/usr/bin/env bash
# SETTINGS-01 invariants — keep every Settings screen on the shared component kit, so the
# design system can't silently drift back to ad-hoc controls / focus traps.
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0

# The 16 Settings screens (root + 15 sub-screens routed from SettingsRoute).
SETTINGS_SCREENS="
App/Den/Screens/SettingsView.swift
App/Den/Screens/AddServerView.swift
App/Den/Screens/TMDBKeyView.swift
App/Den/Screens/PluginsView.swift
App/Den/Screens/LinkPhoneView.swift
App/Den/Screens/SettingsSyncView.swift
App/Den/Screens/AudioLanguageView.swift
App/Den/Screens/InterfaceLanguageView.swift
App/Den/Screens/SubtitleLanguageView.swift
App/Den/Screens/SubtitleLanguagesView.swift
App/Den/Screens/HiddenGenresView.swift
App/Den/Screens/HiddenLanguagesView.swift
App/Den/Screens/ParentalControlsView.swift
App/Den/Screens/AdvancedSettingsView.swift
App/Den/Screens/DiagnosticsView.swift
App/Den/Screens/TermsView.swift
"

# 1. No raw Picker in a settings screen — it pushes a headless page whose Menu escapes Settings
#    (exits the app) and flashes black labels on focus. Use inline/pushed SelectRow.
if grep -nE "Picker\(" $SETTINGS_SCREENS 2>/dev/null; then
  echo "❌ SETTINGS-01: raw Picker in a settings screen — use SelectRow"; fail=1
fi

# 2. No bare TextField/SecureField in any screen — the shared TextInputRow/SecureInputRow
#    (in Components/SettingsControls.swift) is the only styled input.
if grep -rnE "TextField\(|SecureField\(" App/Den/Screens 2>/dev/null; then
  echo "❌ SETTINGS-01: bare TextField/SecureField in a screen — use TextInputRow/SecureInputRow"; fail=1
fi

if [ $fail -eq 0 ]; then
  echo "✅ settings invariants: no raw Picker / bare inputs in Settings"
fi
exit $fail
