#!/usr/bin/env bash
set -euo pipefail
: "${1:?Supply a kubeconfig context}"
kube=(kubectl --context "$1" -n opensandbox-system)
ingress=$("${kube[@]}" get ingress opensandbox -o json)
host_for() {
  jq -er --arg svc "$1" '.spec.rules[] | select(any(.http.paths[]; .backend.service.name == $svc)) | .host' <<< "$ingress"
}
api_host=$(host_for opensandbox-server)
gateway_host=$(host_for opensandbox-ingress-gateway)
# For the ASF cluster, dial its loopback mapping while preserving the actual
# request hostname. Use direct HTTPS for installations configured with TLS.
scheme=http
if jq -e '(.spec.tls // []) | length > 0' >/dev/null <<< "$ingress"; then
  scheme=https
fi
api_url="$scheme://$api_host/v1/sandboxes"
api_key=$("${kube[@]}" get secret opensandbox-api-key -o json |
  jq -er '.data["api-key"] | strings | @base64d | select(length > 0)')
# Pass credential headers through stdin.
http=(curl --silent --show-error --fail --proto "=$scheme" --connect-timeout 5)
if [[ $scheme == http ]]; then
  http+=(--noproxy '*' --connect-to "$api_host:80:127.0.0.1:8080" --connect-to "$gateway_host:80:127.0.0.1:8080")
fi
api() {
  printf 'OPEN-SANDBOX-API-KEY: %s\n' "$api_key" |
    "${http[@]}" --header @- --max-time 180 "$@"
}
echo "Checking $scheme ingress at $api_host and $gateway_host"
"${http[@]}" --max-time 10 "$scheme://$api_host/health" >/dev/null
payload='{
  "image": {"uri":"python:3.12-slim"},
  "entrypoint":["sh","-c","mkdir -p /tmp/probe && echo opensandbox-ready > /tmp/probe/health && exec python -m http.server 8000 --directory /tmp/probe"],
  "resourceLimits":{"cpu":"250m","memory":"256Mi"},
  "secureAccess":true,
  "timeout":300
}'
sandbox_id=$(api -H 'Content-Type: application/json' --data "$payload" "$api_url" | jq -er '.id | strings | select(length > 0)')
cleanup() {
  api -X DELETE "$api_url/$sandbox_id" >/dev/null || { echo "Cleanup failed for $sandbox_id (five-minute expiry)." >&2; return 1; }
}
trap cleanup EXIT
for ((attempt=0; attempt<60; attempt++)); do
  state=$(api "$api_url/$sandbox_id" | jq -er '.status.state')
  case "$state" in
    Running) break ;;
    Failed|Terminated|Stopping) echo "Sandbox $sandbox_id entered $state" >&2; exit 1 ;;
  esac
  sleep 2
done
[[ $state == Running ]] || { echo "Timed out waiting for $sandbox_id" >&2; exit 1; }
endpoint=$(api "$api_url/$sandbox_id/endpoints/8000")
address=$(jq -er '.endpoint' <<< "$endpoint")
address=${address#https://}
address=${address#http://}
[[ $address == "$gateway_host/"* ]] || { echo "Server advertised an unexpected gateway address." >&2; exit 1; }
token=$(jq -er '.headers | to_entries[] | select(.key | ascii_downcase == "opensandbox-secure-access") | .value | select(length > 0)' <<< "$endpoint")
for ((attempt=0; attempt<20; attempt++)); do
  if body=$(printf 'OpenSandbox-Secure-Access: %s\n' "$token" |
    "${http[@]}" --header @- --max-time 10 "$scheme://${address%/}/health") && [[ $body == opensandbox-ready ]]; then
    cleanup
    trap - EXIT
    echo "Both ingress routes passed. Deleted test sandbox $sandbox_id."
    exit 0
  fi
  sleep 2
done
echo "The sandbox marker was unreachable through $gateway_host." >&2
exit 1
