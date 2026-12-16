variable "prefix" {
  type    = string
  default = "aksupg"
}

variable "location" {
  type    = string
  default = "westeurope"
}

variable "kubernetes_version" {
  description = "Minor version (e.g. \"1.33\"). With an auto-upgrade channel, AKS manages the patch."
  type        = string
  default     = null
}

variable "automatic_upgrade_channel" {
  description = "patch | stable | rapid | none. Use none for the staged control-plane-only script."
  type        = string
  default     = "stable"
  validation {
    condition     = contains(["patch", "stable", "rapid", "none"], var.automatic_upgrade_channel)
    error_message = "Use patch, stable, rapid or none (node-image is legacy; use node_os_upgrade_channel)."
  }
}

variable "node_os_upgrade_channel" {
  description = "NodeImage | SecurityPatch | Unmanaged | None"
  type        = string
  default     = "NodeImage"
  validation {
    condition     = contains(["NodeImage", "SecurityPatch", "Unmanaged", "None"], var.node_os_upgrade_channel)
    error_message = "Use NodeImage, SecurityPatch, Unmanaged or None."
  }
}

variable "utc_offset" {
  description = "Maintenance windows are evaluated in this offset, e.g. +01:00 for CET."
  type        = string
  default     = "+01:00"
}

variable "change_freeze" {
  description = "Periods where AKS must not run planned maintenance (e.g. year-end freeze, Black Friday)."
  type = list(object({
    start = string # RFC3339
    end   = string
  }))
  default = [
    { start = "2026-12-18T00:00:00Z", end = "2027-01-04T00:00:00Z" },
  ]
}

variable "system_vm_size" {
  type    = string
  default = "Standard_D4ds_v5"
}

variable "user_vm_size" {
  type    = string
  default = "Standard_D4ds_v5"
}
