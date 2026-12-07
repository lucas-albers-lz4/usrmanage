# QEMU user-net lab (source from run-openwrt-*-qemu.sh).
#
# Recommended: default slirp + guest LAN DHCP + hostfwd:
#   -nic user,hostfwd=tcp:127.0.0.1:8080-:80,hostfwd=tcp:127.0.0.1:2222-:22
#   (image: network.lan.proto=dhcp via qemu-lab-prepare-image.sh)

: "${OWRT_LAB_NET_MODE:=dhcp}"
: "${OWRT_LAB_SUBNET:=172.30.77.0/24}"
: "${OWRT_LAB_IP:=172.30.77.1}"
: "${OWRT_LAB_HOST:=172.30.77.15}"
: "${OWRT_LAB_NETDEV_ID:=net0}"
: "${OWRT_HOSTFWD_BIND=127.0.0.1}"

qemu_lab_dhcp_start() {
	local guest_ip="$1"
	echo "${guest_ip%.*}.100"
}

qemu_lab_hostfwd_rule() {
	local proto="$1" host_port="$2" guest_port="$3" guest_addr=
	[[ "$OWRT_LAB_NET_MODE" != static ]] || guest_addr="$OWRT_LAB_IP"
	if [[ -n "$OWRT_HOSTFWD_BIND" ]]; then
		printf '%s:%s:%s-%s:%s' "$proto" "$OWRT_HOSTFWD_BIND" "$host_port" "$guest_addr" "$guest_port"
	else
		printf '%s::%s-%s:%s' "$proto" "$host_port" "$guest_addr" "$guest_port"
	fi
}

qemu_lab_hostfwd_pair() {
	local http_port="$1" ssh_port="$2"
	printf 'hostfwd=%s,hostfwd=%s' \
		"$(qemu_lab_hostfwd_rule tcp "$http_port" 80)" \
		"$(qemu_lab_hostfwd_rule tcp "$ssh_port" 22)"
}

qemu_lab_nic_user() {
	local http_port="$1" ssh_port="$2"
	if [[ "$OWRT_LAB_NET_MODE" == "dhcp" ]]; then
		printf 'user,%s' "$(qemu_lab_hostfwd_pair "$http_port" "$ssh_port")"
	else
		printf 'user,id=%s,net=%s,dhcpstart=%s,host=%s,%s' \
			"$OWRT_LAB_NETDEV_ID" "$OWRT_LAB_SUBNET" \
			"$(qemu_lab_dhcp_start "$OWRT_LAB_IP")" "$OWRT_LAB_HOST" \
			"$(qemu_lab_hostfwd_pair "$http_port" "$ssh_port")"
	fi
}
