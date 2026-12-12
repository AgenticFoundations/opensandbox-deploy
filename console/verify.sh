#!/usr/bin/env bash
set -euo pipefail
context=${1:?Supply a k3d context}
kube=(kubectl --context "$context" -n opensandbox-system)
host=$("${kube[@]}" get ingress opensandbox-console -o jsonpath='{.spec.rules[0].host}')
base="http://$host"
http=(curl -q --silent --show-error --fail --max-time 30 --noproxy '*' --connect-to "$host:80:127.0.0.1:8080")
page=$("${http[@]}" "$base/login")
[[ $page == *'id="root"'* ]] || { echo "Expected the console login page" >&2; exit 1; }
# Keep the admin credential and returned session cookie out of files and argv.
headers=$("${kube[@]}" get secret opensandbox-console-auth -o json |
  jq -ce '{adminToken:(.data.BFF_ADMIN_TOKEN | @base64d)}' |
  "${http[@]}" -H 'Content-Type: application/json' --data-binary @- -D - -o /dev/null "$base/api/auth/admin")
cookie=$(printf '%s\n' "$headers" | tr -d '\r' | awk 'tolower($1) == "set-cookie:" {split($2, a, ";"); print a[1]; exit}')
[[ $cookie == opensandbox_console_session=* ]] || { echo "Console login did not return a session" >&2; exit 1; }
printf 'Cookie: %s\n' "$cookie" | "${http[@]}" --header @- "$base/api/admin/tenants" |
  jq -e '.. | objects | select(.name? == "local")' >/dev/null
printf 'Cookie: %s\n' "$cookie" | "${http[@]}" --header @- "$base/api/admin/sandboxes?tenant=local" |
  jq -e '(.items | type == "array") and .pagination.tenantErrors == []' >/dev/null
echo "Console login, tenant lookup, and sandbox listing passed through Traefik."
