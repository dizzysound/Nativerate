#!/bin/bash
# Pure-logic tests: compiles the listed app sources with each test and runs it. No Xcode project needed.
set -e
cd "$(dirname "$0")"
out=$(mktemp -d)
xcrun swiftc -o "$out/source_inference" ../../Nativerate/MonotonicClock.swift ../../Nativerate/SourceInference.swift source_inference/main.swift
"$out/source_inference"
xcrun swiftc -o "$out/stall_policy" ../../Nativerate/MonotonicClock.swift ../../Nativerate/StallPolicy.swift stall_policy/main.swift
"$out/stall_policy"
xcrun swiftc -o "$out/engine_slot" ../../Nativerate/EngineSlot.swift engine_slot/main.swift
"$out/engine_slot"
xcrun swiftc -o "$out/osascript_runner" ../../Nativerate/MonotonicClock.swift ../../Nativerate/OsascriptRunner.swift osascript_runner/main.swift
"$out/osascript_runner"
xcrun swiftc -o "$out/output_format" ../../Nativerate/OutputFormat.swift output_format/main.swift
"$out/output_format"
xcrun swiftc -o "$out/modernization" ../../Nativerate/MonotonicClock.swift ../../Nativerate/StallPolicy.swift ../../Nativerate/OutputFormat.swift ../../Nativerate/CoreAudioHAL.swift ../../Nativerate/MusicAppleEvents.swift ../../Nativerate/MusicLogObserver.swift modernization/main.swift
"$out/modernization"
xcrun swiftc -o "$out/driver_scripts" ../../Nativerate/DriverScripts.swift driver_scripts/main.swift
"$out/driver_scripts"
xcrun swiftc -o "$out/stat_freshness" ../../Nativerate/StatFreshness.swift stat_freshness/main.swift
"$out/stat_freshness"
xcrun swiftc -o "$out/alerts_move" ../../Nativerate/AlertsMove.swift alerts_move/main.swift
"$out/alerts_move"
xcrun swiftc -o "$out/format_guard" ../../Nativerate/OutputFormat.swift ../../Nativerate/FormatGuard.swift format_guard/main.swift
"$out/format_guard"
xcrun swiftc -o "$out/exclusive_readings" ../../Nativerate/ExclusiveReadings.swift exclusive_readings/main.swift
"$out/exclusive_readings"
xcrun swiftc -o "$out/signal_path" ../../Nativerate/SignalPath.swift signal_path/main.swift
"$out/signal_path"
xcrun swiftc -o "$out/migrations" ../../Nativerate/Migrations.swift migrations/main.swift
"$out/migrations"
bash bench_brief/test.sh
bash driver_pkg/test.sh
xcrun swiftc -o "$out/update_check" ../../Nativerate/AppVersion.swift ../../Nativerate/UpdateCheck.swift update_check/main.swift
"$out/update_check"
xcrun swiftc -o "$out/menu_bar_display" ../../Nativerate/MenuBarDisplay.swift menu_bar_display/main.swift
"$out/menu_bar_display"
xcrun swiftc -o "$out/setup_rows" ../../Nativerate/SetupRows.swift setup_rows/main.swift
"$out/setup_rows"
xcrun swiftc -o "$out/os_self_test" ../../Nativerate/MonotonicClock.swift ../../Nativerate/SourceInference.swift ../../Nativerate/OSSelfTest.swift os_self_test/main.swift
"$out/os_self_test"
