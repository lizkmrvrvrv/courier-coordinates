env   = "dev"
zones = ["ru-central1-a"]
cidr  = "10.40.0.0/16"
node  = { cores = 4, memory = 8, count = 1 }
pg    = { shards = 1, preset = "b2.medium", disk = 10 }
