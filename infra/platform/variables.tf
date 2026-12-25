variable "kubeconfig_path" {
  description = "Path to the kubeconfig of the selected environment."
  type        = string
}

variable "kubeconfig_context" {
  description = "Context of the selected environment in kubeconfig."
  type        = string
}

variable "monitoring_values_file" {
  description = "Monitoring values file relative to this directory."
  type        = string
}

variable "env" {
  type = string
}

variable "gateway_ip" {
  type = string
}
