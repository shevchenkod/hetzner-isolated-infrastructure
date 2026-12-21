variable "hcloud_token" {
  description = "API token of a dedicated cloud project (read and write). Pass it with TF_VAR_hcloud_token, never commit it."
  type        = string
  sensitive   = true
}

variable "name_prefix" {
  description = "Prefix for every resource name."
  type        = string
  default     = "demo"
}

variable "location" {
  description = "Location for all servers, for example fsn1, nbg1, hel1."
  type        = string
  default     = "fsn1"
}

variable "network_zone" {
  description = "Network zone that matches the location (eu-central for fsn1 and nbg1)."
  type        = string
  default     = "eu-central"
}

variable "firewall_server_type" {
  description = "Server type of the firewall VM. Two vCPU and 4 GB RAM is enough for a single-purpose edge."
  type        = string
  default     = "cx23"
}

variable "app_server_type" {
  description = "Default server type of the application servers."
  type        = string
  default     = "cx23"
}

variable "app_image" {
  description = "Image of the application servers."
  type        = string
  default     = "ubuntu-24.04"
}

variable "admin_ssh_public_key" {
  description = "Public key that is injected into every server (key-only SSH)."
  type        = string
}

variable "admin_cidrs" {
  description = "Admin source addresses that may reach SSH and WireGuard on the firewall. Use /32 entries."
  type        = list(string)
  default     = ["198.51.100.10/32"]
}

variable "cdn_cidrs" {
  description = "Published address ranges of the CDN. Only these may reach the HTTPS ports. Replace the placeholder with the current list from the CDN vendor and refresh it regularly."
  type        = list(string)
  default     = ["192.0.2.0/24"]
}

variable "https_ports" {
  description = "TCP ports the firewall publishes for the CDN. One port per segment, because the firewall has a single public address."
  type        = list(number)
  default     = [443, 8443]
}

variable "wireguard_port" {
  description = "UDP port of the admin VPN on the firewall. Set to 0 to disable the rule."
  type        = number
  default     = 51820
}

variable "allow_admin_ssh_on_wan" {
  description = "Open TCP 22 on the firewall public address for admin_cidrs. Needed only while bootstrapping, before the VPN exists. Switch it off afterwards."
  type        = bool
  default     = true
}

variable "segments" {
  description = "One entry per isolated segment. Each segment is its own cloud network, because traffic inside one network never passes the firewall."
  type = map(object({
    network_cidr = string
    subnet_cidr  = string
    firewall_ip  = string
  }))
  default = {
    prod = {
      network_cidr = "10.10.0.0/16"
      subnet_cidr  = "10.10.1.0/24"
      firewall_ip  = "10.10.1.10"
    }
    stage = {
      network_cidr = "10.20.0.0/16"
      subnet_cidr  = "10.20.1.0/24"
      firewall_ip  = "10.20.1.10"
    }
  }
}

variable "app_servers" {
  description = "Application servers. They get no public IPv4 and no public IPv6."
  type = map(object({
    segment     = string
    private_ip  = string
    server_type = optional(string)
  }))
  default = {
    app-prod = {
      segment    = "prod"
      private_ip = "10.10.1.20"
    }
    app-stage = {
      segment    = "stage"
      private_ip = "10.20.1.20"
    }
  }

  validation {
    condition     = alltrue([for s in values(var.app_servers) : contains(keys(var.segments), s.segment)])
    error_message = "Every app server must reference a segment defined in var.segments."
  }
}

variable "protect_from_deletion" {
  description = "Enable delete and rebuild protection on servers, and delete protection on networks and the firewall public address."
  type        = bool
  default     = false
}

variable "ssh_identity_file" {
  description = "Path of the private key on the admin machine. Used only in the generated ssh config output."
  type        = string
  default     = "~/.ssh/id_ed25519_hetzner"
}
