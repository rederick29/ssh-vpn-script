#!/bin/bash
# Usage: $0 [options] <ssh-target>
# Example: $0 --local-ip 10.0.0.1 --remote-ip 10.0.0.2 user@example.org
# .
# Options:
#   --no-route              Do not replace the default route
#   --local-if <iface>      Manually specify the local interface
#   --remote-if <iface>     Manually specify the remote outbound interface
#   --local-tun-n <num>     Local tun interface number
#   --remote-tun-n <num>    Remote tun interface number
#   --local-ip <ipv4>       Local ip to assign to tun interface
#   --remote-ip <ipv4>      Remote ip to assign to tun interface
#   --verbose               Enable verbose mode ('set -x')
#   --help                  Show this help text
# .
# Defaults:
#   local-ip = $LOCAL_TUN_IP
#   remote-ip = $REMOTE_TUN_IP
#   local-tun-n = $LOCAL_TUN_IF_N (e.g. tun$LOCAL_TUN_IF_N)
#   remote-tun-n = $REMOTE_TUN_IF_N (e.g. tun$REMOTE_TUN_IF_N)
# .
# Note: This script usually needs to be run as root due to having to configure interfaces. This also applies to the remote side. Example: sudo $0 root@example.org
# From https://github.com/rederick29/ssh-vpn-script

set -euo pipefail

TARGET=""
LOCAL_TUN_IP="10.0.0.1"
REMOTE_TUN_IP="10.0.0.2"
LOCAL_TUN_IF_N="0"
REMOTE_TUN_IF_N="0"
CONTROL_PATH="/tmp/ssh-vpn-%r@%h:%p"
NO_ROUTE=0
LOCAL_IF_OVERRIDE=""
REMOTE_IF_OVERRIDE=""
VERBOSE=0

printUsage() {
    grep '^# ' "$0" | sed -e 's|^# \.||' -e 's|^# ||' -e "s|\$0|$0|" \
        -e "s|\$LOCAL_TUN_IF_N|$LOCAL_TUN_IF_N|g" -e "s|\$REMOTE_TUN_IF_N|$REMOTE_TUN_IF_N|g" \
        -e "s|\$LOCAL_TUN_IP|$LOCAL_TUN_IP|g" -e "s|\$REMOTE_TUN_IP|$REMOTE_TUN_IP|g"
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-route)
            NO_ROUTE=1
            shift
            ;;
        --local-if)
            LOCAL_IF_OVERRIDE="$2"
            shift 2
            ;;
        --remote-if)
            REMOTE_IF_OVERRIDE="$2"
            shift 2
            ;;
        --local-tun-n)
            LOCAL_TUN_IF_N="$2"
            shift 2
            ;;
        --remote-tun-n)
            REMOTE_TUN_IF_N="$2"
            shift 2
            ;;
        --local-ip)
            LOCAL_TUN_IP="$2"
            shift 2
            ;;
        --remote-ip)
            REMOTE_TUN_IP="$2"
            shift 2
            ;;
        --verbose)
            VERBOSE=1
            shift
            ;;
        --help|-h)
            printUsage
            ;;
        -*)
            echo "Unknown option: $1" >&2
            printUsage
            ;;
        *)
            if [ -z "$TARGET" ]; then
                TARGET="$1"
            fi
            shift
            ;;
    esac
done

if [ -z "${TARGET}" ]; then
    echo "Error: missing SSH target."
    printUsage
fi

if [ $(id -u) -ne 0 ]; then
    echo "warning: Script is not running as root, might not work."
fi

if [ "${VERBOSE}" -eq 1 ]; then
    set -x
fi

LOCAL_TUN_IF="tun${LOCAL_TUN_IF_N}"
REMOTE_TUN_IF="tun${REMOTE_TUN_IF_N}"

echo "Depending on your ssh config, you may be prompted for a password multiple times. This includes during the cleanup for removing the server-side configuration."
ssh -S "${CONTROL_PATH}" -O exit "${TARGET}" 2>/dev/null || true

if [ -n "${REMOTE_IF_OVERRIDE}" ]; then
    REMOTE_IF="${REMOTE_IF_OVERRIDE}"
else
    REMOTE_IF=$(ssh -T "${TARGET}" "ip route show default | awk '/default/ {print \$5; exit}'")
fi

if [ -n "${LOCAL_IF_OVERRIDE}" ]; then
    DEF_IF="${LOCAL_IF_OVERRIDE}"
    DEF_GW=$(ip route show default | awk -v iface="${DEF_IF}" '$5 == iface {print $3; exit}')
else
    read DEF_GW DEF_IF < <(ip route show default | awk '/default/ {print $3, $5; exit}')
fi

echo "Local gateway: ${DEF_GW}"
echo "Local interface: ${DEF_IF}"
echo "Remote interface: ${REMOTE_IF}"

if [ "$(sysctl -n net.ipv6.conf.${DEF_IF}.disable_ipv6 2>/dev/null || echo 1)" = 0 ]; then
    echo "[local] warning: This script works for ipv4 only. Your network interface does not have ipv6 disabled. You can run the following to disable it if desired:"
    echo "[local] sysctl -w net.ipv6.conf.${DEF_IF}.disable_ipv6=1"
fi

ssh -S "${CONTROL_PATH}" -4 -T "${TARGET}" "bash -s" <<EOF
set -e
echo "[remote] Setting up tun interface"
ip tuntap add mode tun ${REMOTE_TUN_IF} 2>/dev/null || true
ip addr flush dev ${REMOTE_TUN_IF} || true
ip addr add ${REMOTE_TUN_IP} peer ${LOCAL_TUN_IP} dev ${REMOTE_TUN_IF}
ip link set ${REMOTE_TUN_IF} up

