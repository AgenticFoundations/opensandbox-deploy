#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

usage() {
  cat <<'HELP'
./setup.sh render INGRESS_CLASS          Render manifests without connecting to Kubernetes
./setup.sh deploy CONTEXT INGRESS_CLASS  Install or update, then test both ingress routes
./setup.sh verify CONTEXT                Retest a deployed release using a temporary sandbox
HELP
}
mode=${1:-help}
namespace=opensandbox-system
release_tag=release-1.3.0
case "$mode" in
  -h|--help|help) usage; exit 0 ;;
  render) [[ $# == 2 ]] || { usage >&2; exit 2; }; ingress_class=$2 ;;
  deploy) [[ $# == 3 ]] || { usage >&2; exit 2; }; context=$2; ingress_class=$3 ;;
  verify) [[ $# == 2 ]] || { usage >&2; exit 2; }; context=$2 ;;
  *) usage >&2; exit 2 ;;
esac

if [[ $mode != render ]]; then
  [[ -n $context ]] || { echo "Supply a kubeconfig context." >&2; exit 2; }
  for tool in kubectl curl jq; do command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }; done
fi
if [[ $mode == verify ]]; then
  exec ./verify.sh "$context"
fi
[[ $ingress_class =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || { echo "Invalid ingress class." >&2; exit 2; }
for tool in git helm openssl; do command -v "$tool" >/dev/null || { echo "Missing $tool" >&2; exit 1; }; done
if [[ $mode == deploy ]]; then
  kube=(kubectl --context "$context")
  "${kube[@]}" get ingressclass "$ingress_class" -o name
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
git clone --quiet --depth 1 --branch "$release_tag" https://github.com/opensandbox-group/OpenSandbox.git "$work/source"
chart="$work/source/manifests/charts/opensandbox"
helm dependency build "$chart" --skip-refresh >&2
# Package our two ingress routes in the same Helm release as their backends.
mkdir -p "$chart/templates"
cp ingress.yaml "$chart/templates/deployment-ingress.yaml"
options=(--namespace "$namespace" --values values.yaml --set-string "ingress.className=$ingress_class")
if [[ $mode == render ]]; then
  helm template opensandbox "$chart" "${options[@]}"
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
echo "Helm release is ready. Checking the API and sandbox gateway routes."
./verify.sh "$context"
