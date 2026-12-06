# Defguard as the main VPN, next to NetBird: design

Date: 2026-12-05. Status: approved by the owner on 2026-12-05.

## Intent and why

The owner wants a first-hand comparison of NetBird and Defguard, based on daily use. They have used NetBird here for weeks and know it well; Defguard is new to them. So Defguard becomes the VPN they actually use, for themselves and two friends, while NetBird keeps running as a fallback.

The deployment itself is part of the point: Defguard's segmented architecture (a private control plane, with only an enrollment service and a VPN gateway facing the internet) is one of its main advantages over NetBird, and this setup should demonstrate it.

## Current state

- **Three Always Free VMs in one VCN** (`10.0.0.0/16`, public subnet `10.0.1.0/24`):
  - **main VM** (Ampere A1, arm64, 2 OCPU / 12 GB): every app stack behind one Caddy (`services/edge`) on the shared Docker network `web`.
  - **watchtower** (AMD micro): Gatus and the daily backup check.
  - **small VM**, called `netbird` in Terraform and DNS (AMD micro, amd64, 1 GB RAM, 1/8 OCPU): the `services/netbird` stack: its own Caddy on 80/443, `netbird-server`, the dashboard and a backup container. Containers use about 165 MiB.
- **NetBird today:** a mesh. Each VM is a peer; SSH to all VMs goes only over NetBird. Per-name DNS zones send the private names to the main VM's NetBird IP. Groups `admins`, `users` (two friends), `servers`, `web`; policies `admins → servers` (all) and `users → web` (the main VM, web ports).
- **Caddy's `vpn_only` snippet** answers 403 unless the client is in `100.64.0.0/10` or a private range.
- **Pocket ID** (`auth.<domain>`) signs people in to Outline, Homepage and NetBox. `SIGN_IN_NAME` in `config.env` names it on sign-in buttons.
- **OCI firewalls:** the subnet's security list allows SSH only from the VCN. NSGs: `web`, `wireguard` (UDP 51820, all VMs), `netbird` (STUN), `gatus` (8080 from the main VM only). An OCI Bastion is the break-glass way in.
- **Operations:** `services/deploy.sh` (secrets from 1Password via `.env.tpl`, `STACK_HASH`), nightly restic backups (`pg_dump` per Postgres stack over that stack's network) with a daily restore test on the watchtower (`check.sh`), Gatus, Homepage tiles, a README per stack, CI (fmt, validate, `docker compose config`, shellcheck). The repo is public: tracked files hold no personal values.

## Goals

1. Defguard 2.2 deployed **split by exposure**: core and its Postgres on the main VM (web UI reachable only over a VPN); the edge (enrollment) and the gateway (WireGuard) on the small VM, public.
2. The owner (Mac, iPhone) and the two friends use Defguard day to day, with the same access NetBird gives today:
   - **admins:** SSH to all three VMs, the private sites, the Gatus dashboard.
   - **users (friends):** the private sites on the main VM, nothing else.
3. Sign-in through **Pocket ID** (Defguard's external OpenID provider, a licensed feature). A **local Defguard admin** stays as the break-glass login.
4. A **second factor on every VPN connection:** a Pocket ID sign-in with the person's passkey (the owner's YubiKey on the Mac, Face ID on the iPhone).
5. The private names resolve over Defguard through **split DNS**.
6. Defguard meets the same operational standards as the other stacks: secrets in 1Password, generic tracked files, `deploy.sh`, backups with a restore test, Gatus, a Homepage tile, READMEs, CI green.
7. **NetBird keeps working unchanged** as the fallback.

## Non-goals

- The homelab (a second Defguard location). It's on the backlog.
- Removing NetBird or deleting its files: they stay, so switching back is easy.
- Replacing Pocket ID as the identity provider.
- New VMs, or renaming the small VM's Terraform resources and DNS name.

## Anti-goals

- Losing SSH access at any point. NetBird and the Bastion must keep working throughout.
- Exposing Defguard core (web UI, API or gRPC) to the internet.
- Leaving an unclaimed setup wizard or default credentials reachable.
- Coupling the two VPNs, so that stopping one breaks the other.
- Personal values (domain, IPs, keys) in tracked files.

## Constraints

- **Memory:** Defguard's stated minimum for a full install is 2 GB, mostly for PostgreSQL. The small VM has 1 GB, which is why core can't go there. The edge and the gateway are small Rust binaries.
- **Images:** `ghcr.io/defguard/defguard:2.2.1` (amd64, arm64), `ghcr.io/defguard/defguard-proxy:2.2.1` (amd64, arm64), `ghcr.io/defguard/gateway:2.2.0` (amd64, arm, arm64). Pin exact tags.
- **Defguard 2.x connection model:** core connects *out* to the edge (TCP 50051) and to the gateway (TCP 50066) to adopt and manage them. Traffic is mutual TLS with certificates from Defguard's built-in CA, which the edge and the gateway keep in local certificate directories.
- **Gateway:** host networking with `NET_ADMIN`, a public WireGuard UDP port, NAT for the VPN's traffic (amended after the final review: a rule of the stack's own, not `DEFGUARD_MASQUERADE`; see below), nftables for its firewall (ACL) rules. If it loses core, it tears down WireGuard after `DEFGUARD_CORE_DISCONNECT_GRACE_PERIOD` (default 30 s). Peers keep their access during that window, revoked ones included.
- **Edge behind a reverse proxy** must pass the request headers `defguard-client-version` and `defguard-client-platform`, and keep the response headers `defguard-component-version`, `defguard-core-version` and `defguard-core-connected`.
- **Split DNS:** the location's DNS field lists one or more server IPs plus domains. Each domain routes itself and its subdomains to those servers, and is also used as a search suffix. The DNS server's IP must be inside the location's Allowed IPs. Platform support varies (see the docs' table).
- **Pocket ID users** are matched to Defguard accounts by email.
- **License tiers:** signing in through an external provider (Pocket ID) and the firewall (ACL) need at least a **Business** license; the **FIDO2 security key** second factor needs **Enterprise**. The license is in the owner's 1Password; it is the **free Business** license, so the FIDO2 factor isn't available. When a license lapses, Business and Enterprise features turn off but VPN connections keep working.
- **Docker on the small VM** sets the iptables `FORWARD` policy to DROP. That affects traffic the gateway routes from WireGuard into the VCN.
- **Repo rules:** a public repo with generic tracked files; `deploy.sh` conventions; the Postgres major version (18) is shared across stacks and the backup and check images.
- The assistant has no SSH to the VMs. The owner runs every VM-side command.

