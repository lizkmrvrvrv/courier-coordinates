SHELL := /bin/bash
K8S := 1.35.0
CRDS := https://raw.githubusercontent.com/datreeio/CRDs-catalog/main
ISTIO := --repo https://blob.istio.io/istio-release/charts --version 1.32.1
PROM := --repo https://prometheus-community.github.io/helm-charts --version 95.0.0

.PHONY: check check-infra check-base check-dev check-prod

check: check-infra check-base check-dev check-prod

check-infra:
	tofu -chdir=infra/terraform init -backend=false
	tofu -chdir=infra/terraform validate
	tofu -chdir=infra/platform init -backend=false
	tofu -chdir=infra/platform validate

check-base:
	helm template istio-base base $(ISTIO) -n istio-system --kube-version $(K8S) > /dev/null

check-dev check-prod: check-%:
	helm lint deploy -f deploy/values-$*.yaml
	set -o pipefail && helm template courier deploy -n courier --kube-version $(K8S) \
		-f deploy/values-$*.yaml | kubeconform -strict -summary -kubernetes-version $(K8S) \
		-schema-location default -schema-location '$(CRDS)/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
	helm template istiod istiod $(ISTIO) -n istio-system --kube-version $(K8S) \
		-f infra/platform/istiod-$*.yaml > /dev/null
	helm template istio-ingressgateway gateway $(ISTIO) -n istio-ingress --kube-version $(K8S) \
		-f infra/platform/gateway-$*.yaml --set-string service.loadBalancerIP=192.0.2.10 > /dev/null
	set -o pipefail && helm template monitoring kube-prometheus-stack $(PROM) -n monitoring \
		--include-crds --kube-version $(K8S) -f infra/platform/monitoring-values-$*.yaml | \
		awk '/^---/ {deploy=0} /^kind: Deployment$$/ {deploy=1} \
		     deploy && /name: .*operator$$/ {op=1} /^kind: Prometheus$$/ {prom=1} \
		     /^  name: (prometheuses|servicemonitors|podmonitors|prometheusrules)\.monitoring\.coreos\.com$$/ {crd[$$2]=1} \
		     END {exit !(op && prom && length(crd)==4)}'

.PHONY: check-hw4
check-hw4:
	bash scripts/check-hw4.sh $(K8S)
