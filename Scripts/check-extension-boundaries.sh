#!/bin/bash
set -euo pipefail

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$PROJECT_ROOT" <<'PY'
from pathlib import Path
import re
import sys

root = Path(sys.argv[1])
rules = [
    ("Quota", re.compile(r"\bQuota(?:Extension|Monitor|Account|Service|Provider|Summary|Meter|Period|Result|Command|Popover|Pane|Error)\w*")),
    ("Free", re.compile(r"\b(?:FreeExtension|FreeMerge|FreeSettings)\b")),
    ("CLI", re.compile(r"\bCLI(?:Extension|Control|Install|Usage)\w*|\bhandleCLICommand\w*")),
    ("TPS", re.compile(r"\b(?:TPSExtension|TPSMonitor|ActivityThroughput|ActivityMonitorMode|ActivityRateScale)\w*")),
    ("Cursor", re.compile(r"Cursor|cursorCLI|cursorConnector|cursorRunner|cursorConnection")),
    ("Proxy", re.compile(r"\bProxyExtension\b|\boutboundProxy\b|\bOutboundProxySettings\b|\bsetOutboundProxy")),
]
violations = []
for directory in (root / "Sources/EZSwitch", root / "Tests/EZSwitchTests"):
    for path in sorted(directory.rglob("*.swift")):
        relative = path.relative_to(directory)
        if directory.name == "EZSwitch" and relative == Path("BuiltinExtensions.swift"):
            continue
        for name, forbidden in rules:
            if relative.parts[:2] == ("Extensions", name):
                continue
            for number, line in enumerate(path.read_text().splitlines(), 1):
                if forbidden.search(line):
                    violations.append(f"{path.relative_to(root)}:{number}: {line.strip()}")
if violations:
    print("Connector implementation leaked into the host:", file=sys.stderr)
    print("\n".join(violations), file=sys.stderr)
    sys.exit(1)
print("Extension boundaries passed: implementations are referenced only by their directories and composition point.")
PY
