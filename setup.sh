#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

usage() {
  cat <<'HELP'
./setup.sh render INGRESS_CLASS [--with-console]          Render Kubernetes manifests
./setup.sh deploy CONTEXT INGRESS_CLASS [--with-console]  Deploy and verify the selected components
./setup.sh console CONTEXT INGRESS_CLASS                 Add or update only the Developer Console
./setup.sh verify CONTEXT [--with-console]               Retest a deployed release
HELP
}
mode=${1:-help}
namespace=opensandbox-system
release_tag=release-1.3.0
with_console=false
if [[ $# -gt 0 && ${!#} == --with-console ]]; then
  with_console=true
  set -- "${@:1:$#-1}"
fi
case "$mode" in
  -h|--help|help) usage; exit 0 ;;
  render) [[ $# == 2 ]] || { usage >&2; exit 2; }; ingress_class=$2 ;;
  deploy|console) [[ $# == 3 ]] || { usage >&2; exit 2; }; context=$2; ingress_class=$3 ;;
  verify) [[ $# == 2 ]] || { usage >&2; exit 2; }; context=$2 ;;
  *) usage >&2; exit 2 ;;
esac

if [[ $mode != render ]]; then
  [[ -n $context ]] || { echo "Supply a kubeconfig context." >&2; exit 2; }
  for tool in kubectl curl jq; do command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }; done
fi
if [[ $mode == verify ]]; then
  ./verify.sh "$context"
  if "$with_console"; then ./console/verify.sh "$context"; fi
  exit 0
fi
[[ $ingress_class =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { echo "Invalid ingress class." >&2; exit 2; }
for tool in git helm openssl; do command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }; done
if [[ $mode != render ]]; then
  kube=(kubectl --context "$context")
  "${kube[@]}" get ingressclass "$ingress_class" -o name
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
git clone --quiet --depth 1 --branch "$release_tag" https://github.com/opensandbox-group/OpenSandbox.git "$work/source"
if [[ $mode == console ]]; then
  ./console/install.sh "$context" "$ingress_class" "$work/source"
  exit 0
fi
chart="$work/source/manifests/charts/opensandbox"
helm dependency build "$chart" --skip-refresh >&2
# Package our two ingress routes in the same Helm release as their backends.
mkdir -p "$chart/templates"
cp ingress.yaml "$chart/templates/deployment-ingress.yaml"
options=(--namespace "$namespace" --values values.yaml --set-string "ingress.className=$ingress_class")
if [[ $mode == render ]]; then
  helm template opensandbox "$chart" "${options[@]}"
  if "$with_console"; then
    helm template opensandbox-console console --namespace "$namespace" --set-string "ingressClass=$ingress_class"
  fi
  exit
fi

helm lint "$chart" "${options[@]}"
for ns in "$namespace" opensandbox; do
  if [[ -z $("${kube[@]}" get namespace "$ns" --ignore-not-found -o name) ]]; then
    "${kube[@]}" create namespace "$ns" || "${kube[@]}" get namespace "$ns" -o name
  fi
done
secret_name=opensandbox-api-key
secret=$("${kube[@]}" -n "$namespace" get secret "$secret_name" --ignore-not-found -o name)
if [[ -z $secret ]]; then
  # Create-only preserves credentials on upgrades and concurrent deploys.
  generated_key=$(openssl rand -hex 32)
  printf %s "$generated_key" |
    "${kube[@]}" -n "$namespace" create secret generic "$secret_name" --from-file=api-key=/dev/stdin ||
    "${kube[@]}" -n "$namespace" get secret "$secret_name" -o name
fi
helm upgrade --install opensandbox "$chart" --kube-context "$context" "${options[@]}" --wait --timeout 10m
"${kube[@]}" apply -f sandbox-network.yaml
echo "Helm release is ready. Checking the API and sandbox gateway routes."
./verify.sh "$context"
if "$with_console"; then
  ./console/install.sh "$context" "$ingress_class" "$work/source"
fi
