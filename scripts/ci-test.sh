#!/bin/bash
# Runs `swift test` for CI. If the run does not finish within the limit, prints a stack sample of the
# test processes before killing them, so a hang shows what every thread was waiting on.
set -u
limit="${KUMANDA_TEST_LIMIT_SECONDS:-480}"

# `script` gives the tests a terminal, so their output is not buffered.
script -q /dev/null swift test --force-resolved-versions "$@" < /dev/null &
runner=$!

for _ in $(seq 1 "$limit"); do
    kill -0 "$runner" 2>/dev/null || break
    sleep 1
done

if kill -0 "$runner" 2>/dev/null; then
    echo "::error::swift test did not finish within ${limit}s; sampling the test processes"
    for pid in $(pgrep -f '[s]wiftpm-testing-helper|KumandaPackageTests[.]xctest'); do
        echo "===== sample of $pid: $(ps -o command= -p "$pid" | cut -c1-200)"
        sample "$pid" 3 -file "/tmp/kumanda-sample-$pid.txt" >/dev/null 2>&1 && cat "/tmp/kumanda-sample-$pid.txt"
    done
    pkill -9 -f '[s]wiftpm-testing-helper|KumandaPackageTests[.]xctest'
    kill -9 "$runner" 2>/dev/null
    exit 1
fi
wait "$runner"
