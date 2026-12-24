terraform {
  required_version = ">= 1.6.3, < 2.0"
  backend "s3" {}
  required_providers {
    yandex = {
      source  = "yandex-cloud/yandex"
      version = "~> 0.175.0"
    }
  }
}

provider "yandex" {
  zone = var.zones[0]
}

resource "yandex_vpc_network" "main" {
  name = "courier-${var.env}"
}

resource "yandex_vpc_gateway" "nat" {
  name = "nat-${var.env}"
  shared_egress_gateway {}
}

resource "yandex_vpc_route_table" "private" {
  network_id = yandex_vpc_network.main.id
  static_route {
    destination_prefix = "0.0.0.0/0"
    gateway_id         = yandex_vpc_gateway.nat.id
  }
}

resource "yandex_vpc_subnet" "zone" {
  for_each       = toset(var.zones)
  name           = "courier-${var.env}-${each.key}"
  network_id     = yandex_vpc_network.main.id
  zone           = each.key
  v4_cidr_blocks = [cidrsubnet(var.cidr, 8, index(var.zones, each.key))]
  route_table_id = yandex_vpc_route_table.private.id
}

resource "yandex_vpc_address" "ingress" {
  name = "ingress-${var.env}"
  external_ipv4_address {
    zone_id = var.zones[0]
  }
}

output "gateway_ip" {
  value = yandex_vpc_address.ingress.external_ipv4_address[0].address
}

resource "yandex_kubernetes_cluster" "main" {
  name                    = "courier-${var.env}"
  network_id              = yandex_vpc_network.main.id
  service_account_id      = var.cluster_sa
  node_service_account_id = var.node_sa
  cluster_ipv4_range      = local.pod_cidr
  service_ipv4_range      = local.service_cidr
  release_channel         = "REGULAR"

  master {
    security_group_ids = [yandex_vpc_security_group.kubernetes.id]
    version            = "1.35"
    public_ip          = false
    dynamic "master_location" {
      for_each = yandex_vpc_subnet.zone
      content {
        zone      = master_location.key
        subnet_id = master_location.value.id
      }
    }
  }
}

resource "yandex_kubernetes_node_group" "pool" {
  for_each   = yandex_vpc_subnet.zone
  cluster_id = yandex_kubernetes_cluster.main.id
  name       = "workers-${var.env}-${each.key}"
  version    = "1.35"

  instance_template {
    platform_id = "standard-v3"
    resources {
      cores  = var.node.cores
      memory = var.node.memory
    }
    boot_disk {
      type = "network-ssd"
      size = 64
    }
    network_interface {
      subnet_ids         = [each.value.id]
      security_group_ids = [yandex_vpc_security_group.kubernetes.id, yandex_vpc_security_group.gateway.id]
      nat                = false
    }
    container_runtime {
      type = "containerd"
    }
  }
  scale_policy {
    fixed_scale {
      size = var.node.count
    }
  }
  allocation_policy {
    location {
      zone = each.key
    }
  }
}

resource "yandex_mdb_postgresql_cluster" "positions" {
  count              = var.pg.shards
  name               = "positions-${var.env}-${count.index}"
  environment        = var.env == "prod" ? "PRODUCTION" : "PRESTABLE"
  network_id         = yandex_vpc_network.main.id
  security_group_ids = [yandex_vpc_security_group.postgres.id]

  config {
    version = "16"
    resources {
      resource_preset_id = var.pg.preset
      disk_type_id       = "network-ssd"
      disk_size          = var.pg.disk
    }
  }

  dynamic "host" {
    for_each = yandex_vpc_subnet.zone
    content {
      zone             = host.key
      subnet_id        = host.value.id
      assign_public_ip = false
    }
  }
}

output "shard_ids" {
  value = yandex_mdb_postgresql_cluster.positions[*].id
}