echo "[remote] Enabling IP forwarding and NAT"
sysctl -w net.ipv4.ip_forward=1 >/dev/null
sysctl -w net.ipv4.conf.${REMOTE_TUN_IF}.rp_filter=0 >/dev/null
iptables -P FORWARD ACCEPT
iptables -t nat -C POSTROUTING -o ${REMOTE_IF} -m comment --comment "ssh-vpn-nat" -j MASQUERADE 2>/dev/null || \
iptables -t nat -A POSTROUTING -o ${REMOTE_IF} -m comment --comment "ssh-vpn-nat" -j MASQUERADE

##uncomment if needed, only here for reference
##firewalld compatibility
##if command -v firewall-cmd >/dev/null 2>&1; then
##  echo "[remote] Configuring firewalld to trust ${REMOTE_TUN_IF}"
##  firewall-cmd --permanent --zone=trusted --add-interface=${REMOTE_TUN_IF} >/dev/null 2>&1 || true
##  firewall-cmd --reload >/dev/null 2>&1 || true
#fi
EOF

cleanup() {
    trap - EXIT INT TERM
    echo "Stopping VPN..."
    ip route del "${REMOTE_IP}"/32 via "${DEF_GW}" dev "${DEF_IF}" 2>/dev/null || true
    if [[ "${NO_ROUTE}" -eq 0 ]]; then
        ip route replace default via "${DEF_GW}" dev "${DEF_IF}" 2>/dev/null || true
    fi
    ip link set ${LOCAL_TUN_IF} down || true
    ip tuntap del mode tun ${LOCAL_TUN_IF} 2>/dev/null || true
    ip link del ${LOCAL_TUN_IF} 2>/dev/null || true
    echo "[local] Cleaned up."
    ssh -4 -S ${CONTROL_PATH} -T "${TARGET}" "bash -s" <<EOF
ip link set ${REMOTE_TUN_IF} down 2>/dev/null || true
ip tuntap del mode tun ${REMOTE_TUN_IF} 2>/dev/null || true
ip link del ${REMOTE_TUN_IF} 2>/dev/null || true
iptables -t nat -D POSTROUTING -o ${REMOTE_IF} -m comment --comment "ssh-vpn-nat" -j MASQUERADE 2>/dev/null || true
echo "[remote] Cleaned up"
EOF
    ssh -S "${CONTROL_PATH}" -O exit "${TARGET}" 2>/dev/null || true
}

trap cleanup EXIT INT TERM

echo "[local] Setting up tun interface"
ip tuntap add mode tun ${LOCAL_TUN_IF} 2>/dev/null || true
ip addr flush dev ${LOCAL_TUN_IF} || true
ip addr add ${LOCAL_TUN_IP} peer ${REMOTE_TUN_IP} dev ${LOCAL_TUN_IF}
ip link set ${LOCAL_TUN_IF} up
sysctl -w net.ipv4.conf.${LOCAL_TUN_IF}.rp_filter=0 >/dev/null

echo "[local] Establishing SSH tunnel"
ssh -S "${CONTROL_PATH}" -O exit "${TARGET}" 2>/dev/null || true
ssh -4 -S "${CONTROL_PATH}" -M -N -f -w ${LOCAL_TUN_IF_N}:${REMOTE_TUN_IF_N} "${TARGET}" true
for i in {1..20}; do
    if ip addr show ${LOCAL_TUN_IF} 2>/dev/null | grep -q "state UP" && ping -c1 -W1 "${REMOTE_TUN_IP}" &>/dev/null; then
        break
    fi
    sleep 0.5
    if [ $i -eq 20 ]; then
        echo "Tunnel interface could not be setup successfully. Run again with --verbose and good luck."
        exit 1
    fi
done

mapfile -t SSH_PIDS < <(pgrep -u "$(id -u)" ssh)

if [ ${#SSH_PIDS[@]} -eq 0 ]; then
    echo "No SSH processes found. Exiting."
    exit 1
fi

REMOTE_IP=""
for pid in "${SSH_PIDS[@]}"; do
    candidate=$(ss -tnp 2>/dev/null |
        awk -v pid="$pid" '$0 ~ pid && $5 ~ /:22$/ {split($5,a,":"); print a[1]}' |
        tail -n1)
    if [ -n "$candidate" ]; then
        REMOTE_IP="$candidate"
    fi
done

if [ -z "${REMOTE_IP}" ]; then
    echo "Could not detect remote IP for SSH connection. Exiting."
    exit 1
fi

ip route replace "${REMOTE_IP}"/32 via "${DEF_GW}" dev "${DEF_IF}" 2>/dev/null || true

if [[ "$NO_ROUTE" -eq 0 ]]; then
    ip route replace default via "${REMOTE_TUN_IP}" dev ${LOCAL_TUN_IF}
    echo "Tunnel UP. All traffic is being routed."
else
    echo "Tunnel UP. Default route unchanged.."
fi

echo "  - local: ${LOCAL_TUN_IP} on ${LOCAL_TUN_IF} remote: ${REMOTE_TUN_IP} on ${REMOTE_TUN_IF}"
echo "  - Remote Host: ${REMOTE_IP} (First SSH hop)"
echo "  - Target Host: ${TARGET}"

echo "Press Ctrl+C to stop the VPN."
while sleep 10; do :; done
