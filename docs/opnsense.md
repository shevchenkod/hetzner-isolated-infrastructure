# Firewall VM (OPNsense)

The firewall VM is installed from the provider ISO library. Terraform creates the VM from a stock image; you then attach the ISO in the cloud console (or with the provider CLI), boot from it, and install to the VM disk. Detach the ISO only after the installer has finished and the VM has rebooted from disk. Detaching earlier leaves the live system without its root file system.

Size: start with 2 vCPU and 4 GB RAM for NAT, a handful of port forwards, a VPN and intrusion prevention, and add a few GB of swap. Then measure memory use and packet loss under peak traffic and resize if needed.

## Interfaces

| Interface | Network | Address | Role |
|---|---|---|---|
| WAN (vtnet0) | public | DHCP from the provider, one IPv4 | Port forwards from the CDN, VPN |
| LAN (vtnet1) | prod network | 10.10.1.10 | Gateway of the prod segment |
| OPT1 (vtnet2) | stage network | 10.20.1.10 | Gateway of the stage segment |

Check the NIC order in the console before assigning; it follows the attachment order, not the names in Terraform.

The provider hands out `/32` addresses on every interface, including the private ones. Consequences:

- The aliases `LAN net` and `OPT1 net` contain only the firewall itself. Create explicit aliases `NET_PROD` (10.10.0.0/16) and `NET_STAGE` (10.20.0.0/16) and use them in all rules.
- The DNS resolver access list must contain those aliases too, otherwise servers see DNS timeouts.
- The provider's private networks use MTU 1450, while the firewall's private interfaces may come up with 1500 (Linux servers get 1450 from DHCP, the firewall does not). Small requests work and large TCP transfers stall. Set MSS clamping on the private interfaces (for example 1450, which the firewall turns into an MSS of 1410), or set the interface MTU to 1450.

## Outbound NAT

Automatic outbound NAT works on the interface network, which is a `/32` here, so the servers get no internet. Switch outbound NAT to hybrid mode and add one rule per segment: interface WAN, source `NET_PROD` (and `NET_STAGE`), translation to the WAN address.

## Inbound HTTPS

Two options for publishing the application:

- Port forward (used here). WAN 443 goes to the prod web server on its private address and port 443, WAN 8443 goes to the stage web server. The source of both forwards is an alias containing the CDN ranges, loaded from the vendor URL list with a daily refresh. The web server terminates TLS itself, which keeps the origin certificate and client certificate check on the server.
- Reverse proxy (HAProxy or Caddy plugin). Useful when one hostname routes to several backends, or when you want to terminate TLS on the firewall. Keep the CDN-only source restriction and pass the client certificate check on to the proxy.

With plain port forwards, two applications on one public address need two ports; a reverse proxy on the firewall can route by hostname on a single port instead. Here the second port is used, so the CDN must support the second port for origin connections (for Cloudflare, 8443 is one of the HTTPS ports) and a rule on the CDN side maps the stage hostname to it.

## Firewall rules

Rules are evaluated per interface; first match wins for quick rules.

Port forwards (destination NAT) are applied before the filter. A WAN rule therefore sees the translated destination, the internal address and port, not the public address and the public port. A rule that says "destination WAN address, port 8443" never matches a forwarded packet. Either let the port forward create its associated filter rule (option "Filter rule association: Add associated filter rule"), which uses the correct translated values, or write the rules by hand as in the table below.

| Interface | Order | Action | Source | Destination | Port | Note |
|---|---|---|---|---|---|---|
| WAN | 1 | pass | CDN alias | 10.10.1.20 (prod web server) | 443 | Translated target of the WAN 443 forward |
| WAN | 2 | pass | CDN alias | 10.20.1.20 (stage web server) | 443 | Translated target of the WAN 8443 forward; the port is 443 after translation |
| WAN | 3 | pass | admin alias | WAN address | 51820/udp | VPN, traffic to the firewall itself, no translation |
| WAN | 4 | pass | admin alias | WAN address | 22 | Bootstrap only, remove later |
| WAN | last | block (drop) | any | any | any | No reject, no ICMP echo |
| LAN | 1 | pass | NET_PROD | LAN address | 53 (tcp/udp), 123 (udp) | DNS and NTP from the firewall |
| LAN | 2 | block | NET_PROD | This Firewall | any | Everything else to the firewall itself: SSH, GUI, VPN, other listeners |
| LAN | 3 | block | NET_PROD | NET_STAGE | any | Segment isolation |
| LAN | 4 | block | NET_PROD | geo alias | any | Optional egress country block |
| LAN | 5 | pass | NET_PROD | any | any | Outbound through NAT |
| OPT1 | 1-5 | same as LAN | NET_STAGE | NET_PROD | | Mirror of the LAN rules, with the segments swapped |
| VPN | 1 | pass | VPN clients | firewall, app networks | 22 | Admin access |

The order matters. A general outbound pass has "any" as destination, and "any" includes the firewall itself, so without rule 2 an application server could reach the firewall SSH and GUI ports even though DNS and NTP were the only intended exceptions. Rule 2 must come after the DNS/NTP pass and before the general pass, on both private interfaces. The destination "This Firewall" is a built-in alias covering every address of the firewall.

The automatic anti-lockout rule on LAN is evaluated before these rules and can permit GUI and SSH access from that segment. Disable it (Firewall, Settings, Admin Access) only after a second admin path exists and has been tested, for example the VPN rule above. Afterwards test from an application server that SSH and GUI on the firewall are refused while DNS and NTP still work.

The cloud firewall in front of the VM already restricts the public side. The VM rules are the second layer, so a mistake in one does not open the whole setup.

## Hardening

- Management GUI and SSH listen only on the private interfaces and the VPN interface, never on WAN. Disable the anti-lockout rule only after a second admin path exists (see the rule table above); until then the segment-to-firewall block does not take effect for the ports that rule permits.
- Admin account with TOTP. Disable root login by password; use key-only SSH on the firewall.
- Neutral hostname and reverse DNS, so a banner or PTR record does not advertise the product.
- Intrusion prevention in inline mode on WAN with a regularly updated open ruleset. Add a pass and bypass entry for admin addresses, otherwise the rule set may block your own SSH after a few quick connections.
- Unbound for resolving, listening on the private interfaces only, with DNSSEC validation.
- Block, do not reject, on WAN.
- Updates: apply minor updates with the firmware tool and expect a reboot for base system updates.

## SSH jump host

The firewall is the jump host. Keep its SSH configuration minimal: key-only, one admin user, `AllowTcpForwarding` enabled for the jump (needed by `ProxyJump`), no agent forwarding. Details of the client side are in [ssh-access.md](ssh-access.md).

## Config backup

Take an encrypted configuration backup after every change, and keep it off the VM. A simple approach: a nightly job exports the config, encrypts it with the built-in backup encryption (restorable from the GUI), and pushes it to a private repository with a write-only deploy key. Push only when the checksum changed. Test the loop by decrypting the file and comparing it with the live config. Also take a provider snapshot before major changes; it covers a bad update, the config backup covers a lost VM.

## Monitoring

Enable a service monitor for the resolver, the VPN and the IPS, with alert mail through your own mail relay. The default memory alert at 75 percent fires constantly with the IPS enabled on 4 GB; raise it to 90 percent. NetFlow to a local collector fills the insight graphs only after a target is configured.
