# Hetzner Isolated Infrastructure

Private application hosting behind a single hardened OPNsense gateway: one public IPv4, no public IPs on the application servers.

![CI](https://img.shields.io/github/actions/workflow/status/shevchenkod/hetzner-isolated-infrastructure/ci.yml?branch=main&style=for-the-badge&logo=githubactions&logoColor=white&label=CI)
![License: MIT](https://img.shields.io/badge/License-MIT-yellow?style=for-the-badge)

A reference design and a runnable Terraform template for running production applications on a budget cloud without a single public IP address on the application servers. One firewall VM is the only machine that faces the internet. Everything else lives in private networks, is administered through the firewall as a jump host, and reaches the internet only through NAT on the firewall. Hetzner Cloud is the example provider, OPNsense the firewall and Cloudflare the CDN; the pattern applies to any provider with private networks and custom routes.

This repository is a generic, sanitized version of a design that runs in production: placeholder addresses, example domains, no secrets.

---

## Field results

The production deployment this template was derived from (prod and stage behind one OPNsense VM, December 2026):

| Check | Result |
|---|---|
| Intrusion prevention | Suricata inline on the public interface, 21 rule sets, about 41,000 drop rules, updated nightly; a safety script reverts the update if the firewall stops passing traffic |
| Geo filtering | One alias blocks selected countries both inbound on the public interface and outbound from the application networks |
| DNS | Resolver listens on the private interfaces only; DNSSEC validation confirmed (a test domain with broken signatures returns SERVFAIL) |
| Segment isolation | Per-segment rules: DNS and NTP to the firewall allowed, everything else to the firewall and to the other segment blocked, then out to the internet |
| Path MTU | The provider's private networks use MTU 1450, the firewall's private interfaces came up with 1500, and large downloads from application servers stalled. Fixed with MSS clamping on the private interfaces; downloads and the production site verified afterwards |
| Releases | Stage and prod run the same image: prod accepts only an image ID recorded by a successful stage deploy |

## The problem

A typical small deployment puts every server on the public internet. Each one then needs its own firewall rules, its own SSH exposure and its own patching race against scanners. Managed alternatives (load balancer, NAT gateway, bastion service) add up quickly on a small budget.

This design keeps the cost of a few small VMs and gets a much smaller attack surface:

- one public IPv4 address in the whole project
- no SSH or admin interface reachable from the internet once bootstrap is finished (during bootstrap, SSH on the firewall is open to allowlisted addresses only)
- origin servers that answer only the CDN
- prod and stage separated by a real firewall, not by convention

## Architecture

```mermaid
graph TB
    visitor["Visitor"]
    cdn["CDN edge<br/>TLS, WAF,<br/>rate limits"]
    admin["Admin<br/>VPN, allowlisted"]

    subgraph project["Cloud project"]
        fw["Firewall VM<br/>1 public IPv4<br/>NAT, VPN, IPS"]
        subgraph prodnet["Network prod"]
            prod["app-prod<br/>no public IP"]
        end
        subgraph stagenet["Network stage"]
            stage["app-stage<br/>no public IP"]
        end
    end

    net["Internet<br/>updates, APIs"]
    box["Storage box<br/>restic repository"]

    visitor -->|HTTPS| cdn
    cdn -->|"443 and 8443,<br/>CDN ranges only"| fw
    admin -->|"WireGuard"| fw
    fw -->|"client cert<br/>required"| prod
    fw -->|"client cert<br/>required"| stage
    prod -->|"default route"| fw
    stage -->|"default route"| fw
    fw -->|"NAT egress"| net
    prod -.->|"restic, SFTP"| box
    stage -.->|"restic, SFTP"| box

    classDef edge fill:#d73a49,stroke:#86181d,color:#ffffff
    classDef internal fill:#2da44e,stroke:#116329,color:#ffffff
    classDef external fill:#6e7781,stroke:#32383f,color:#ffffff
    class fw edge
    class prod,stage internal
    class visitor,cdn,admin,net,box external
    style project fill:#f6f8fa,stroke:#8c959f
    style prodnet fill:#ffffff,stroke:#2da44e
    style stagenet fill:#ffffff,stroke:#2da44e
```

Red is the only host facing the internet, green hosts have no public interface, grey is outside the project. The firewall VM has three network interfaces: one public, one in each private network, and it is the gateway of both segments. The cloud firewall in front of its public interface and the firewall VM rules are two independent layers.

> **Single point of failure.** The firewall VM is the only way in and the only way out. If it is down, the sites are down and the application servers lose outbound access. Read [Known trade-offs](#known-trade-offs) and plan the recovery drill before you rely on this setup.

## What is automated and what is manual

| Area | Terraform | Manual | Evidence in this repository |
|---|---|---|---|
| Networks, subnets, default routes | yes | none | `validate`, offline `plan` |
| Cloud firewall on the public NIC | yes | CDN ranges kept current | `validate`, offline `plan` |
| Firewall VM and its public IPv4 | yes | OPNsense install from ISO, rules, NAT, VPN | [docs/opnsense.md](docs/opnsense.md) |
| Application servers without public IPs | yes (cloud-init hardening) | default route and DNS check, app install | [docs/runbook.md](docs/runbook.md) |
| Origin lock to the CDN | no | CA, nginx, CDN setting | [docs/cdn-origin-lock.md](docs/cdn-origin-lock.md) |
| Backups | no | restic, timer, restore drill | [docs/backups.md](docs/backups.md) |

## Traffic flows

Inbound HTTPS. A visitor reaches the CDN. The CDN connects to the single public address on port 443 (prod) or 8443 (stage). The cloud firewall accepts these ports only from the published CDN ranges. The firewall VM forwards the connection to the web server on the private address, which refuses unknown server names and answers HTTP 400 to any request without the CDN client certificate (see [docs/cdn-origin-lock.md](docs/cdn-origin-lock.md)).

Admin SSH. The admin connects to the firewall over WireGuard, or over SSH from an allowlisted address during bootstrap, and continues to the application server with `ProxyJump`. Application servers have no route from the internet at all. See [docs/ssh-access.md](docs/ssh-access.md).

Outbound. Application servers send everything that leaves the network to the cloud network gateway, a network route hands it to the firewall VM, and outbound NAT rewrites it to the public address. Package updates, container registries and third-party APIs work as usual; the servers are simply not reachable from outside.

Backups. A systemd timer on each server runs restic over SFTP to an off-site storage box through the same NAT path. See [docs/backups.md](docs/backups.md).

Monitoring. The monitoring agent connects out through the firewall (active checks), so no inbound monitoring port is needed on the application servers.

## Security properties

- Once bootstrap SSH is closed, a scan of the project address space finds one host, and that host answers only the CDN on two TCP ports and the admin VPN from allowlisted addresses.
- Application servers cannot be reached directly even if their local firewall is misconfigured, because they have no public interface.
- A compromised application server cannot be used for inbound pivoting from the internet, and its outbound traffic can be filtered and logged on the firewall.
- Prod and stage are separate cloud networks. Traffic between them passes the firewall, where a rule blocks it.
- Origin requests without the CDN client certificate are rejected, so bypassing the CDN with a forged Host header does not work.
- The firewall management interface listens only on private and VPN interfaces, never on the public one.
- Backups are encrypted client-side before they leave the server.

## Cost note

The running cost is the price of three of the smallest shared-vCPU instances (one firewall, one prod, one stage) plus a flat-rate storage box. There is no managed load balancer, no managed NAT gateway and no per-address fee for application servers. Check the provider price list for current numbers; the design scales by adding small servers to the existing segments.

## Repository layout

| Path | Content |
|---|---|
| `.github/workflows/ci.yml` | Format, validate, markdown lint and secret scan |
| `terraform/` | Networks, routes, cloud firewall, firewall VM, application servers |
| `docs/opnsense.md` | Interfaces, NAT, port forwards, rules, hardening |
| `docs/ssh-access.md` | Jump host configuration |
| `docs/backups.md` | restic to an off-site box, timer, restore test |
| `docs/cdn-origin-lock.md` | Accepting HTTPS only from the CDN |
| `docs/runbook.md` | Provisioning, new servers, patching, reboot checks |

## Tested versions and evidence

| Component | Version | What was exercised |
|---|---|---|
| Terraform | 1.17.2 (minimum 1.9, needed for cross-variable validation) | `fmt -check`, `validate` and an offline `plan` |
| hcloud provider | 1.72.0 (pinned in the lock file, constraint `>= 1.49`) | `validate` and `plan`; arguments checked against the provider documentation |
| OPNsense | 26.7 | The firewall configuration in the docs describes the production design on this release; it is not applied by this repository |
| Application image | Ubuntu 24.04 | Default in `variables.tf` |
| restic | 0.17.0 or newer | Required by `--stdin-from-command`; Ubuntu 24.04 packages 0.16.4, so install an upstream release |

Output of a run with the default variables and a dummy token (nothing was applied):

```text
$ terraform validate
Success! The configuration is valid.

$ terraform plan
  # hcloud_firewall.edge, hcloud_primary_ip.firewall, hcloud_ssh_key.admin
  # hcloud_network.segment["prod"], hcloud_network.segment["stage"]
  # hcloud_network_subnet.segment["prod"], hcloud_network_subnet.segment["stage"]
  # hcloud_network_route.default_via_firewall["prod"], ["stage"]
  # hcloud_server.firewall, hcloud_server.app["app-prod"], hcloud_server.app["app-stage"]
Plan: 12 to add, 0 to change, 0 to destroy.
```

The repository has not been applied against a live project in exactly this generic form. Run `terraform plan` first and read it.

## Terraform state

The state file contains resource attributes and can contain secrets, so treat it like a credential.

- Never commit `*.tfstate`, `*.tfvars` or the API token. `.gitignore` covers state and variable files, and CI runs a secret scan.
- For anything beyond an experiment, use a remote backend with encryption at rest and state locking (an S3-compatible bucket with a lock table or lock file, or a managed Terraform service), with access limited to the people who apply.
- Enable versioning on the state bucket so a corrupted or deleted state can be restored.
- Keep the API token in the environment (`TF_VAR_hcloud_token`) or a secret manager, scoped to one project, and rotate it after anyone with access leaves.
- If the state is lost, the servers still exist. Recover with `terraform import` for each resource, or recreate the project and restore from the off-site backups.

## Build order

1. Create a dedicated cloud project and an API token. A project per product keeps the blast radius and the billing separate.
2. Enter the Terraform directory with `cd terraform`. Copy `terraform.tfvars.example` to `terraform.tfvars` and set your admin address, public key and the CDN ranges. Export the token as `TF_VAR_hcloud_token`.
3. Run `terraform init`, `terraform plan`, `terraform apply` from that directory. This creates the networks, the firewall VM with its public address, and the application servers without public addresses. The outputs `ssh_config_bootstrap` and `ssh_config_vpn` print ready `~/.ssh/config` entries for the two phases.
4. Install the firewall software on the firewall VM from the provider ISO library and configure interfaces, NAT and rules as in [docs/opnsense.md](docs/opnsense.md).
5. Fix the default route and DNS on the application servers and prove outbound access before doing anything else ([docs/runbook.md](docs/runbook.md)).
6. Set up the admin VPN, then remove the bootstrap SSH rule (`allow_admin_ssh_on_wan = false` and `terraform apply`).
7. Deploy the application behind the web server, add the CDN origin lock ([docs/cdn-origin-lock.md](docs/cdn-origin-lock.md)) and point the CDN records at the firewall address.
8. Install restic 0.17 or newer and the monitoring agent, run a restore test ([docs/backups.md](docs/backups.md)).

## Verification checklist

- [ ] `terraform state show 'hcloud_server.app["app-prod"]'` shows no `ipv4_address` and no `ipv6_address` (repeat for every app server)
- [ ] From an application server, an IP echo service (for example `curl https://ifconfig.example.org`) shows the firewall public address
- [ ] From an unlisted address, connections to the firewall on 443, 8443, 22 and 80 time out (no reset, no banner)
- [ ] From the CDN, the site answers 200 on prod and stage hostnames
- [ ] Against the private origin address, a request without the CDN client certificate gets HTTP 400 (certificate rejection), and an unknown server name gets a refused handshake (no HTTP status); see the test in [docs/cdn-origin-lock.md](docs/cdn-origin-lock.md)
- [ ] From the prod server, the stage server is unreachable, and the other way round
- [ ] SSH to an application server works only through the firewall
- [ ] The firewall GUI is not reachable on the public address
- [ ] A restic snapshot exists, and a restore into a scratch directory on a fresh VM produces a working copy
- [ ] The monitoring server sees every agent
- [ ] After a reboot of the firewall VM, all of the above still hold (see the runbook)

## Known trade-offs

The firewall is a single point of failure. If it is down, the sites are down and the application servers lose outbound access. The usual mitigations, from cheap to costly:

- Take a provider snapshot after every configuration change and keep the encrypted config backup off the VM. Measure your own rebuild time with a drill (ISO install plus config restore) and write it down.
- Keep delete and rebuild protection on the firewall VM and its public address, and keep the address as a separate resource so it survives a rebuild.
- Serve a static maintenance or status page from the CDN so users see something useful during an outage.
- For a real high-availability setup, run two firewall VMs with a floating address or a managed load balancer in front. That roughly doubles the edge cost and adds state synchronisation; this template does not include it.

Other points to know:

- The firewall CPU and RAM size the whole setup. Intrusion prevention is the biggest consumer. Start with 4 GB and measure memory use and packet loss under peak traffic.
- Every private-only server depends on the firewall for DNS and updates. Keep a documented way to reach a server through the provider console.
- Terraform does not manage the firewall software configuration. Export the config and keep it in an encrypted backup.
- The CDN ranges change occasionally. Refresh the cloud firewall source list and the firewall alias on a schedule.
- This is a template, not a certified product. Read the provider documentation for the arguments you use, and review the rules before exposing a real workload.

## License

MIT, see [LICENSE](LICENSE).
