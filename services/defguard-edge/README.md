# Defguard's edge

[← All services](../README.md)

[Defguard](../defguard/README.md)'s public half, on the small VM next to NetBird. Core, the management app on the main VM, configures everything here over gRPC; nothing here holds users or settings of its own. Three containers:

- **edge:** the web page at `vpn.<domain>` (behind the [front door](../frontdoor/README.md)'s Caddy), where people enroll devices and sign in through Pocket ID to connect.
- **gateway:** WireGuard itself, on UDP 443. It runs in the VM's own network, as the interface `wg0`, and enforces Defguard's access rules with its own nftables table (`inet DEFGUARD-wg0`). Devices' traffic into the VCN leaves with this VM's private address, through a NAT rule the stack loads into the gateway at start (table `inet vpn_nat`; see [why its own NAT rule](#why-its-own-nat-rule)).
- **dns:** a [CoreDNS](https://coredns.io) server for devices on the VPN, in the VM's own network and listening only on its private address. It answers `wiki`, `cloud`, `netbox`, `umami`, `shorti` and `defguard` under your domain with the main VM's private address, and passes every other name on to OCI's resolver.

| Port | What | Reachable from |
| --- | --- | --- |
| UDP 443 | WireGuard | anywhere (the `web` network security group, and `setup-vm.sh`) |
| TCP 50051 | the edge's gRPC | the main VM only (the `defguard` network security group) |
| TCP 50066 | the gateway's gRPC | the main VM (the same group), and devices on the VPN (see below) |
| TCP 50067 | the gateway's health: 200 when connected to core, 503 when not | the watchtower (the same group), and devices on the VPN |
| UDP and TCP 53 | DNS | devices on the VPN (it listens only on the private address, which the internet can't reach) |

**What the access rules cover.** The gateway filters only traffic it *forwards*: from a device to the main VM, the watchtower, or anything else in the VCN. Traffic to this VM itself never passes those rules, so every connected device, in any group, can reach the ports this VM's own firewall opens: DNS (which is why it works without a rule), SSH (key-only, so only your keys get in), and the gateway's gRPC (mutual TLS: only core's certificate works) and health page. NetBird, by contrast, filters on every peer. And because Docker rewrites a published port's address before the gateway's rules see it, a rule can't allow a container on this VM by its published port; that's why DNS runs in the VM's own network.

If core goes away, the gateway keeps WireGuard up for 10 minutes (`DEFGUARD_CORE_DISCONNECT_GRACE_PERIOD`), long enough for a restart or an update. Upstream's default is 30 seconds; the cost of a longer wait is that a device you revoke while core is down keeps its access until the time runs out.

Stopping the gateway, on the other hand, disconnects everyone at once (`DEFGUARD_CLEAN_ON_QUIT`): it removes `wg0` as it exits. Upstream's default leaves the interface and its peers in place, which would keep devices connected with nothing managing them.

### Why its own NAT rule

The gateway can translate addresses by itself (`DEFGUARD_MASQUERADE`), but its rule rewrites every connection that leaves the VM, not only the VPN's. On this VM that includes the internet's traffic to NetBird's containers, which would then arrive from a Docker address: NetBird's STUN would tell every peer that its public address is `172.30.0.1`, so peers could no longer connect directly, and the logs would lose the real client addresses. The stack's own rule, in `compose.yaml` (`vpn_nat`), translates only traffic that came in through `wg0`. The gateway loads it with `nft` at every start (`POST_UP`).

## Setup

1. **The firewalls:** `terraform apply` (the `defguard` network security group and the `vpn.<domain>` DNS record), then set `NETBIRD_VM_PRIVATE_IP` in `config.env` from `terraform output -raw services_config`.
2. **Prepare the VM.** The gateway and the DNS server use the VM's own network, so their ports go through the VM's firewall; and Docker blocks forwarding between interfaces, which WireGuard needs:
   ```sh
   ssh <host> 'sudo OPEN_UDP_PORTS="3478 51820 53" OPEN_TCP_PORTS="50066 50067 53" FORWARD_INTERFACES=wg0 bash -s' < host/setup-vm.sh
   ```
3. **Deploy,** after the [front door](../frontdoor/README.md#setup):
   ```sh
   services/deploy.sh defguard-edge
   ```
   `https://vpn.<domain>/api/v1/health` should answer from anywhere.
4. **Adopt the edge** in core's setup wizard ([Defguard](../defguard/README.md#one-time-setup), step 6). The edge and the gateway each accept adoption only during their first 10 minutes; after that, restart the container first:
   ```sh
   ssh <host> 'cd ~/services/defguard-edge && docker compose restart edge'
   ```
5. **Adopt the gateway** once the location exists ([Configuration](../defguard/README.md#configuration)). Restart it first (the 10 minutes have usually passed by then), then in core open the location, add a gateway with the address `NETBIRD_VM_PRIVATE_IP` and port `50066`, and adopt it:
   ```sh
   ssh <host> 'cd ~/services/defguard-edge && docker compose restart gateway'
   ```
6. **Check,** on the VM, from the watchtower and from anywhere:
   ```sh
   ssh <host> 'dig +short @<NETBIRD_VM_PRIVATE_IP> wiki.<domain>'   # the main VM's private IP
   ssh <host> 'dig +short @<NETBIRD_VM_PRIVATE_IP> example.com'     # a public address
   ssh <host> 'sudo nft list table inet vpn_nat'                    # one rule: iifname "wg0" oifname != "wg0" masquerade
   ssh <host> 'sudo nft list table inet DEFGUARD-wg0 | grep -c masquerade'   # 0: the gateway's own NAT is off
   ssh watchtower 'curl -s -o /dev/null -w "%{http_code}\n" http://<NETBIRD_VM_PRIVATE_IP>:50067/health'   # 200
   curl -s https://vpn.<domain>/api/v1/health-grpc                  # alive: the edge is connected to core
   ```
   If `vpn_nat` is missing, the gateway's log says why (`docker compose logs gateway`): a failed `POST_UP` is only logged, and devices then reach nothing in the VCN.

## Day to day

```sh
ssh <host> 'cd ~/services/defguard-edge && docker compose logs --tail 50 gateway'
ssh <host> 'sudo wg show wg0'                     # connected devices and their last handshake
ssh <host> 'sudo nft list table inet DEFGUARD-wg0' # the access rules as the gateway applies them
```

To cut everyone off at once, stop the gateway: `ssh <host> 'cd ~/services/defguard-edge && docker compose stop gateway'`. Then `ssh <host> 'ip link show wg0'` answers that the device doesn't exist. `docker compose start gateway` brings it back, and devices reconnect.

Update the images together with core's (see [Defguard](../defguard/README.md#day-to-day)), core first.

## Certificates and re-adoption

When core adopts the edge or the gateway, it issues each a certificate from its own certificate authority, kept in the volumes `edge-certs` and `gateway-certs`. These volumes aren't backed up, and don't need to be: if one is lost, or the VM is rebuilt, delete that component in core, restart its container, and adopt it again (steps 4 and 5). Core's certificate authority is in its database, which is backed up.
