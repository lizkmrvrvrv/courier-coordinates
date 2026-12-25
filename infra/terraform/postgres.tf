resource "yandex_mdb_postgresql_user" "owner" {
  count             = var.pg.shards
  cluster_id        = yandex_mdb_postgresql_cluster.positions[count.index].id
  name              = "courier_owner"
  generate_password = true
}

resource "yandex_mdb_postgresql_database" "positions" {
  count      = var.pg.shards
  cluster_id = yandex_mdb_postgresql_cluster.positions[count.index].id
  name       = "positions"
  owner      = yandex_mdb_postgresql_user.owner[count.index].name
}

locals {
  roles = var.env == "prod" ? ["ingest", "reader", "dr_repl"] : ["ingest", "reader", "analytics"]
  users = {
    for pair in setproduct(range(var.pg.shards), local.roles) :
    "${pair[0]}-${pair[1]}" => { shard = pair[0], role = pair[1] }
  }
}

resource "yandex_mdb_postgresql_user" "client" {
  for_each          = local.users
  cluster_id        = yandex_mdb_postgresql_cluster.positions[each.value.shard].id
  name              = each.value.role
  generate_password = true
  grants            = each.value.role == "dr_repl" ? ["mdb_replication"] : []

  permission {
    database_name = yandex_mdb_postgresql_database.positions[each.value.shard].name
  }
}

# Порядок списка определяет соответствие шардов. Пароли в values не попадают.
output "dr_values" {
  value = var.env == "prod" ? {
    publishers = [for pg in yandex_mdb_postgresql_cluster.positions : "c-${pg.id}.rw.mdb.yandexcloud.net"]
  } : null
}
