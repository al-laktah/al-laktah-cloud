#!/bin/bash
# Prepares a fresh Ubuntu VM on Oracle Cloud for the Docker services in services/:
# updates, the VM's own firewall, Docker, log rotation and the shared "web" network.
# The services themselves, including the edge proxy, are deployed with
# services/deploy.sh afterwards.
#
# Run it from your laptop:  ssh <host> 'sudo bash -s' < host/setup-vm.sh
# For a VM that serves no websites (the watchtower), leave ports 80/443 closed:
#                            ssh <host> 'sudo OPEN_WEB_PORTS=no bash -s' < host/setup-vm.sh
# For the NetBird VM, also open STUN's UDP port:
#                            ssh <host> 'sudo OPEN_UDP_PORTS=3478 bash -s' < host/setup-vm.sh
# To join the VM to NetBird, pass a setup key from the dashboard, and open WireGuard's
# port (see services/netbird/README.md, "Behind NetBird"):
#   ssh <host> 'sudo NETBIRD_URL=https://netbird.example.com NETBIRD_SETUP_KEY=<key> OPEN_UDP_PORTS=51820 bash -s' < host/setup-vm.sh
# The NetBird VM also runs Defguard's gateway and DNS server (services/defguard-edge)
# with host networking: open DNS and the gateway's gRPC and health ports, and let
# traffic from its WireGuard interface through to the VCN:
#   ssh <host> 'sudo OPEN_UDP_PORTS="3478 51820 53" OPEN_TCP_PORTS="50066 50067 53" FORWARD_INTERFACES=wg0 bash -s' < host/setup-vm.sh
# Running it again is safe, it only does what is still missing.
set -euo pipefail

OPEN_WEB_PORTS=${OPEN_WEB_PORTS:-yes}
OPEN_UDP_PORTS=${OPEN_UDP_PORTS:-}       # extra UDP ports to open, separated by spaces
OPEN_TCP_PORTS=${OPEN_TCP_PORTS:-}       # extra TCP ports to open, separated by spaces
FORWARD_INTERFACES=${FORWARD_INTERFACES:-} # VPN interfaces whose traffic may be routed on, e.g. wg0
NETBIRD_URL=${NETBIRD_URL:-}             # your NetBird server, e.g. https://netbird.example.com
NETBIRD_SETUP_KEY=${NETBIRD_SETUP_KEY:-} # set both to join the VM to NetBird

if [ "$(id -u)" -ne 0 ]; then
	echo "Run this with sudo" >&2
	exit 1
fi

USER_NAME=${SUDO_USER:-ubuntu}
USER_HOME=$(getent passwd "$USER_NAME" | cut -d: -f6)
if [ -z "$USER_HOME" ]; then
	echo "User $USER_NAME does not exist" >&2
	exit 1
fi
SERVICES="$USER_HOME/services"

export DEBIAN_FRONTEND=noninteractive
apt_get() {
	apt-get -y -o DPkg::Lock::Timeout=600 \
		-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

echo "== Adding swap on small VMs"
# The 1 GB AMD micro can run out of memory while upgrading packages or building images
mem_mb=$(awk '/MemTotal/ { print int($2 / 1024) }' /proc/meminfo)
if [ "$mem_mb" -lt 2048 ] && [ -z "$(swapon --show --noheadings)" ]; then
	fallocate -l 2G /swapfile
	chmod 600 /swapfile
	mkswap /swapfile
	swapon /swapfile
	grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

echo "== Installing updates"
apt_get update
apt_get upgrade
apt_get install unattended-upgrades ca-certificates curl

# Security updates already install by themselves, this also reboots at 4:00 when one needs it
cat > /etc/apt/apt.conf.d/52automatic-reboot <<'EOF'
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:00";
EOF

# Oracle's Ubuntu images block everything but SSH on the VM itself, on top of the security list.
# The rules file is edited by hand instead of saved, so Docker's own rules never end up in it.
RULES=/etc/iptables/rules.v4
open_port() { # open_port <tcp|udp> <port>
	local rule="-p $1 -m state --state NEW -m $1 --dport $2 -j ACCEPT" reject
	# shellcheck disable=SC2086
	if ! iptables -C INPUT $rule 2>/dev/null; then
		reject=$(iptables -L INPUT --line-numbers -n | awk '$2 == "REJECT" { print $1; exit }')
		iptables -I INPUT "${reject:-1}" $rule
	fi
	if [ -f "$RULES" ] && ! grep -qF -- "-A INPUT $rule" "$RULES"; then
		sed -i "/^-A INPUT -j REJECT/i -A INPUT $rule" "$RULES"
	fi
}

if [ "$OPEN_WEB_PORTS" = yes ]; then
	echo "== Opening ports 80 and 443"
	open_port tcp 80
	open_port tcp 443
	open_port udp 443
else
	echo "== Leaving ports 80 and 443 closed (OPEN_WEB_PORTS=$OPEN_WEB_PORTS)"
fi

for port in $OPEN_UDP_PORTS; do
	case $port in
	'' | *[!0-9]*)
		echo "OPEN_UDP_PORTS must be port numbers, got: $port" >&2
		exit 1
		;;
	esac
	echo "== Opening UDP port $port"
	open_port udp "$port"
