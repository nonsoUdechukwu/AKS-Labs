variable "subscription_id" {
  type = string
}
variable "location" {
  type    = string
  default = "westeurope"
}
variable "resource_group_name" {
  type = string
}
variable "cluster_name" {
  type = string
}
variable "vault_name" {
  type = string
}
variable "zone_name" {
  type = string
}
variable "certificate_operator_object_id" {
  type        = string
  description = "Entra object ID of the person or identity that will create the lab certificate."
}
variable "node_vm_size" {
  type    = string
  default = "Standard_D4s_v5"
}
