locals {
  pod_cidr     = "10.112.0.0/16"
  service_cidr = "10.96.0.0/16"
}

resource "yandex_vpc_security_group" "kubernetes" {
  name       = "kubernetes-${var.env}"
  network_id = yandex_vpc_network.main.id

  ingress {
    protocol          = "ANY"
    predefined_target = "self_security_group"
  }
  ingress {
    protocol       = "ANY"
    v4_cidr_blocks = [local.pod_cidr, local.service_cidr]
  }
  ingress {
    protocol       = "ICMP"
    v4_cidr_blocks = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]
  }
  dynamic "ingress" {
    for_each = [443, 6443]
    content {
      protocol       = "TCP"
      port           = ingress.value
      v4_cidr_blocks = [var.cidr]
    }
  }
  egress {
    protocol       = "ANY"
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "yandex_vpc_security_group" "gateway" {
  name       = "gateway-${var.env}"
  network_id = yandex_vpc_network.main.id

  # NLB сохраняет IP клиента и меняет порт 443 на NodePort сервиса Istio.
  ingress {
    protocol       = "TCP"
    port           = 30443
    v4_cidr_blocks = ["0.0.0.0/0"]
  }
  ingress {
    protocol          = "TCP"
    from_port         = 0
    to_port           = 65535
    predefined_target = "loadbalancer_healthchecks"
  }
}

resource "yandex_vpc_security_group" "postgres" {
  name       = "postgres-${var.env}"
  network_id = yandex_vpc_network.main.id

  ingress {
    protocol          = "TCP"
    port              = 6432
    security_group_id = yandex_vpc_security_group.kubernetes.id
  }
  ingress {
    protocol       = "TCP"
    port           = 6432
    v4_cidr_blocks = [local.pod_cidr]
  }
  dynamic "ingress" {
    for_each = var.env == "prod" ? [var.dr_egress_cidr] : []
    content {
      description    = "PostgreSQL subscribers in St Petersburg"
      protocol       = "TCP"
      port           = 6432
      v4_cidr_blocks = [ingress.value]
    }
  }
}
