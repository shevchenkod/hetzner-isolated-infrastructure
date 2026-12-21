output "firewall_public_ipv4" {
  description = "The only public address of the setup. Point the CDN origin records here."
  value       = hcloud_primary_ip.firewall.ip_address
}

output "firewall_private_ips" {
  description = "Address of the firewall in each segment network (the gateway for that segment)."
  value       = { for k, v in var.segments : k => v.firewall_ip }
}

output "app_private_ips" {
  description = "Private addresses of the application servers."
  value       = { for k, v in var.app_servers : k => v.private_ip }
}

locals {
  # The admin VPN terminates on the firewall; its address in the first segment
  # (alphabetical order) is used as the jump target once WAN SSH is closed.
  vpn_jump_ip = var.segments[sort(keys(var.segments))[0]].firewall_ip
}

output "ssh_config_bootstrap" {
  description = "Use while WAN SSH is open (allow_admin_ssh_on_wan = true). The jump host is the public address of the firewall."
  value       = <<-EOT
    Host ${local.fw_name}
      HostName ${hcloud_primary_ip.firewall.ip_address}
      User admin
      IdentityFile ${var.ssh_identity_file}
      IdentitiesOnly yes

    %{for name, s in var.app_servers~}
    Host ${var.name_prefix}-${name}
      HostName ${s.private_ip}
      User admin
      ProxyJump ${local.fw_name}
      IdentityFile ${var.ssh_identity_file}
      IdentitiesOnly yes

    %{endfor~}
  EOT
}

output "ssh_config_vpn" {
  description = "Use after the admin VPN works and WAN SSH is closed. The jump host is the private address of the firewall, reachable only inside the tunnel."
  value       = <<-EOT
    Host ${local.fw_name}-vpn
      HostName ${local.vpn_jump_ip}
      User admin
      IdentityFile ${var.ssh_identity_file}
      IdentitiesOnly yes

    %{for name, s in var.app_servers~}
    Host ${var.name_prefix}-${name}
      HostName ${s.private_ip}
      User admin
      ProxyJump ${local.fw_name}-vpn
      IdentityFile ${var.ssh_identity_file}
      IdentitiesOnly yes

    %{endfor~}
  EOT
}
