"""Connect to each target and print one line per target.

Targets: tcp:HOST:PORT (TCP connect), an http:// or https:// URL (GET,
status and the first bytes), dns:NAME (resolve). Every attempt times out after PROBE_TIMEOUT seconds
(default 3); each line ends with the time the attempt took.
"""
import os
import socket
import time
import sys
import urllib.request

TIMEOUT = float(os.environ.get("PROBE_TIMEOUT", "3"))

for target in sys.argv[1:]:
    start = time.monotonic()
    kind, _, rest = target.partition(":")
    if target.startswith(("http://", "https://")):
        kind, rest = "http", target
    try:
        if kind == "tcp":
            host, _, port = rest.rpartition(":")
            with socket.create_connection((host, int(port)), timeout=TIMEOUT):
                result = "open"
        elif kind == "http":
            with urllib.request.urlopen(rest, timeout=TIMEOUT) as r:
                result = f"{r.status} {r.read(60)!r}"
        elif kind == "dns":
            result = socket.gethostbyname(rest)
        else:
            result = "unknown kind"
    except Exception as e:  # noqa: BLE001 - the error class is the result
        result = f"{type(e).__name__}: {str(e)[:80]}"
    print(f"{target} -> {result} ({(time.monotonic() - start) * 1000:.0f} ms)", flush=True)
