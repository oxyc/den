#!/bin/sh
# One `render-perf:` line per screen from a `make perf-ui` run. Usage: perf-ui-summary.sh <app log> <xcodebuild log>
#
# The hitch ratio is the app's own: its `perf: screen <route> <ms>ms — frames …` line, the longest visit per route
# (a launch passes briefly through other screens). Clock, CPU and peak memory are XCTest's averages for the matching
# `test_perf_<route>`. Over budget prints a warning; this script never fails on a number.
set -eu
app_log=$1
test_log=$2
budget=${HITCH_BUDGET:-5.0}

for route in home movies series watchlist search title tabs watchlist-large; do
    visit=$(grep -E "screen $route [0-9]+ms — " "$app_log" \
        | sed -E "s/.*screen $route ([0-9]+)ms — /\1 /" | sort -n -r | head -n 1 || true)
    measured() {
        grep -E "test_perf_$(echo "$route" | tr - _)\]' measured \[$1" "$test_log" | sed -E 's/.*average: ([0-9.]+).*/\1/' | head -n 1
    }
    clock=$(measured "Clock Monotonic Time")
    cpu=$(measured "CPU Time")
    peak=$(measured "Memory Peak Physical")
    hitch=$(measured "Hitch Time Ratio")
    awk -v route="$route" -v visit="$visit" -v budget="$budget" -v clock="$clock" -v cpu="$cpu" -v peak="$peak" \
        -v xchitch="$hitch" 'BEGIN {
        if (visit == "") { printf "render-perf: %s no frames logged (did the test run?)\n", route; exit }
        sub(/^[0-9]+ /, "", visit)
        if (visit !~ /ms\/s\)/) { printf "render-perf: %s no frames measured · %s\n", route, visit; exit }
        ratio = visit; sub(/.*\(/, "", ratio); sub(/ms\/s\).*/, "", ratio)
        verdict = (ratio + 0 <= budget + 0) ? "ok" : "WARNING over budget"
        line = sprintf("render-perf: %s hitch ratio %s ms/s (budget %s) %s · %s", route, ratio, budget, verdict, visit)
        if (clock != "") line = line sprintf(" · xctest clock %.2fs, cpu %.2fs, peak mem %.1fMB", clock, cpu, peak / 1000)
        if (xchitch != "") line = line sprintf(", XCTHitchMetric %s ms/s", xchitch)
        print line
    }'
done
