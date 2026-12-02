"""Router probe run in res-client's python container (lib.sh probe_start).

Usage: python3 probe.py NAME SANDBOX INTERVAL_S
GET /v1/health on SANDBOX through the router every INTERVAL_S seconds until
/tmp/probe-NAME.stop exists. Logs "<epoch ms> <http code or error> <seconds>"
to /tmp/probe-NAME.log. The token is re-read every call: it is the Pod's own
projected ServiceAccount token, which the router checks with TokenReview.
"""
import os, ssl, sys, time, urllib.error, urllib.request

name, sandbox, interval = sys.argv[1], sys.argv[2], float(sys.argv[3])
url = "https://sandbox-router-svc.agent-sandbox-system.svc:8443/v1/health"
ctx = ssl.create_default_context(cafile="/ca/ca.crt")
stop = "/tmp/probe-%s.stop" % name
if os.path.exists(stop):
    os.remove(stop)
with open("/tmp/probe-%s.log" % name, "w", buffering=1) as out:
    while not os.path.exists(stop):
        token = open("/var/run/secrets/kubernetes.io/serviceaccount/token").read().strip()
        req = urllib.request.Request(url, headers={
            "Authorization": "Bearer " + token, "X-Sandbox-ID": sandbox,
            "X-Sandbox-Namespace": "sandbox-poc", "X-Sandbox-Port": "8080"})
        t = time.time()
        try:
            with urllib.request.urlopen(req, timeout=3, context=ctx) as r:
                r.read()
                code = str(r.status)
        except urllib.error.HTTPError as e:
            code = str(e.code)
        except Exception as e:
            code = "ERR:" + type(e).__name__
        out.write("%d %s %.3f\n" % (t * 1000, code, time.time() - t))
        time.sleep(interval)
