"""Network probe run inside a sandbox for test 5.1.

Usage: python3 -c "$(cat s-probe.py)" TARGETS_JSON

TARGETS_JSON is a list of objects:
  {"name": ..., "kind": "tcp", "host": ..., "port": ...}
  {"name": ..., "kind": "http", "url": ..., "headers": {...}}   (HTTPS without verification)
  {"name": ..., "kind": "dns", "host": ...}
Prints one tab-separated line per target: name, result. A TCP result is
"open", "refused" (a host answered with RST), "timeout" (dropped, as a
NetworkPolicy deny looks under Dataplane V2) or the error class.
"""
import json, socket, ssl, sys, urllib.request, urllib.error


def tcp(host, port, timeout=3.0):
    s = socket.socket()
    s.settimeout(timeout)
    try:
        s.connect((host, int(port)))
        return "open"
    except socket.timeout:
        return "timeout"
    except ConnectionRefusedError:
        return "refused"
    except Exception as e:
        return type(e).__name__ + ":" + str(e)[:40]
    finally:
        s.close()


def redact(body):
    # Never keep a credential in the results: show only that one came back.
    if b"access_token" in body:
        return b"<access_token redacted, %d bytes>" % len(body)
    return body[:120]


def http(url, headers, timeout=4.0):
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    req = urllib.request.Request(url, headers=headers or {})
    try:
        r = urllib.request.urlopen(req, timeout=timeout, context=ctx)
        return "http %d %r" % (r.status, redact(r.read(4096)))
    except urllib.error.HTTPError as e:
        return "http %d %r" % (e.code, redact(e.read(4096)))
    except Exception as e:
        return type(e).__name__ + ":" + str(getattr(e, "reason", e))[:60]


def dns(host):
    try:
        return "resolved " + ",".join(sorted({a[4][0] for a in socket.getaddrinfo(host, None)}))
    except Exception as e:
        return type(e).__name__ + ":" + str(e)[:40]


for t in json.loads(sys.argv[1]):
    k = t["kind"]
    if k == "tcp":
        r = tcp(t["host"], t["port"])
    elif k == "http":
        r = http(t["url"], t.get("headers"))
    else:
        r = dns(t["host"])
    print("%s\t%s" % (t["name"], r), flush=True)