done

for port in $OPEN_TCP_PORTS; do
	case $port in
	'' | *[!0-9]*)
		echo "OPEN_TCP_PORTS must be port numbers, got: $port" >&2
		exit 1
		;;
	esac
	echo "== Opening TCP port $port"
	open_port tcp "$port"
done

echo "== Installing Docker"
if ! command -v docker >/dev/null; then
	install -m 0755 -d /etc/apt/keyrings
	curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
	chmod a+r /etc/apt/keyrings/docker.asc
	# shellcheck disable=SC1091
	codename=$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
	echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $codename stable" \
		> /etc/apt/sources.list.d/docker.list
	apt_get update
	apt_get install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
usermod -aG docker "$USER_NAME"

# Rotate container logs so they can't fill up the disk
if [ ! -f /etc/docker/daemon.json ]; then
	echo '{ "log-driver": "local" }' > /etc/docker/daemon.json
	systemctl restart docker
fi

# Traffic a VPN gateway routes from its interface into the VCN passes the FORWARD
# chain, where Docker's DROP policy and Oracle's final REJECT would stop it. Docker
# runs its DOCKER-USER chain first, for exactly this kind of rule. The rules also go
# into the rules file (by hand, as in open_port), so they come back after a reboot.
allow_forward() { # allow_forward <interface>
	local rule declared
	for rule in "-i $1 -j ACCEPT" "-o $1 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"; do
		# shellcheck disable=SC2086
		if ! iptables -C DOCKER-USER $rule 2>/dev/null; then
			iptables -I DOCKER-USER $rule
		fi
		if [ -f "$RULES" ] && ! grep -qxF -- "-A DOCKER-USER $rule" "$RULES"; then
			declared=0
			if grep -q '^:DOCKER-USER ' "$RULES"; then declared=1; fi
			# Declare the chain at the top of the filter table, and add the rule just
			# before that table's COMMIT.
			awk -v rule="-A DOCKER-USER $rule" -v declared="$declared" '
				/^\*filter$/ { print; if (!declared) print ":DOCKER-USER - [0:0]"; infilter = 1; next }
				infilter && /^COMMIT$/ { print rule; infilter = 0 }
				{ print }' "$RULES" > "$RULES.new"
			mv "$RULES.new" "$RULES"
		fi
	done
}

for iface in $FORWARD_INTERFACES; do
	case $iface in
	'' | *[!A-Za-z0-9_.-]*)
		echo "FORWARD_INTERFACES must be interface names, got: $iface" >&2
		exit 1
		;;
	esac
	echo "== Letting traffic from $iface be routed on"
	allow_forward "$iface"
done

if [ -n "$NETBIRD_SETUP_KEY" ]; then
	echo "== Joining NetBird"
	if [ -z "$NETBIRD_URL" ]; then
		echo "Set NETBIRD_URL too, e.g. https://netbird.example.com" >&2
		exit 1
	fi
	if ! command -v netbird >/dev/null; then
		# NetBird's signed apt repository. The package installs and starts the service.
		apt_get install gnupg
		curl -fsSL https://pkgs.netbird.io/debian/public.key |
			gpg --dearmor --yes --output /usr/share/keyrings/netbird-archive-keyring.gpg
		echo 'deb [signed-by=/usr/share/keyrings/netbird-archive-keyring.gpg] https://pkgs.netbird.io/debian stable main' \
			> /etc/apt/sources.list.d/netbird.list
		apt_get update
		apt_get install netbird
	fi
	# A setup key adds the VM as a peer that never has to sign in again, unlike a
	# person's device. Skip it if the VM is already connected.
	if netbird status 2>/dev/null | grep -q '^Management: Connected'; then
		echo "already connected"
	else
		netbird up --management-url "$NETBIRD_URL" --setup-key "$NETBIRD_SETUP_KEY"
	fi
	netbird status | grep -E '^(Management|Signal|FQDN|NetBird IP):'
fi

echo "== Preparing for the services"
# Every service joins this network so the edge proxy can reach it by name
docker network inspect web >/dev/null 2>&1 || docker network create web

# deploy.sh puts each stack in ~/services/<name>
mkdir -p "$SERVICES"
chown "$USER_NAME:" "$SERVICES"

echo
echo "Done. Next, from your laptop: services/deploy.sh edge, then the other stacks."
echo "Log out and back in once to use docker without sudo."
if [ -f /var/run/reboot-required ]; then
	echo "Some updates need a reboot: sudo reboot"
fi
