# Runbook

## Provisioning order

The order matters, because private-only servers depend on the firewall for internet access.

1. `terraform apply`. It creates the networks, the firewall VM with its public IPv4, the network routes and the application servers.
2. Install the firewall software on the firewall VM (ISO from the provider library, console install, detach the ISO only after the first boot from disk). Assign WAN, LAN, OPT1, then configure NAT, rules and DNS as in [opnsense.md](opnsense.md).
3. Create the first admin path: SSH from an allowlisted address, key only. Add the WireGuard VPN and test it.
4. Configure the application servers' network (below) and prove outbound access.
5. Install the application, the web server with the origin lock, the backup timer and the monitoring agent.
6. Point the CDN records at the firewall address (proxied), run the verification checklist from the README.
7. Set `allow_admin_ssh_on_wan = false`, apply, and confirm SSH from the internet is closed.

## Application server network

Terraform assigns the private address and creates the route `0.0.0.0/0` via the firewall in the cloud network. The server itself needs a default route to the cloud network gateway (first address of the network, for example 10.10.0.1) and a DNS resolver. On the images this design was built on, both had to be set explicitly, and cloud-init already points DNS at the firewall.

```bash
ip route                      # expect: default via 10.10.0.1
resolvectl status             # expect: DNS server 10.10.1.10
curl -s https://ifconfig.example.org   # expect: the firewall public address
```

If the default route is missing, add it with a netplan file and use `netplan try`, which rolls back by itself if you lose the connection:

```yaml
# /etc/netplan/60-default-route.yaml
network:
  version: 2
  ethernets:
    enp7s0:
      routes:
        - to: default
          via: 10.10.0.1
```

Prove egress (DNS, package mirror, container registry, any third-party API the app needs, SMTP submission if used) before you rely on it. Unassigning a public address later is not needed in this design, because the servers are created without one. If you migrate an existing server with a public address, create the route and NAT first, test egress, then power off, unassign the primary IPv4 and power on.

## Adding a new application server

1. Add an entry to `app_servers` in `terraform.tfvars` with a free private address in an existing segment. A value in `terraform.tfvars` replaces the default map completely, so always write the full map, existing servers included:

   ```hcl
   app_servers = {
     app-prod  = { segment = "prod", private_ip = "10.10.1.20" }
     app-stage = { segment = "stage", private_ip = "10.20.1.20" }
     app-worker = { segment = "prod", private_ip = "10.10.1.30" } # new
   }
   ```

   Alternatively keep the base map in `locals` and merge extra servers with `merge(local.base_servers, var.extra_app_servers)`.
2. `terraform plan`. It must show exactly one resource to add and nothing to destroy or replace. Any destroy line means the map is incomplete; stop and fix it. Then apply.
3. Add an `~/.ssh/config` entry with `ProxyJump` ([ssh-access.md](ssh-access.md)).
4. Check route, DNS and egress as above. Enable unattended upgrades, install the backup timer and the monitoring agent.
5. If it needs a public HTTPS name, add a port forward and a CDN origin rule. A new port is needed per additional application, because there is one public address.
6. Add it to the monitoring server and run one restic backup and one restore test.

A new segment needs a new entry in `segments`: a separate network, a firewall interface, a LAN-style rule set, and a block rule between segments.

## Patching

- Application servers: unattended security upgrades, plus a monthly manual window for kernel and container updates. Reboot one server at a time and check the application afterwards.
- Firewall VM: take a provider snapshot and an encrypted config export first. Apply minor updates from the firmware tool. Base system updates reboot the VM, so schedule them like a maintenance window; both segments lose outbound access for a few minutes, inbound traffic is down for the same time.
- Terraform provider: pin a version range, run `terraform plan` before upgrading and read the changelog. A plan that shows a server replacement is a stop sign.
- Rotate the CDN range list in `cdn_cidrs` when the vendor publishes a change.

## After a firewall reboot

Work through this list; it takes five minutes and catches the usual surprises.

1. WAN has its address, and the default route exists (`netstat -rn` on the firewall).
2. All three interfaces are up and have the expected addresses and names. A changed NIC order after a rebuild shows up here.
3. Outbound NAT works: from an application server, the echo service shows the firewall address.
4. DNS: `dig example.com` from an application server answers through the firewall resolver.
5. Port forwards: the CDN reaches the prod and stage hostnames (HTTP 200).
6. VPN: the tunnel comes up and SSH through it works.
7. Intrusion prevention is running and the admin addresses are still bypassed.
8. The CDN alias is populated (`pfctl -t <alias> -T show | wc -l`), and GeoIP lists have loaded if used.
9. NetFlow collector and monitoring agents report in.
10. A backup run started after the reboot succeeds, which confirms outbound connections work through the fresh NAT state.

If an application server lost outbound state, restart its long-lived outbound clients, such as the monitoring agent.

## Disaster recovery

- Firewall VM lost: create it again with `terraform apply` (the public address is a separate resource and is kept), install from ISO, restore the encrypted config backup, then run the checks above.
- Application server lost: recreate it with Terraform, restore with restic as in [backups.md](backups.md).
- Project lost or token compromised: recreate the project from this repository and restore from the off-site box, which is outside the provider account.