## Approaches considered

- **A. Split by exposure (picked).** Core and its Postgres on the main VM; the edge and the gateway on the small VM, next to NetBird. It mirrors Defguard's recommended production layout (core internal; edge and gateway in a DMZ). That layout is the advantage the owner wants to demonstrate, and it fits the small VM's memory.
- **B. All of Defguard on the main VM.** Simplest to run, and the small VM stays untouched. Rejected: it puts a public VPN port and the enrollment site on the app VM, and it doesn't show the segmented design.
- **C. Replace NetBird on the small VM.** Rejected: below Defguard's 2 GB minimum even on its own.

## Decisions (made with the owner)

- Approach A.
- NetBird keeps running as a fallback, and its files stay.
- Pocket ID is the front door. The local Defguard admin is the break-glass login (Defguard always lets admins use their local password, even with an external provider).
- The license is Defguard's **free Business** license. That rules out the FIDO2 factor (Enterprise) and per-group MFA overrides (Enterprise).
- Second factor on every VPN connection: **External ID Provider**, a Pocket ID sign-in with a passkey. On the Mac that passkey is the YubiKey; on the iPhone, Face ID. The same for the friends with their own passkeys.
- The two friends move to Defguard and test along.
- The homelab stays on the backlog.

## Design

Calls marked *(call)* were made by the designer, not the owner. Change them if there's a better reason.

### Stacks and hostnames

