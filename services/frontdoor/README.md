# Front door (the NetBird VM's Caddy)

[← All services](../README.md)

One [Caddy](https://caddyserver.com) for every public site on the NetBird VM, so neither VPN's stack depends on the other's. It gets and renews an HTTPS certificate for each site:

- `netbird.<domain>`: NetBird's server and dashboard ([NetBird](../netbird/README.md)). Caddy joins NetBird's network with the fixed address `172.30.0.10`, the only one NetBird's server trusts for forwarded client IPs.
- `vpn.<domain>`: Defguard's edge, for enrolling devices ([Defguard's edge](../defguard-edge/README.md)), reached on the shared `web` network.

It publishes TCP 80 and 443 only, and speaks HTTP/1.1 and HTTP/2 but not HTTP/3: UDP 443 on this VM belongs to Defguard's gateway, which runs WireGuard there.

Each site is a file in `config/sites/`, with `{$DOMAIN}` standing for your domain. Deploying `frontdoor` recreates Caddy when a file changes.

## Setup

Caddy used to live inside the NetBird stack. Moving it out takes NetBird's dashboard, sign-in and relay offline for about a minute: direct connections stay up, relayed ones drop until the front door is up. The second command below reaches the VM over NetBird, so first check that `netbird status -d` lists this VM as `P2P`, not `Relayed`; if it's relayed, run the second command over the [Bastion](../../README.md#break-glass-access) instead. Then deploy in this order, so the old Caddy gives up the ports and the fixed address first:

```sh
services/deploy.sh netbird     # the NetBird stack, now without Caddy
services/deploy.sh frontdoor
```

`deploy.sh` runs `docker compose up` with `--remove-orphans`, so the first command also removes the old Caddy container. `DEPLOY_HOST_FRONTDOOR` in `config.env` points at the NetBird VM. Check that `https://netbird.<domain>` loads and that `netbird status` shows Management and Signal connected.

The new Caddy gets new certificates for both names. The old one's volumes, `netbird_caddy-data` and `netbird_caddy-config`, are left behind unused; once the front door works, remove them with `ssh <host> 'docker volume rm netbird_caddy-data netbird_caddy-config'`.

NetBird must be deployed before the front door, because the front door joins NetBird's network. If NetBird is ever retired, drop the `netbird` network and `netbird.caddy` from this stack.
