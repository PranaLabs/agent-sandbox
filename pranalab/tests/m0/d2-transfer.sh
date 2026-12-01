#!/usr/bin/env bash
# D2: file transfer limits through the router (TLS, tokenreview) to
# sandboxd's REST API: the largest single upload and download that work, and
# the extract=tar limits (100,000 entries, 1 GiB of file data) with archives
# just under and just over each. The router runs with --proxy-timeout=180s.
#
#   ./d2-transfer.sh [SIZES_MIB]      default "256 1024 2048 4096"
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
m0_guard
start_run d2-transfer
TEST=d2-transfer
SIZES=${1:-256 1024 2048 4096}
client_pod >/dev/null
SB=m0-d2-target
apply_rendered d2-target.yaml NAME=$SB
wait_ready $SB 900s
cx() { k -n "$NS" exec m0-client -c curl -- sh -c "$*"; }

echo -e "op\tMiB\thttp\tseconds\tMB_per_s" >"$RESULTS/d2-files.tsv"
for mib in $SIZES; do
  cx "rm -f /tmp/f.bin; head -c $((mib << 20)) /dev/urandom >/tmp/f.bin"
  out=$(router_curl $SB 8080 -o /dev/null -T /tmp/f.bin -w '%{http_code} %{time_total} %{speed_upload}' "$ROUTER_URL/v1/files/data/f-$mib.bin" 2>&1 || true)
  echo -e "upload\t$mib\t$(echo "$out" | awk '{printf "%s\t%s\t%.0f", $1, $2, $3/1e6}')\t$out" | tee -a "$RESULTS/d2-files.tsv" >&2
  rec d2-stat kx $SB agent "ls -l /data/f-$mib.bin 2>&1"
  out=$(router_curl $SB 8080 -o /dev/null -w '%{http_code} %{time_total} %{speed_download} %{size_download}' "$ROUTER_URL/v1/files/data/f-$mib.bin" 2>&1 || true)
  echo -e "download\t$mib\t$(echo "$out" | awk '{printf "%s\t%s\t%.0f", $1, $2, $3/1e6}')\t$out" | tee -a "$RESULTS/d2-files.tsv" >&2
  kx $SB agent "rm -f /data/f-$mib.bin"
done
cx "rm -f /tmp/f.bin"

echo -e "archive\thttp\tbody" >"$RESULTS/d2-tar.tsv"
put_tar() { # put_tar NAME DIR_IN_CLIENT
  local body
  body=$(router_curl $SB 8080 -T "/tmp/$1.tar" -w ' http=%{http_code} t=%{time_total}' "$ROUTER_URL/v1/files/data/x-$1?extract=tar" 2>&1 | tail -c 300)
  echo -e "$1\t$body" | tee -a "$RESULTS/d2-tar.tsv" >&2
  rec "d2-tar-$1-left" kx $SB agent "find /data/x-$1 -type f 2>/dev/null | wc -l; du -sh /data/x-$1 2>/dev/null"
  kx $SB agent "rm -rf /data/x-$1"
}
for n in 100000 100001; do
  cx "rm -rf /tmp/t && mkdir -p /tmp/t && cd /tmp/t && seq 1 $n | xargs touch && cd /tmp && tar cf /tmp/e$n.tar -C /tmp/t . && ls -l /tmp/e$n.tar"
  put_tar "e$n"
  cx "rm -rf /tmp/t /tmp/e$n.tar"
done
# 1 GiB of file data exactly, and 1 GiB + 1 MiB.
for extra in 0 1; do
  cx "rm -rf /tmp/t && mkdir -p /tmp/t && head -c $(( (1024 + extra) << 20 )) /dev/urandom >/tmp/t/big.bin && tar cf /tmp/s$extra.tar -C /tmp/t . && rm -rf /tmp/t && ls -l /tmp/s$extra.tar"
  put_tar "s$extra"
  cx "rm -f /tmp/s$extra.tar"
done
log "done; results in $RESULTS"
