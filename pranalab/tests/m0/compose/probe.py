"""Connect to each target and print one line per target.

Targets: tcp:HOST:PORT (TCP connect), an http:// or https:// URL (GET,
status and the first bytes), dns:NAME (resolve). Every attempt times out after 3 s.
"""
import socket
import sys
import urllib.request

for target in sys.argv[1:]:
    kind, _, rest = target.partition(":")
    if target.startswith(("http://", "https://")):
        kind, rest = "http", target
    try:
        if kind == "tcp":
            host, _, port = rest.rpartition(":")
            with socket.create_connection((host, int(port)), timeout=3):
                result = "open"
        elif kind == "http":
            with urllib.request.urlopen(rest, timeout=3) as r:
                result = f"{r.status} {r.read(60)!r}"
        elif kind == "dns":
            result = socket.gethostbyname(rest)
        else:
            result = "unknown kind"
    except Exception as e:  # noqa: BLE001 - the error class is the result
        result = f"{type(e).__name__}: {str(e)[:80]}"
    print(f"{target} -> {result}", flush=True)