- **`services/defguard/`** on the main VM: core plus `defguard-postgres` (`postgres:18-alpine`; not `postgres`, because the backup container also joins Outline's network, where a database service already has that name). Core's HTTP port sits behind the main VM's Caddy on `web` at **`defguard.<domain>`**, with `import vpn_only`. Its gRPC port isn't published, since core makes the connections. *(call)*
- **A stack on the small VM** (*(call)*: name it `defguard-edge`) with the edge, the gateway (host networking) and a small DNS server (see DNS). The edge's and the gateway's certificate directories are named volumes.
- **One public name for both public parts:** **`vpn.<domain>`**, pointing at the small VM's public IP. The edge serves HTTPS (enrollment and desktop-client configuration) on 443, and the gateway listens for WireGuard on a UDP port at the same name. Terraform adds the record, as it does for `netbird_dns_name`. *(call)*
- **The small VM's TLS front end** *(call)*: today the NetBird stack's Caddy owns 80/443. Move that Caddy out of `services/netbird` into its own stack on the small VM, with one site file per name (`netbird.<domain>`, `vpn.<domain>`), like the main VM's `edge` stack. That way neither VPN's stack depends on the other's. This touches the NetBird stack once: its Caddy service and its `trustedHTTPProxies`/`trustedPeers` change. If that proves risky, adding a `vpn.<domain>` site to the NetBird stack's Caddyfile is an acceptable fallback, but it couples the edge to the NetBird stack.

### Network and firewalls

- **New NSG `defguard` on the small VM** *(call)*:
  - WireGuard on **UDP 443** from anywhere *(call)*. Many restrictive networks (workplaces, hotels) block unusual UDP ports but allow UDP 443, which QUIC uses. On the small VM the NSG `web` already allows UDP 443, for Caddy's HTTP/3, so that Caddy stops publishing 443/udp and the port goes to the gateway. NetBird's sites there lose HTTP/3, which they don't need. Plain WireGuard has no TCP fallback, unlike NetBird's relay over TCP 443: that's a real difference for the comparison and goes in the docs.
  - TCP 50051 and 50066 from the main VM's private IP only
  - the gateway's health port from the watchtower, if Gatus checks it
- **The small VM's own firewall:** the gateway uses host networking, so its UDP port, gRPC port 50066 and health port go through the VM's iptables `INPUT` chain. `setup-vm.sh` opens UDP ports today (`OPEN_UDP_PORTS`) but not arbitrary TCP ports. The edge's published port is a Docker port and bypasses `INPUT`.
- **NAT:** VPN clients reach VCN hosts as the small VM's private IP, which `vpn_only` already accepts (a private range), and SSH is already allowed from the VCN. Amended after the final review: not through `DEFGUARD_MASQUERADE`, whose rule (`oifname != lo`) rewrites every connection leaving the small VM, NetBird's included, but through a rule of the stack's own that matches only traffic from `wg0` (`services/defguard-edge`). The NSG `gatus` must also allow 8080 from the small VM's private IP, so admins can open the Gatus dashboard over Defguard.
- **Docker's FORWARD DROP:** traffic from the WireGuard interface into the VCN, and replies, must be allowed (for example through `DOCKER-USER`), or confirmed to be handled by the gateway's own rules.
- **The location** *(call)*:
  - VPN address range `10.10.0.0/24` or similar: outside the VCN, NetBird's `100.64.0.0/10` and the likely home LAN `192.168.10.0/24`.
  - Allowed IPs: the VMs' subnet `10.0.1.0/24` only, not the whole VCN, so home networks on `10.0.0.0/24` don't clash *(call)*. The "all traffic" option is disabled.
- **Gateway grace period** *(call)*: `DEFGUARD_CORE_DISCONNECT_GRACE_PERIOD=600`. The main VM reboots for security updates at 04:00 and takes core with it; ten minutes rides that out. The cost is that a revoked session keeps working up to ten minutes while core is down.

### DNS

- A small DNS server in the small VM's stack *(call; CoreDNS or dnsmasq, builder's choice)*, listening on the small VM's VCN private IP (inside Allowed IPs). It answers the private names with the main VM's private IP: `wiki`, `cloud`, `netbox`, `umami`, `shorti` and `defguard`, each under `<domain>`, generated from `config.env` (`DOMAIN`, `MAIN_VM_PRIVATE_IP`) so the tracked config stays generic. Every other query is forwarded to the VCN's resolver *(call)*, so a client on a platform without split DNS (which sends it all queries) still resolves everything.
- **The location's DNS field:** that server's IP, plus one domain entry per private name. Never the apex `<domain>`: that would route `auth`, `vpn` and every other name through this server. It's the same lesson as NetBird's one-zone-per-name rule.
- **NetBird gets a zone for `defguard.<domain>` too,** so core's UI is reachable over NetBird while Defguard itself isn't working.

### Identity and sign-in

- **A Pocket ID OIDC client "Defguard"**, with callback URLs for core and for enrollment through the edge (builder confirms the exact paths), limited to a Pocket ID group with the owner and the two friends. Its name on Defguard's sign-in button should match `SIGN_IN_NAME`, if Defguard lets it be set.
- **Accounts** are created on first sign-in through Pocket ID, if Defguard offers that, and matched by email. The admin assigns Defguard groups (`admins`, `users`) by hand, unless Pocket ID's groups can be mapped.
- **Two accounts** *(call)*: the owner's daily account comes from Pocket ID (matched by email) and is made an admin; it owns their devices and keys. The **local admin** from Defguard's setup wizard is a separate account with a different email, used only as the break-glass login, with its password and second factor in a 1Password item `Defguard` in the `Homelab` vault. The license key is already in 1Password (the owner confirms the item and field) and is entered under Settings → License.

