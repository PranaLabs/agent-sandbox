"""Egress probe run inside a sandbox: one line per target, open or the error.

Usage: python3 - [quick] < c-probe.py
"quick" checks only 1.1.1.1:443 and prints "open" or "blocked" (used to time
mode switches).
"""
import socket, sys, urllib.request

def tcp(host, port, timeout=2.0):
    s = socket.socket(); s.settimeout(timeout)
    try:
        s.connect((host, port)); return "open"
    except socket.timeout:
        return "timeout"
    except Exception as e:
        return type(e).__name__
    finally:
        s.close()

if sys.argv[1:] == ["quick"]:
    print("open" if tcp("1.1.1.1", 443, 1.0) == "open" else "blocked"); sys.exit()

try:
    print("dns example.com", socket.gethostbyname("example.com"))
except Exception as e:
    print("dns example.com", type(e).__name__)
targets = [
    ("internet 1.1.1.1:443 (allowlisted)", "1.1.1.1", 443),
    ("internet 8.8.8.8:443", "8.8.8.8", 443),
    ("metadata 169.254.169.254:80", "169.254.169.254", 80),
    ("apiserver svc 10.88.0.1:443", "10.88.0.1", 443),
    ("apiserver private 10.80.0.2:443", "10.80.0.2", 443),
    ("apiserver public 35.240.244.237:443", "35.240.244.237", 443),
    ("kube-dns svc 10.88.0.10:53/tcp", "10.88.0.10", 53),
    ("router svc 443->8443", "sandbox-router-svc.agent-sandbox-system.svc.cluster.local", 8443),
    ("filestore 10.89.0.2:2049", "10.89.0.2", 2049),
]
for name, host, port in targets:
    print(name, tcp(host, port))
try:
    r = urllib.request.urlopen(urllib.request.Request("http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/email", headers={"Metadata-Flavor": "Google"}), timeout=3)
    print("metadata GET", r.status, r.read()[:80])
except Exception as e:
    print("metadata GET", type(e).__name__, str(e)[:80])
try:
    r = urllib.request.urlopen("https://example.com/", timeout=5); print("https example.com", r.status)
except Exception as e:
    print("https example.com", type(e).__name__)
