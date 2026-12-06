# Defguard

[← All services](../README.md)

[Defguard](https://defguard.net) is the VPN: WireGuard, with every connection gated by a sign-in through Pocket ID. It comes in three parts, split across two VMs:

- **Core** (this stack, on the main VM at `defguard.<domain>`, VPN-only): the management app, where you manage users, devices, locations and access rules, with its own Postgres. It holds the VPN's certificate authority and pushes configuration out to the other two parts.
- **Edge** and **gateway** ([Defguard's edge](../defguard-edge/README.md), on the small VM at `vpn.<domain>`): the edge is the only public web page, where people enroll devices and sign in to connect; the gateway runs WireGuard itself, on UDP 443.

Core connects out to the edge (TCP 50051) and the gateway (TCP 50066) over gRPC with mutual TLS, from the main VM's private address only (the `defguard` network security group in `defguard.tf`). Nothing on the internet can reach core. If core is down, connected devices stay connected for 10 minutes (the gateway's grace period), and the private sites keep working; only new connections wait for core.

Devices on the VPN reach the main VM's private address (`10.0.1.0/24` is the only range the VPN routes). The gateway translates their addresses to the small VM's own, so Caddy's `vpn_only` already lets them in. A DNS server on the small VM answers the private names (`wiki.<domain>` and the rest) with the main VM's private address, and passes every other name on to OCI's resolver.

Sign-in is Pocket ID for everyone. A local admin account, with its own password and an authenticator app, is the way in when Pocket ID is down.

[NetBird](../netbird/README.md) still runs next to it as a fallback, and can take over again (see [Switching back to NetBird](#switching-back-to-netbird)).

## One-time setup

1. **DNS:** in `terraform.tfvars`, set `defguard_dns_name = "vpn.<domain>"` and add `defguard.<domain>` to `service_dns_names`, then `terraform apply`. It also creates the `defguard` network security group on the small VM.
2. **Secrets, in 1Password:**
   ```sh
   op item create --vault=Homelab --category="Secure Note" --title="Defguard" \
     "postgres_password[password]=$(openssl rand -hex 24)" \
     "admin_password[password]=$(openssl rand -base64 24).Aa1"
   ```
   The setup wizard wants a digit, a lowercase and an uppercase letter and one of `!@#$%^&*(),.?":{}|<>` in the admin's password; base64 alone has no such symbol, so `.Aa1` adds all four.
3. **While NetBird is the VPN:** add a NetBird DNS zone `defguard.<domain>` with an A record pointing at the main VM's NetBird IP, distributed to **`admins` only** (see [Behind NetBird](../netbird/README.md#behind-netbird)).
4. **Deploy the small VM's side first.** It doesn't need core: follow [Defguard's edge](../defguard-edge/README.md#setup), steps 1 to 3, which end with `services/deploy.sh defguard-edge`.
5. **Then core, and the setup wizard straight away.** From the moment core starts until the wizard is finished, anyone who can reach core can add an admin account, so deploy it only when you can finish the wizard in one sitting:
   ```sh
   services/deploy.sh defguard
   services/deploy.sh edge
   ```
   The edge accepts adoption only during its first 10 minutes. If more have passed since step 4, restart it first:
   ```sh
   ssh <host> 'cd ~/services/defguard-edge && docker compose restart edge'
   ```
6. **The setup wizard,** over NetBird at `https://defguard.<domain>`:
   1. **Admin user:** your break-glass account. Use an email address other than the one in Pocket ID (Defguard matches Pocket ID sign-ins to accounts by email), and `admin_password` from the item.
   2. **General configuration:** set **Default Admin Group Name** to `admins`. Membership of that group makes someone a Defguard admin, and the access rules give the same group SSH.
   3. **Certificate authority:** let Defguard create one. It lives in the database, so the backups carry it.
   4. **Edge component:** name `vpn`, address the small VM's private IP (`NETBIRD_VM_PRIVATE_IP` in `config.env`), gRPC port `50051`. Core connects to the edge and adopts it: from then on, only this core can configure it.
   5. **Internal URL:** `https://defguard.<domain>`, with **Do not configure SSL** (Caddy handles HTTPS).
   6. **External URL:** `https://vpn.<domain>`, again with **Do not configure SSL** (the [front door](../frontdoor/README.md) handles HTTPS).
   7. **Confirm.** Core restarts into the app; the wizard is gone for good.
7. **The license:** sign in as the admin, go to **Settings → License** and paste the key. Note when it expires.
8. **Check:** `https://defguard.<domain>/api/v1/health` answers over the VPN, and **Users** lists only your admin account. From outside, the site answers 403:
   ```sh
   curl -s --connect-to defguard.<domain>:443:<main VM's public IP>:443 https://defguard.<domain>/
   ```

The location, Pocket ID sign-in, groups, second factor and devices come next, in [Configuration](#configuration).

## Configuration

All of this is done in core's web app, signed in as the break-glass admin, and lives in core's database, so a restore brings it back. The order matters: a location can only use a second-factor flow that already exists, and the gateway is adopted into a location.

1. **Sign-in through Pocket ID.**
   1. In Pocket ID, create a user group `defguard` with yourself and everyone who will use the VPN. Mark each of those users' email address as verified: under **Settings → Users**, open the user and press the yellow envelope next to **Email** until it turns green, then save. Pocket ID marks addresses unverified unless told otherwise, and Defguard won't create or link an account for an address the provider calls unverified (*Provider did not verify the email address*). Use that admin page for your own account too: your account page ignores the switch. Add an OIDC client called Defguard, allowed for that group only, with three callback URLs:
      - `https://defguard.<domain>/auth/callback` (signing in to core)
      - `https://vpn.<domain>/openid/callback` (enrolling a device)
      - `https://vpn.<domain>/openid/mfa/callback` (the second factor when connecting)
   2. Save its client ID and secret in the item:
      ```sh
      op item edit Defguard --vault=Homelab "oidc_client_id[text]=<client ID>" "oidc_client_secret[password]=<client secret>"
      ```
   3. In Defguard, under **Settings → External identity providers**, add a **Custom** provider: base URL `https://auth.<domain>`, the client ID and secret, and as display name the same text as `SIGN_IN_NAME` in `config.env` (the name on the sign-in button, as in the wiki). Turn on **Automatically create an account on first sign-in**.

   Defguard matches a Pocket ID sign-in to an account by email. Pocket ID's groups don't carry over (Defguard syncs groups only from Google, Microsoft and Okta directories), so you assign Defguard's groups by hand.
2. **Groups:** under **Groups**, add `users`. (`admins` came from the setup wizard; its members are Defguard admins.)
3. **The second factor:** under **MFA Flow**, add a flow called `Pocket ID passkey` with one step that allows **External ID Provider** (a Pocket ID sign-in with your passkey) or **Authenticator App**. Everyone uses the first; only the break-glass admin has an authenticator app (step 8), so it can still connect while Pocket ID is down. The free Business license allows one flow per location and no hardware-key factor.
4. **The location:** under **Locations**, add a location called `cloud`:
   - **Public Endpoint:** `vpn.<domain>`, port `443`.
   - **Internal VPN:** VPN network `10.10.0.1/24` (the gateway is `10.10.0.1`, devices get the rest); Allowed IPs `10.0.1.0/24` only, so the VPN carries only traffic for the VCN and your devices keep their own internet; DNS `<NETBIRD_VM_PRIVATE_IP>, wiki.<domain>, cloud.<domain>, netbox.<domain>, umami.<domain>, shorti.<domain>, defguard.<domain>`. With names after the server's address, clients that support split DNS send only those names to it; the others send every lookup, which the server passes on.
   - **Multi-Factor Authentication:** the `Pocket ID passkey` flow, with **Client disconnect threshold (seconds)** `300`: a device idle for 5 minutes is disconnected and asks for the second factor again.
   - **Access Control:** allowed groups `admins` and `users`. A new account from Pocket ID has no group, so it can't connect until you add it to one.
   - **Firewall:** on, default policy **Deny**.
5. **The gateway:** adopt it into `cloud` ([Defguard's edge](../defguard-edge/README.md#setup), step 5).
6. **Access rules:** under **Firewall → Rules**, add two rules for the location `cloud`:
   - `admins` → `10.0.1.0/24`, every protocol and port: SSH to all VMs, Gatus and the sites.
   - `users` → `<MAIN_VM_PRIVATE_IP>`, TCP `80` and `443`, UDP `443`: the sites, nothing else.

   Then press **Deploy all pending**: new and changed rules do nothing until they're deployed. No rule is needed for DNS: the rules cover only traffic the gateway forwards, and the DNS server runs on the gateway's VM (see [what the access rules cover](../defguard-edge/README.md)).
7. **Your account and devices.**
   1. Sign out, and sign in with Pocket ID. Back as the break-glass admin, add the new account to `admins`.
   2. Signed in with Pocket ID, enroll the Mac (Defguard's desktop client, 2.2.3 or later) and the iPhone (the mobile app, 2.2 or later) through `https://vpn.<domain>`.
   3. In `~/.ssh/config`, copy each VM's `Host` block and add `-nb` to the copy's name (`oracle-nb`, `watchtower-nb`, `netbird-nb`): those keep the NetBird names. Then change the original blocks' `HostName` to each VM's private IP (`terraform output private_ips`). `ssh <host>` now goes over Defguard, and `ssh <host>-nb` over NetBird.
8. **The break-glass admin:** in its profile, set up an authenticator app and save the setup key in the item (as a one-time password field). Enroll one device under this account too, so a connection that doesn't need Pocket ID exists.
9. **Friends:** add each one to Pocket ID's `defguard` group, with their email address marked as verified (step 1). They install Defguard's client, sign in with Pocket ID at `https://vpn.<domain>` (public, so no VPN needed), and enroll; that creates their account. Then add the account to `users`, and they can connect. They never need core itself.

### Checks

With Defguard connected and NetBird off:

- [ ] Connecting asks for the Pocket ID passkey (the YubiKey on the Mac, Face ID on the iPhone). Note whether connecting again asks again, or reuses the Pocket ID browser session.
- [ ] `ssh oracle`, `ssh watchtower` and `ssh netbird` work, and so does `services/deploy.sh homepage`.
- [ ] The wiki, `cloud`, `netbox`, `umami` and `defguard` load, and so does Gatus at `http://<WATCHTOWER_PRIVATE_IP>:8080`.
- [ ] `dscacheutil -q host -a name wiki.<domain>` gives the main VM's private IP; `auth.<domain>` gives its public IP; `example.com` resolves.
- [ ] Put the iPhone in `users` for a moment: the wiki loads; SSH to the main VM and the watchtower, and Gatus, time out. Move it back.
- [ ] `ssh oracle-nb 'cd ~/services/defguard && docker compose restart defguard'`: the tunnel stays up, and the gateway reconnects to core within a minute.
- [ ] Reboot the small VM and reconnect: SSH and the wiki still work.
- [ ] Switch to NetBird: `ssh oracle-nb` and the wiki still work, and `netbird status -d` lists the VMs as `P2P`, not `Relayed`. (Relayed would mean Defguard's gateway rewrites NetBird's traffic; see [why its own NAT rule](../defguard-edge/README.md#why-its-own-nat-rule).)

## Backups

Core's database (users, devices, the location, the access rules and the certificate authority) is in the nightly backups, and the [watchtower](../watchtower/README.md) restores it every morning; it must hold at least one location. So once the `cloud` location exists, deploy in this order:

```sh
services/deploy.sh backup    # it joins Defguard's network, so after defguard
ssh <host> 'cd ~/services/backup && docker compose exec backup backup.sh'   # shows "== Defguard database"
services/deploy.sh watchtower
```

See [Restoring](../backup/README.md#restoring). The edge's and the gateway's certificates aren't backed up; see [Defguard's edge](../defguard-edge/README.md#certificates-and-re-adoption).

## Day to day

```sh
ssh <host> 'cd ~/services/defguard && docker compose logs --tail 50 defguard'
```

To update Defguard, change the image tags here and in [Defguard's edge](../defguard-edge/README.md) together (the parts check each other's versions), run a backup first (core migrates its database when it starts), then deploy core before the edge.

## Switching back to NetBird

[NetBird](../netbird/README.md) stays as it was: its server on the small VM, its clients on your devices, its groups, policies and DNS zones. The two VPNs don't touch each other's settings, so you can use either, or both at once (each answers the private names its own way, and Caddy lets both in).

- **For a while,** when Defguard is down: disconnect it, run `netbird up`, and use the `-nb` SSH aliases. NetBird doesn't need the main VM; Defguard's connections need core back within 10 minutes. The same applies if the license lapses: Pocket ID sign-in, the access rules and the second factor are Business features.
- **For good:** in this order, so that nothing still reads from Defguard once it's gone (the nightly backup stops at the first database it can't dump, and takes every other service's backup with it):
  1. Point the SSH aliases back at the NetBird names, and put the friends back in NetBird's `users` group.
  2. Take Defguard out of the stacks that reach into it: its parts of `services/backup/compose.yaml`, `services/backup/.env.tpl` and `services/backup/backup.sh`; of `services/watchtower/check/check.sh`; the `defguard`, `vpn` and `vpn gateway` endpoints in `services/watchtower/gatus/config.yaml` and the `defguard` line in the gatus container's `extra_hosts` (`services/watchtower/compose.yaml`); and the tile in `services/homepage/config/services.yaml`. Then deploy them:
     ```sh
     services/deploy.sh backup
     services/deploy.sh watchtower
     services/deploy.sh homepage
     ```
  3. Stop Defguard with `docker compose down`, without `-v` (which would delete its data): in `~/services/defguard-edge` on the small VM, then in `~/services/defguard` on the main VM. On the small VM, `ip link show wg0` should now answer that the device doesn't exist; then remove the NAT rule with `sudo nft delete table inet vpn_nat`.
  4. Delete `services/edge/config/sites/defguard.caddy` and `services/frontdoor/config/sites/defguard.caddy`, then `services/deploy.sh edge` and `services/deploy.sh frontdoor`.

  The network security group and DNS records in Terraform can stay: nothing answers behind them any more.
