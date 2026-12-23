#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo_root=$(dirname "$script_dir")
timeout_seconds=${DENKIT_TEST_TIMEOUT_SECONDS:-600}
log_path=${DENKIT_TEST_LOG:-$repo_root/.build/test-denkit-last.log}

[[ "$timeout_seconds" =~ ^[1-9][0-9]*$ ]] || {
  echo "error: DENKIT_TEST_TIMEOUT_SECONDS must be a positive integer" >&2
  exit 64
}
command -v swift >/dev/null 2>&1 || { echo "error: missing prerequisite: swift" >&2; exit 1; }
mkdir -p "$(dirname "$log_path")"

# tee reads the lane through a FIFO so the wrapper knows tee's pid and can wait for it: the log holds everything the
# lane wrote only once tee has drained the pipe and exited.
fifo_dir=$(mktemp -d "${TMPDIR:-/tmp}/denkit-test.XXXXXX")
trap 'rm -rf "$fifo_dir"' EXIT
mkfifo "$fifo_dir/output"
tee "$log_path" < "$fifo_dir/output" &
tee_pid=$!
swift test "$@" > "$fifo_dir/output" 2>&1 &
test_pid=$!
started=$SECONDS

# Sleep before each check: `SECONDS` counts whole seconds, so a check made straight after launch can already read a
# second boundary and judge a lane that has barely started.
while sleep 1 && kill -0 "$test_pid" 2>/dev/null; do
  if (( SECONDS - started >= timeout_seconds )); then
    echo "error: DenKit test lane timed out after ${timeout_seconds}s (pid $test_pid)" >&2
    echo "live SwiftPM process tree:" >&2
    ps -axo pid,ppid,state,etime,%cpu,rss,command | awk -v parent="$test_pid" \
      'NR == 1 || $1 == parent || $2 == parent' >&2 || true

    diagnostic_pid=$test_pid
    if command -v pgrep >/dev/null 2>&1; then
      for _depth in 1 2 3; do
        child=$(pgrep -P "$diagnostic_pid" | head -1 || true)
        [[ -n "$child" ]] || break
        diagnostic_pid=$child
      done
    fi
    if command -v sample >/dev/null 2>&1; then
      sample_path=${log_path%.log}.sample.txt
      sample "$diagnostic_pid" 1 1 -file "$sample_path" >/dev/null 2>&1 || true
      echo "process sample: $sample_path" >&2
    fi

    descendants=()
    queue=("$test_pid")
    if command -v pgrep >/dev/null 2>&1; then
      while (( ${#queue[@]} )); do
        parent=${queue[0]}
        queue=("${queue[@]:1}")
        while IFS= read -r child; do
          [[ -n "$child" ]] || continue
          descendants+=("$child")
          queue+=("$child")
        done < <(pgrep -P "$parent" || true)
      done
    fi
    ((${#descendants[@]})) && kill -TERM "${descendants[@]}" 2>/dev/null || true
    kill -TERM "$test_pid" 2>/dev/null || true
    for _attempt in {1..20}; do
      kill -0 "$test_pid" 2>/dev/null || break
      sleep 0.1
    done
    # Every writer of the FIFO has to be gone before tee sees end of file.
    ((${#descendants[@]})) && kill -KILL "${descendants[@]}" 2>/dev/null || true
    kill -KILL "$test_pid" 2>/dev/null || true
    wait "$test_pid" 2>/dev/null || true
    wait "$tee_pid" 2>/dev/null || true
    echo "last attributed output (full log: $log_path):" >&2
    tail -40 "$log_path" >&2 || true
    exit 124
  fi
done

status=0
wait "$test_pid" || status=$?
wait "$tee_pid" || true
exit "$status"
