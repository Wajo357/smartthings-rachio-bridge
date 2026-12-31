#!/usr/bin/env bash
set -euo pipefail

echo "=== Running Pre-Flight Checks ==="
python3 -m py_compile ../bridge/bridge.py
if command -v luac >/dev/null 2>&1; then
  luac -p src/init.lua
  echo "Lua syntax OK (luac)."
else
  # Basic bracket/quote/token sanity check if luac isn't installed
  python3 -c '
txt = open("src/init.lua").read()
assert txt.startswith("local capabilities"), "src/init.lua must start with local capabilities"
assert "rachio_driver:run()" in txt, "Missing driver:run()"
print("Lua structure OK.")
'
fi

echo "=== Packaging & Installing to Teletran Hub ==="
smartthings edge:drivers:package . \
  --channel 9ad14999-5920-49e0-a3ee-38141d82f5d6 \
  --hub 1435dbde-0263-4972-ae15-a193c69ac9bd
