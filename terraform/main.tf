locals {
  fw_name = "${var.name_prefix}-fw"

  # Firewall rules on the public interface of the firewall VM.
  # Everything not listed here is dropped before it reaches the VM.
  https_rules = [for p in var.https_ports : {
    port        = tostring(p)
    description = "HTTPS from the CDN on ${p}"
  }]
}

resource "hcloud_ssh_key" "admin" {
  name       = "${var.name_prefix}-admin"
  public_key = var.admin_ssh_public_key
}

# One cloud network per segment. Servers in the same network talk to each
# other directly and bypass the firewall, so prod and stage must not share one.
resource "hcloud_network" "segment" {
  for_each          = var.segments
  name              = "${var.name_prefix}-${each.key}-net"
  ip_range          = each.value.network_cidr
  delete_protection = var.protect_from_deletion
}

resource "hcloud_network_subnet" "segment" {
  for_each     = var.segments
  network_id   = hcloud_network.segment[each.key].id
  type         = "cloud"
  network_zone = var.network_zone
  ip_range     = each.value.subnet_cidr
}

# Cloud firewall for the public NIC of the firewall VM. Application servers
# have no public NIC, so they need no cloud firewall.
resource "hcloud_firewall" "edge" {
  name = "${local.fw_name}-wan"

  dynamic "rule" {
    for_each = local.https_rules
    content {
      description = rule.value.description
      direction   = "in"
      protocol    = "tcp"
      port        = rule.value.port
      source_ips  = var.cdn_cidrs
    }
  }

  dynamic "rule" {
    for_each = var.wireguard_port > 0 ? [var.wireguard_port] : []
    content {
      description = "Admin VPN"
      direction   = "in"
      protocol    = "udp"
      port        = tostring(rule.value)
      source_ips  = var.admin_cidrs
    }
  }

  dynamic "rule" {
    for_each = var.allow_admin_ssh_on_wan ? [1] : []
    content {
      description = "Bootstrap SSH, remove after the VPN works"
      direction   = "in"
      protocol    = "tcp"
      port        = "22"
      source_ips  = var.admin_cidrs
    }
  }
}

# Keep the public address of the firewall when the VM is rebuilt.
# auto_delete = false only keeps the address when the server is deleted;
# protection against deleting the address itself is delete_protection.
resource "hcloud_primary_ip" "firewall" {
  name              = "${local.fw_name}-ipv4"
  type              = "ipv4"
  location          = var.location
  auto_delete       = false
  delete_protection = var.protect_from_deletion
}

# The firewall VM. It is created from a stock image; OPNsense is installed
# afterwards from the provider ISO library (see docs/runbook.md), which is why
# image and user_data are ignored after the first apply.
resource "hcloud_server" "firewall" {
  name        = local.fw_name
  server_type = var.firewall_server_type
  image       = "ubuntu-24.04"
  location    = var.location
  ssh_keys    = [hcloud_ssh_key.admin.id]

  firewall_ids       = [hcloud_firewall.edge.id]
  delete_protection  = var.protect_from_deletion
  rebuild_protection = var.protect_from_deletion

  public_net {
    ipv4_enabled = true
    ipv4         = hcloud_primary_ip.firewall.id
    ipv6_enabled = false
  }

  dynamic "network" {
    for_each = var.segments
    content {
      network_id = hcloud_network.segment[network.key].id
      ip         = network.value.firewall_ip
    }
  }

  labels = {
    role = "firewall"
  }

  depends_on = [hcloud_network_subnet.segment]

  lifecycle {
    ignore_changes = [image, user_data, ssh_keys, iso]
  }
}

# Default route of every segment: everything that leaves the network goes to
# the firewall, which does the outbound NAT.
resource "hcloud_network_route" "default_via_firewall" {
  for_each    = var.segments
  network_id  = hcloud_network.segment[each.key].id
  destination = "0.0.0.0/0"
  gateway     = each.value.firewall_ip

  depends_on = [hcloud_server.firewall]
}

# Application servers: no public IPv4, no public IPv6.
resource "hcloud_server" "app" {
  for_each    = var.app_servers
  name        = "${var.name_prefix}-${each.key}"
  server_type = coalesce(each.value.server_type, var.app_server_type)
  image       = var.app_image
  location    = var.location
  ssh_keys    = [hcloud_ssh_key.admin.id]

  delete_protection  = var.protect_from_deletion
  rebuild_protection = var.protect_from_deletion

  public_net {
    ipv4_enabled = false
    ipv6_enabled = false
  }

  network {
    network_id = hcloud_network.segment[each.value.segment].id
    ip         = each.value.private_ip
  }

  user_data = templatefile("${path.module}/cloud-init/app.yaml", {
    admin_user    = "admin"
    admin_ssh_key = var.admin_ssh_public_key
    firewall_ip   = var.segments[each.value.segment].firewall_ip
  })

  labels = {
    role    = "app"
    segment = each.value.segment
  }

  depends_on = [hcloud_network_subnet.segment, hcloud_network_route.default_via_firewall]

  lifecycle {
    ignore_changes = [user_data, ssh_keys]
  }
}
