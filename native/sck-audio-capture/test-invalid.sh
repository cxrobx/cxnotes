#!/bin/bash
# Execute against a freshly built helper. Unknown arguments must fail before SCK starts.
set -eu
binary=${1:?Pass the built helper path}
for args in "--bogus" "--check --bogus" "/dev/null --unknown"; do
    rc=0
    output=$("$binary" $args 2>&1) || rc=$?
    [[ $rc == 64 && "$output" == "ERROR: Unexpected argument" ]] || exit 1
done