### Access rules (Defguard firewall)

- **ACL on for the location, default policy Deny.**
- **`admins` → the VMs' subnet, all protocols:** SSH to every VM, the sites, Gatus. This mirrors `admins → servers`.
- **`users` → the main VM's private IP, TCP 80 and 443.** This mirrors `users → web`.
- **Both groups → the DNS server, UDP and TCP 53.**
- **If the license lapsed,** the firewall rules would stop applying and the friends could reach the whole subnet. Impact stays small *(call: accepted; note the license's expiry date from Settings → License and set a reminder)*: SSH needs keys they don't have, the apps need Pocket ID sign-in, and the rest is the read-only Gatus dashboard.

### Second factor

- **Every connection to the location needs a second factor**, in one flow for everyone (per-group flows need Enterprise): a single step allowing **External ID Provider** (a Pocket ID sign-in with a passkey, on desktop and mobile) or **Authenticator App** (TOTP). TOTP is set up only on the break-glass admin, so it can connect while Pocket ID is down *(call)*. Multi-step flows need client 2.2 or later on every platform.
- **To verify during the build:** whether each connection really asks for the passkey again, or whether Pocket ID reuses the browser's existing session. If it reuses the session, the factor amounts to "a valid Pocket ID session". Report the finding; it is part of the comparison.

### SSH and deploys

- **SSH config** *(call; `~/.ssh/config` is the owner's file, so instructions only)*: the existing aliases keep their names but point at the VMs' private IPs, which Defguard reaches. NetBird variants (`<alias>-nb`, with the NetBird names) stay for the fallback. So `deploy.sh` works over Defguard by default, and over NetBird by pointing `DEPLOY_HOST*` at the `-nb` aliases.

### Backups, monitoring, docs

- **Core's database:** the backup stack dumps `defguard-postgres` (inline `DEFGUARD_PG*` variables, joining `defguard_default`), and `check.sh` restores it and asserts a meaningful row, such as at least one location. The builder picks the table from the schema.
- **The edge's and the gateway's certificates:** not backed up *(call)*. Restoring means re-adopting them from core in the web UI, a supported flow of a few clicks. That avoids tying them to the NetBird stack's backup container.
- **Gatus:**
  - `vpn.<domain>` over the internet
  - `defguard.<domain>` through `extra_hosts` to the main VM's private IP
  - the gateway's health endpoint across the VCN, if it's usable
- **Homepage:** a Defguard tile linking core's UI, with its `siteMonitor` on the `web` network. The NetBird tile stays.
- **Docs:**
  - a README for each new stack
  - the stack table in `services/README.md`
  - the main README: the diagram and a "segmented VPN" highlight that explains the design
  - `CLAUDE.md`

### Rollout order (keeps a way in at every step) *(call)*

1. Terraform: DNS records and NSG rules. The plan must show no VM being replaced.
2. Core on the main VM, reached over NetBird. In the setup wizard: the local admin, the URLs and the license.
3. The small VM: the Caddy change, then the edge, the gateway and DNS. Adopt the edge and the gateway from core.
4. The location (address range, Allowed IPs, DNS, second factor, ACL), the Pocket ID provider and the groups.
5. The owner's devices: SSH to each VM by private IP, the sites, Gatus, the second factor. Then confirm NetBird still works by switching between the two.
6. Backups (and the restore test after a backup), Gatus, Homepage, docs.
7. The friends enroll.

## Left to the builder

- **Ports:** the WireGuard port and gateway health port, the VPN address range, and how to open the gateway's host ports on the small VM.
- **DNS:** the server software and its configuration format.
- **Compose details:** health checks, certificate-directory paths, and how core's container reaches the small VM's private IP.
- **Docker's FORWARD policy:** how to handle it.
- **The Caddy move:** the mechanics of moving it out of the NetBird stack, including NetBird's trusted-proxy settings.
- **Defguard specifics:**
  - the exact OIDC callback paths
  - whether accounts are created automatically
  - the sign-in button label
  - which platforms support split DNS
  - the restore-test table
- **Monitoring and docs:** Gatus endpoint details and README wording.

## Success looks like

- The owner uses Defguard every day, for SSH to all VMs and for the private sites, with the YubiKey as the second factor. The friends use it for the sites.
- NetBird still works when switched to.
- Core is unreachable from the internet. Only `vpn.<domain>` (HTTPS and the WireGuard port), plus the existing public names, answer.
- Defguard is in the backups and in Gatus, CI is green, and the docs explain the segmented design well enough to show to others.
