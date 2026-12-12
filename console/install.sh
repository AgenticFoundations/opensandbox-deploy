#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
context=${1:?Supply a k3d context}
ingress_class=${2:?Supply an ingress class}
source_dir=${3:?Supply the upstream checkout}
[[ $context == k3d-?* ]] || { echo "Local image import needs a k3d context." >&2; exit 1; }
cluster=${context#k3d-}
kube=(kubectl --context "$context" -n opensandbox-system)
engine=(docker --context "${CONSOLE_DOCKER_CONTEXT:-orbstack}")
"${kube[@]}" get svc opensandbox-server -o name
"${kube[@]}" get secret opensandbox-api-key -o name
architecture=$("${kube[@]}" get nodes -o json | jq -er '[.items[].status.nodeInfo.architecture] | unique | select(length == 1) | first')
version=$(helm show chart . | awk '$1 == "appVersion:" {print $2}' | tr -d '"')
[[ $(git -C "$source_dir" describe --tags --exact-match) == "release-$version" ]] || {
  echo "Match the console Chart.yaml appVersion to the upstream release." >&2
  exit 1
}
images=()
for component in bff web; do
  image="opensandbox-local/console-$component:$version"
  "${engine[@]}" build --platform "linux/$architecture" -t "$image" "$source_dir/console/$component"
  images+=("$image")
done
# k3d takes its engine socket from DOCKER_HOST. Use the same one as the build.
socket=$("${engine[@]}" context inspect "${CONSOLE_DOCKER_CONTEXT:-orbstack}" --format '{{.Endpoints.docker.Host}}')
DOCKER_HOST="$socket" k3d image import --mode direct --cluster "$cluster" "${images[@]}"

secret=opensandbox-console-auth
existing=$("${kube[@]}" get secret "$secret" --ignore-not-found -o name)
if [[ -z $existing ]]; then
  admin=$(openssl rand -hex 32)
  signing=$(openssl rand -hex 32)
  printf 'BFF_ADMIN_TOKEN=%s\nBFF_SESSION_SECRET=%s\n' "$admin" "$signing" |
    "${kube[@]}" create secret generic "$secret" --from-env-file=/dev/stdin ||
    "${kube[@]}" get secret "$secret" -o name
fi
helm upgrade --install opensandbox-console . --namespace opensandbox-system \
  --kube-context "$context" --set-string "ingressClass=$ingress_class" --wait --timeout 5m
./verify.sh "$context"
