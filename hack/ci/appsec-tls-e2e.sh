#!/usr/bin/env bash
# With TLS, agents and AppSec authenticate to LAPI with client certificates, but bouncers still use API keys:
# AppSec checks them by calling LAPI with the key and without a client certificate. This installs the chart
# with charts/crowdsec/ci/tls-values.yaml and a pre-registered bouncer key, then checks, from a pod:
#   - AppSec allows a clean request and blocks /.env with a valid key, and rejects an invalid key;
#   - LAPI accepts the key over HTTPS without a client certificate.
# Needs the cluster prepared by the CI install job (cert-manager, PostgreSQL, the crowdsec namespace and DB Secret).
set -euo pipefail

NS=crowdsec
RELEASE=appsec-tls-e2e
PREFIX="${RELEASE}-crowdsec"
KEY=ci-appsec-tls-e2e-bouncer-key
CHART_DIR="$(cd "$(dirname "$0")/../../charts/crowdsec" && pwd)"

cleanup() {
  kubectl -n "$NS" delete pod "${RELEASE}-client" --ignore-not-found --wait=false >/dev/null
  helm -n "$NS" uninstall "$RELEASE" --wait >/dev/null 2>&1 || true
}
dump() {
  echo "::group::Diagnostics"
  kubectl -n "$NS" get pods -o wide || true
  kubectl -n "$NS" logs -l "app.kubernetes.io/instance=$RELEASE,app.kubernetes.io/component=appsec" --tail=50 || true
  kubectl -n "$NS" logs -l "app.kubernetes.io/instance=$RELEASE,app.kubernetes.io/component=lapi" -c lapi --tail=50 || true
  echo "::endgroup::"
}
trap 'dump; cleanup' ERR
trap cleanup EXIT

helm -n "$NS" install "$RELEASE" "$CHART_DIR" -f "$CHART_DIR/ci/tls-values.yaml" \
  --set "lapi.env[0].name=BOUNCER_KEY_e2e" --set "lapi.env[0].value=$KEY" --wait --timeout 10m
# `--wait` does not wait for a DaemonSet on a single node
kubectl -n "$NS" rollout status "daemonset/${PREFIX}-appsec" --timeout=5m

# Client pod with the CA of the LAPI certificate, and no client certificate
kubectl -n "$NS" apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${RELEASE}-client
spec:
  restartPolicy: Never
  containers:
    - name: client
      image: curlimages/curl:8.17.0
      command: [sleep, "900"]
      volumeMounts: [{name: ca, mountPath: /ca, readOnly: true}]
  volumes:
    - name: ca
      secret: {secretName: ${PREFIX}-lapi-tls, items: [{key: ca.crt, path: ca.crt}]}
EOF
kubectl -n "$NS" wait "pod/${RELEASE}-client" --for=condition=Ready --timeout=3m

# HTTP status of a request to AppSec, as a bouncer sends it: appsec <key> <uri>
appsec() {
  kubectl -n "$NS" exec "${RELEASE}-client" -- curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
    -H "X-Crowdsec-Appsec-Api-Key: $1" -H "X-Crowdsec-Appsec-Ip: 192.0.2.10" -H "X-Crowdsec-Appsec-Uri: $2" \
    -H "X-Crowdsec-Appsec-Host: example.com" -H "X-Crowdsec-Appsec-Verb: GET" \
    "http://${PREFIX}-appsec.${NS}.svc:7422/" || true
}
# expect <description> <expected status> <command...>, retried while AppSec and LAPI finish starting
expect() {
  local what="$1" want="$2" got=""
  shift 2
  for _ in $(seq 24); do
    got=$("$@")
    [ "$got" = "$want" ] && { echo "ok: $what ($got)"; return 0; }
    sleep 5
  done
  echo "FAILED: $what: expected $want, got ${got:-no answer}"
  return 1
}

lapi_stream() {
  kubectl -n "$NS" exec "${RELEASE}-client" -- curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
    --cacert /ca/ca.crt -H "X-Api-Key: $KEY" \
    "https://${PREFIX}-lapi.${NS}.svc:8080/v1/decisions/stream?startup=true" || true
}

expect "LAPI accepts the bouncer API key over HTTPS without client certificate" 200 lapi_stream
expect "AppSec allows a clean request with a valid bouncer key" 200 appsec "$KEY" /
expect "AppSec blocks /.env with a valid bouncer key" 403 appsec "$KEY" /.env
expect "AppSec rejects an invalid bouncer key" 401 appsec wrong-key /
