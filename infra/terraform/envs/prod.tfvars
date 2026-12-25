env            = "prod"
zones          = ["ru-central1-a", "ru-central1-d", "ru-central1-e"]
cidr           = "10.41.0.0/16"
node           = { cores = 16, memory = 32, count = 3 }
pg             = { shards = 12, preset = "s3-c16-m64", disk = 8192 }
dr_egress_cidr = "10.42.0.0/24"
