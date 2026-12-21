# SSH access through the firewall

Application servers have no public address. Every administrative session goes through the firewall VM, which is the only host with a reachable SSH port, and only for allowlisted addresses or over the admin VPN.

## Client configuration

`~/.ssh/config` on the admin machine. Terraform prints two ready variants: `ssh_config_bootstrap` (jump host is the public address, valid while WAN SSH is open) and `ssh_config_vpn` (jump host is the private firewall address, valid only inside the VPN tunnel after WAN SSH is closed). The example below is the bootstrap form.

```text
Host edge-fw
    HostName 203.0.113.10
    User admin
    IdentityFile ~/.ssh/id_ed25519_hetzner
    IdentitiesOnly yes
    ServerAliveInterval 30

Host app-prod
    HostName 10.10.1.20
    User admin
    ProxyJump edge-fw
    IdentityFile ~/.ssh/id_ed25519_hetzner
    IdentitiesOnly yes

Host app-stage
    HostName 10.20.1.20
    User admin
    ProxyJump edge-fw
    IdentityFile ~/.ssh/id_ed25519_hetzner
    IdentitiesOnly yes
```

Then `ssh app-prod` works as if the server were local. The same alias works for `scp`, `rsync -e ssh` and tools that call the system `ssh`. One-off form without a config entry:

```bash
ssh -J admin@203.0.113.10 admin@10.10.1.20
```

`ProxyJump` opens a TCP forward through the firewall; the session is end-to-end encrypted between your machine and the application server. The firewall sees only the connection, not the content.

Use a dedicated key for this infrastructure, generated with `ssh-keygen -t ed25519`, protected by a passphrase and kept in an agent or a hardware token. Do not enable agent forwarding on the jump host.

## Server side

- Key-only authentication: `PasswordAuthentication no`, `KbdInteractiveAuthentication no`, `PermitRootLogin no`, `MaxAuthTries 3`. The cloud-init file in `terraform/cloud-init/app.yaml` writes these on first boot.
- A named admin user with sudo instead of direct root login.
- On the firewall, SSH is key-only as well and listens only on the private and VPN interfaces once the bootstrap phase is over.
- Unattended security upgrades enabled on the application servers.

## Allowlisted admin addresses

Two layers restrict who can reach the firewall:

1. The cloud firewall rule created by Terraform for `admin_cidrs` (TCP 22 during bootstrap, UDP 51820 for WireGuard).
2. The firewall VM rule using an alias with the same addresses.

Keep the list short and use `/32` entries. If your address changes often, prefer the WireGuard tunnel: the VPN port only answers packets with a valid key, so it can safely be allowed from a wider source or from anywhere, and SSH rules can then be removed from the public side entirely.

After the VPN works, set `allow_admin_ssh_on_wan = false` and apply. From then on SSH to the firewall is reachable only inside the tunnel, using the firewall private address as `HostName`.

## Locked out

Once `allow_admin_ssh_on_wan = false` has been applied, the cloud firewall has no SSH rule, and the firewall VM has its own independent allowlist. If the VPN is lost, changing `admin_cidrs` alone does not bring SSH back: both layers would have to be opened. Recovery goes through the provider web console, which does not depend on any network path:

After the bootstrap phase the firewall SSH daemon listens only on the private and VPN interfaces, not on the WAN interface. Opening TCP 22 in the cloud firewall and in the VM rules is therefore not enough: nothing is listening on the public address.

1. Open the console of the firewall VM in the provider UI and log in locally. Keep the console login in your password manager.
2. Repair the VPN (service, keys, peer settings) if that is all that is broken, and test it. Often this is the whole fix.
3. If you need SSH from the internet, do all three steps, from your allowlisted address only:
   - In the firewall VM, temporarily add the WAN interface to the SSH listen setting and add a WAN pass rule for TCP 22 from the admin alias.
   - Set `allow_admin_ssh_on_wan = true` and your address in `admin_cidrs`, and run `terraform apply`. The cloud firewall opens TCP 22 for that address.
   - Connect with the bootstrap form of the SSH config.
4. Fix the cause. Then remove the temporary WAN listener and the WAN rule, set `allow_admin_ssh_on_wan = false`, and apply again.

Write this path down and test it once while you are not locked out.

## Host keys

On first connection through the jump host, compare the fingerprint with the one shown in the provider console or in the server output of the first boot. Keep `StrictHostKeyChecking` at its default. After a server rebuild the key changes; remove the old entry with `ssh-keygen -R <address>` deliberately, not by turning checking off.
