#!/usr/bin/env python3
"""Exercise the exact install-result.env validator embedded in install-3xui.sh."""
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile

source = Path("lib/install-3xui.sh").read_text(encoding="utf-8")
match = re.search(r'python3 - "\$result_file" <<\x27PYRESULT\'\n(.*?)\nPYRESULT', source, re.S)
if not match:
    raise SystemExit("Could not locate embedded install-result validator")
validator = match.group(1)

def run(entries, expected):
    with tempfile.NamedTemporaryFile("w", encoding="utf-8") as handle:
        handle.write("\n".join(f"{key}={value}" for key, value in entries) + "\n")
        handle.flush()
        result = subprocess.run([sys.executable, "-c", validator, handle.name],
                                text=True, capture_output=True)
    if (result.returncode == 0) != expected:
        raise SystemExit(f"Unexpected validator result: {result.stderr}")

valid = [
    ("XUI_USERNAME", shlex.quote("admin")),
    ("XUI_PASSWORD", shlex.quote("pass with spaces")),
    ("XUI_PANEL_PORT", "23456"),
    ("XUI_WEB_BASE_PATH", "0123456789abcdef"),
    ("XUI_ACCESS_URL", shlex.quote("https://example.invalid:23456/0123456789abcdef")),
    ("XUI_API_TOKEN", shlex.quote("token-value")),
    ("XUI_DB_TYPE", "sqlite"),
]
run(valid, True)
run(valid + [("XUI_UNKNOWN", "bad")], False)
run(valid + [("XUI_PANEL_PORT", "23457")], False)
run([(k, v) for k, v in valid if k != "XUI_WEB_BASE_PATH"], False)
run([(k, ("postgres" if k == "XUI_DB_TYPE" else v)) for k, v in valid], False)
print("install-result.env parser tests passed")
