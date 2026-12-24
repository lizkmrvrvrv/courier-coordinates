#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
k8s=1.35.0
platform=infra/platform
istio=https://blob.istio.io/istio-release/charts
prom=https://prometheus-community.github.io/helm-charts
schemas='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HELM_CACHE_HOME="$tmp/helm"
mkdir -p "$HELM_CACHE_HOME/repository"
helm version --short
kubeconform -v
if command -v tofu >/dev/null; then
  iac=tofu
  mirror="$tmp/plugins/registry.opentofu.org/yandex-cloud/yandex"
  mkdir -p "$mirror"
  target=$(tofu version | awk '/^on / {print $2}')
  archive="terraform-provider-yandex_0.175.0_${target}.zip"
  curl -fsSL "https://terraform-mirror.yandexcloud.net/registry.terraform.io/yandex-cloud/yandex/$archive" -o "$mirror/$archive"
  if [[ "$target" == darwin_arm64 ]]; then
    echo "cf88d16669e71d735815b2535aac072fd40aea9eac48458cd51f78a01b386cff  $mirror/$archive" | shasum -a 256 -c -
  fi
  tofu -chdir=infra/terraform init -backend=false -plugin-dir="$tmp/plugins"
else
  iac=terraform
  terraform -chdir=infra/terraform init -backend=false
fi
"$iac" version
"$iac" -chdir=infra/platform init -backend=false
"$iac" -chdir=infra/terraform validate
"$iac" -chdir=infra/platform validate
helm dependency list deploy
helm template istio-base base --repo "$istio" --version 1.32.1 \
  --namespace istio-system --kube-version "$k8s" > "$tmp/base.yaml"
for env in dev prod; do
  echo "Checking $env"
  values="deploy/values-$env.yaml"
  helm lint deploy -f "$values"
  helm template courier deploy -n courier -f "$values" --kube-version "$k8s" > "$tmp/apps-$env.yaml"
  kubeconform -strict -summary -kubernetes-version "$k8s" \
    -schema-location default -schema-location "$schemas" "$tmp/apps-$env.yaml"
  helm template istiod istiod --repo "$istio" --version 1.32.1 \
    -n istio-system --kube-version "$k8s" -f "$platform/istiod-$env.yaml" > "$tmp/istiod.yaml"
  helm template istio-ingressgateway gateway --repo "$istio" --version 1.32.1 \
    -n istio-ingress --kube-version "$k8s" -f "$platform/gateway-$env.yaml" \
    --set-string service.loadBalancerIP=192.0.2.10 > "$tmp/gateway.yaml"
  helm template monitoring kube-prometheus-stack --repo "$prom" --version 95.0.0 \
    --include-crds --kube-version "$k8s" -n monitoring \
    -f "$platform/monitoring-values-$env.yaml" > "$tmp/monitoring.yaml"
  for crd in prometheuses servicemonitors podmonitors prometheusrules; do
    grep -Fq "name: $crd.monitoring.coreos.com" "$tmp/monitoring.yaml" || {
      echo "Missing CRD $crd" >&2
      exit 1
    }
  done
  grep -q '^kind: Prometheus$' "$tmp/monitoring.yaml"
  awk '/^---/{deployment=0} /^kind: Deployment$/{deployment=1}
       deployment && /name: .*operator/{found=1} END{exit !found}' "$tmp/monitoring.yaml"
done

# В резерве нужен локальный PVC. Остальные параметры мониторинга совпадают с prod.
helm template monitoring kube-prometheus-stack --repo "$prom" --version 95.0.0 \
  --kube-version "$k8s" -n monitoring -f "$platform/monitoring-values-prod.yaml" \
  -f "$platform/monitoring-values-dr.yaml" > "$tmp/monitoring-dr.yaml"
grep -q 'storageClassName: spb-ssd' "$tmp/monitoring-dr.yaml"

# Тот же порядок, что у dr_values из Terraform, без подключения к облаку.
echo 'publishers:' > "$tmp/publishers.yaml"
for ((i=0; i<12; ++i)); do
  echo "  - source-$i.example.com" >> "$tmp/publishers.yaml"
done
dr_values=(-f deploy/values-prod.yaml -f "$tmp/publishers.yaml")
helm lint infra/dr "${dr_values[@]}" --set subscribe=true
for subscribe in false true; do
  helm template storage infra/dr "${dr_values[@]}" --set "subscribe=$subscribe" > "$tmp/dr.yaml"
  test "$(grep -c '^kind: Cluster$' "$tmp/dr.yaml")" -eq 12
  if [[ "$subscribe" == true ]]; then
    test "$(grep -c '^kind: Subscription$' "$tmp/dr.yaml")" -eq 12
  elif grep -q '^kind: Subscription$' "$tmp/dr.yaml"; then
    exit 1
  fi
  kubeconform -strict -summary -schema-location "$schemas" "$tmp/dr.yaml"
done
helm template courier deploy -f deploy/values-prod.yaml -f deploy/values-dr.yaml \
  --kube-version "$k8s" -n courier > "$tmp/apps-dr.yaml"
for name in DR_TICK_SECONDS DR_ACK_TIMEOUT_MS DR_MAX_LAG_SECONDS; do
  test "$(grep -c "name: $name" "$tmp/apps-prod.yaml")" -eq 1
done
if grep -Eq 'name: DR_' "$tmp/apps-dr.yaml" "$tmp/apps-dev.yaml"; then
  echo "Dev and DR must work independently of the primary publisher" >&2
  exit 1
fi
kubeconform -strict -summary -kubernetes-version "$k8s" \
  -schema-location default -schema-location "$schemas" "$tmp/apps-dr.yaml"
