#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
k8s=$1
istio=1.32.1
stack=95.0.0
argocd=3.3.0
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/schemas" "$tmp/cache" "$tmp/platform" "$tmp/lint"
cp tests/{apiserver,s1}.test.yaml "$tmp/"

download() {
  curl -fsSL --retry 3 "$1" -o "$tmp/$2"
}

# При отсутствии promtool забираем только бинарник из проверенного архива.
if ! command -v promtool >/dev/null; then
  version=3.16.0
  os=$(uname -s | tr '[:upper:]' '[:lower:]')
  case $(uname -m) in
    x86_64) arch=amd64 ;;
    arm64|aarch64) arch=arm64 ;;
    *) echo "Установите promtool $version для этой архитектуры" >&2; exit 1 ;;
  esac
  dist=prometheus-$version.$os-$arch
  url=https://github.com/prometheus/prometheus/releases/download/v$version
  download "$url/sha256sums.txt" sha256sums.txt
  download "$url/$dist.tar.gz" "$dist.tar.gz"
  (
    cd "$tmp"
    awk -v file="$dist.tar.gz" '$2 == file' sha256sums.txt | shasum -a 256 -c -
    tar -xzf "$dist.tar.gz" --strip-components=1 "$dist/promtool"
  )
  export PATH="$tmp:$PATH"
fi

helm version --short
kubeconform -v
tofu version
promtool --version
python3 -c 'import sys, yaml; print("Python", sys.version.split()[0], "PyYAML", yaml.__version__)'
echo "Kubernetes $k8s, Istio $istio, kube-prometheus-stack $stack, Argo CD $argocd"

# Оставляем lock-файл и плагины в рабочем каталоге проверки.
cp infra/platform/*.tf infra/platform/*.yaml "$tmp/platform/"
tofu -chdir="$tmp/platform" init -backend=false -input=false
tofu -chdir="$tmp/platform" validate
helm dependency list deploy

for chart in base istiod gateway; do
  download "https://blob.istio.io/istio-release/charts/$chart-$istio.tgz" "$chart.tgz"
done
release=https://github.com/prometheus-community/helm-charts/releases/download/kube-prometheus-stack-$stack
download "$release/kube-prometheus-stack-$stack.tgz" monitoring.tgz
for kind in application appproject; do
  download "https://raw.githubusercontent.com/argoproj/argo-cd/v$argocd/manifests/crds/$kind-crd.yaml" "$kind.yaml"
done
download "https://raw.githubusercontent.com/kubernetes/kubernetes/v$k8s/api/openapi-spec/v3/apis__apiextensions.k8s.io__v1_openapi.json" apiextensions.json

render() {
  local name=$1 chart=$2 namespace=$3
  shift 3
  helm lint "$chart" -n "$namespace" --kube-version "$k8s" "$@"
  helm template "$name" "$chart" -n "$namespace" --kube-version "$k8s" --include-crds "$@" > "$tmp/$name.yaml"
}

for env in dev prod; do
  echo "Checking $env"
  render istio-base "$tmp/base.tgz" istio-system
  render istiod "$tmp/istiod.tgz" istio-system -f "infra/platform/istiod-$env.yaml"
  render istio-ingressgateway "$tmp/gateway.tgz" istio-ingress -f "infra/platform/gateway-$env.yaml" \
    --set-string service.loadBalancerIP=192.0.2.10
  render monitoring "$tmp/monitoring.tgz" monitoring -f "infra/platform/monitoring-values-$env.yaml"
  render courier deploy courier -f "deploy/values-$env.yaml"
  python3 scripts/check_manifests.py "$tmp" "$env"
  kubeconform -strict -summary -kubernetes-version "$k8s" -cache "$tmp/cache" \
    -schema-location "$tmp/schemas/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json" \
    -schema-location default "$tmp"/{istio-base,istiod,istio-ingressgateway,monitoring,courier}.yaml \
    "deploy/argocd/$env.yaml" deploy/telemetry monitoring
  promtool check rules --lint=all --lint-fatal "$tmp"/lint/*.yaml "$tmp/s1.rules.yaml"
  promtool test rules "$tmp/apiserver.test.yaml" "$tmp/s1.test.yaml"
done
