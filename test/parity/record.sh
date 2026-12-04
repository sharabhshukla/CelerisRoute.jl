#!/bin/sh
# Records the output of the Python examples for test/test_examples.jl.
# Usage: test/parity/record.sh /path/to/CelerisRoute [python]
set -e
checkout=${1:?usage: record.sh /path/to/CelerisRoute [python]}
python=${2:-python3}
here=$(cd "$(dirname "$0")" && pwd)
for name in shortest_path resource_limits vessel_routing column_generation fleet_pricing; do
    "$python" "$checkout/examples/$name.py" > "$here/$name.python.txt"
done
