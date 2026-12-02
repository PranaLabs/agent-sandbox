# Runs inside res-client (curl and grpcurl containers, which share /tmp);
# lib.sh copies it to /tmp/tools.sh. Every call to the router authenticates with the Pod's own
# projected ServiceAccount token, which the router checks with TokenReview.
#
#   sh tools.sh grpc NAME SANDBOX CMD         ProcessService.Start through the router
#   sh tools.sh put NAME SANDBOX MIB          upload MIB of zeros through the router
#                                             (RATE limits the rate of put and get)
#   sh tools.sh get NAME SANDBOX PATH         download a file through the router
ROUTER=https://sandbox-router-svc.agent-sandbox-system.svc:8443
NS=sandbox-poc
TOKEN_FILE=/var/run/secrets/kubernetes.io/serviceaccount/token
# busybox date has no %N, so these logs have whole seconds; the probe
# (probe.py) has milliseconds.
now_s() { date +%s; }

case "$1" in
grpc)
  name=$2 sb=$3
  cmd=$(printf '%s' "$4" | sed 's/\\/\\\\/g; s/"/\\"/g')
  {
    echo "start $(now_s)"
    /bin/grpcurl -cacert /ca/ca.crt -servername sandbox-router-svc.agent-sandbox-system.svc -max-time 900 \
      -H "authorization: Bearer $(cat $TOKEN_FILE)" \
      -H "x-sandbox-id: $sb" -H "x-sandbox-namespace: $NS" -H "x-sandbox-port: 9090" \
      -d "{\"config\":{\"command\":[\"/bin/sh\",\"-c\",\"$cmd\"]}}" \
      sandbox-router-svc.agent-sandbox-system.svc:8443 process.v1.ProcessService/Start 2>&1
    rc=$?
    echo "end $(now_s) rc=$rc"
  } >"/tmp/grpc-$name.log" 2>&1
  ;;
put)
  name=$2 sb=$3 mib=$4
  {
    echo "start $(now_s)"
    head -c "$((mib * 1048576))" /dev/zero | curl -sS --cacert /ca/ca.crt -X PUT -T - --limit-rate "${RATE:-1000M}" \
      -H "Authorization: Bearer $(cat $TOKEN_FILE)" -H "Content-Type: application/octet-stream" \
      -H "X-Sandbox-ID: $sb" -H "X-Sandbox-Namespace: $NS" -H "X-Sandbox-Port: 8080" \
      -w '\nhttp=%{http_code} sent=%{size_upload} time=%{time_total}\n' "$ROUTER/v1/files/transfer/$name.bin"
    echo "end $(now_s) rc=$?"
  } >"/tmp/xfer-$name.log" 2>&1
  ;;
get)
  name=$2 sb=$3 path=$4
  {
    echo "start $(now_s)"
    curl -sS --cacert /ca/ca.crt -o /dev/null --limit-rate "${RATE:-20M}" \
      -H "Authorization: Bearer $(cat $TOKEN_FILE)" \
      -H "X-Sandbox-ID: $sb" -H "X-Sandbox-Namespace: $NS" -H "X-Sandbox-Port: 8080" \
      -w 'http=%{http_code} got=%{size_download} time=%{time_total}\n' "$ROUTER/v1/files/$path"
    echo "end $(now_s) rc=$?"
  } >"/tmp/xfer-$name.log" 2>&1
  ;;
esac
