variable "env" {
  type = string
}
variable "zones" {
  type = list(string)
}
variable "cidr" {
  type = string
}
variable "cluster_sa" {
  type = string
}
variable "node_sa" {
  type = string
}
variable "node" {
  type = object({ cores = number, memory = number, count = number })
}
variable "pg" {
  type = object({ shards = number, preset = string, disk = number })
}
variable "dr_egress_cidr" {
  description = "Private source addresses of the DR subscribers over Cloud Interconnect."
  type        = string
  default     = null
}
