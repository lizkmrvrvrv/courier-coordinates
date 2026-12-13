provider "helm" {
  kubernetes = {
    config_path    = pathexpand(var.kubeconfig_path)
    config_context = var.kubeconfig_context
  }
}

locals {
  istio_repository      = "https://blob.istio.io/istio-release/charts"
  istio_version         = "1.32.1"
  prometheus_repository = "https://prometheus-community.github.io/helm-charts"
  prometheus_version    = "95.0.0"
}

resource "helm_release" "istio_base" {
  name             = "istio-base"
  repository       = local.istio_repository
  chart            = "base"
  version          = local.istio_version
  namespace        = "istio-system"
  create_namespace = true
  wait             = true
}

resource "helm_release" "istiod" {
  name             = "istiod"
  repository       = local.istio_repository
  chart            = "istiod"
  version          = local.istio_version
  namespace        = "istio-system"
  create_namespace = true
  wait             = true

  values     = [file("${path.module}/istiod-${var.env}.yaml")]
  depends_on = [helm_release.istio_base]
}

resource "helm_release" "ingress_gateway" {
  name             = "istio-ingressgateway"
  repository       = local.istio_repository
  chart            = "gateway"
  version          = local.istio_version
  namespace        = "istio-ingress"
  create_namespace = true
  wait             = true

  values = [
    file("${path.module}/gateway-${var.env}.yaml"),
    yamlencode({ service = { loadBalancerIP = var.gateway_ip } })
  ]

  depends_on = [helm_release.istiod]
}

resource "helm_release" "monitoring" {
  name             = "monitoring"
  repository       = local.prometheus_repository
  chart            = "kube-prometheus-stack"
  version          = local.prometheus_version
  namespace        = "monitoring"
  create_namespace = true
  wait             = true

  values = [file("${path.module}/${var.monitoring_values_file}")]
}
