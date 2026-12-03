#!/bin/bash
# Functional self-test of a running ClusterBox BMC, from a computer on its
# management network. Read-only: it changes no setting, restarts nothing,
# powers or resets no blade, never reads a blade's config space and
# installs nothing (mixtile-update runs only "check").
#
#   scripts/clusterbox/bmc-selftest.sh [SSH_HOST] [BMC_ADDR]
#
# SSH_HOST  ssh destination with passwordless "sudo -n" (default: clusterbox)
# BMC_ADDR  address of the web UI as seen from here (default: the HostName
#           of SSH_HOST)
#
# Prints one line per check (PASS / WARN / FAIL / INFO) and exits 1 when
# a check failed. Run it only while every blade is up: "nodectl status"
# is the only fabric access and it reads the switch, not the blades.

set -u
HOST=${1:-clusterbox}
ADDR=${2:-$(ssh -G "$HOST" 2>/dev/null | awk '$1 == "hostname" { print $2 }')}
pass=0 warn=0 fail=0

out() {
	case "$1" in
	PASS) pass=$((pass + 1)) ;;
	WARN) warn=$((warn + 1)) ;;
	FAIL) fail=$((fail + 1)) ;;
	esac
	printf '%-4s  %-28s %s\n' "$1" "$2" "$3"
}

# --- on the BMC ------------------------------------------------------------
# The remote part prints "STATUS|name|detail" lines.
remote=$(ssh -o ConnectTimeout=10 -o BatchMode=yes "$HOST" 'sudo -n sh -s' <<'EOF'
r() { echo "$1|$2|$3"; }
ok() { if [ "$1" = 0 ]; then r PASS "$2" "$3"; else r FAIL "$2" "$3"; fi; }
running() { ubus call service list "{\"name\":\"$1\"}" 2>/dev/null | grep -q '"running": true'; }

# Identity
. /etc/mixtile-release 2>/dev/null
r INFO firmware "${FIRMWARE_VERSION:-?} ${GIT_COMMIT:-?}"
r INFO openwrt "$(. /etc/openwrt_release; echo "$DISTRIB_RELEASE $DISTRIB_REVISION"), kernel $(uname -r)"
board=$(cat /tmp/sysinfo/board_name 2>/dev/null)
[ "$board" = cluster-box-control-V120 ] || [ "$board" = cluster-box-control ]; ok $? board "$board"

# Kernel and storage
n=$(dmesg | grep -ciE 'oops|kernel bug|call trace|panic|segfault')
ok "$n" kernel-log "oops/bug/trace lines: $n"
n=$(dmesg | grep -c 'msdc_track_cmd_data: cmd=18')
[ "$n" -le 5 ] && r PASS mmc-errors "cmd=18 read errors at boot: $n (a few are usual)" ||
	r WARN mmc-errors "cmd=18 read errors: $n"
grep -q ' /overlay .*rw' /proc/mounts; ok $? overlay "$(df -h /overlay | awk 'NR==2 { print $3" used of "$2 }')"
use=$(df /overlay | awk 'NR==2 { sub("%", "", $5); print $5 }')
[ "$use" -lt 80 ]; ok $? overlay-space "${use}% used"
for p in /dev/mtd0 /dev/mtd1 /dev/mtd2; do
	f=$(cat /sys/class/mtd/${p#/dev/}/flags 2>/dev/null)
	[ $(( ${f:-0} & 0x400 )) = 0 ]; ok $? "spi-${p#/dev/}-ro" "$(cat /sys/class/mtd/${p#/dev/}/name 2>/dev/null) flags=${f:-?} (read-only)"
done
mem=$(awk '/MemAvailable/ { print int($2 / 1024) }' /proc/meminfo)
[ "$mem" -gt 40 ]; ok $? memory "${mem} MB available"
r INFO load "$(cut -d' ' -f1-3 /proc/loadavg), up $(awk '{ print int($1 / 3600) }' /proc/uptime) h"

# Services
for s in dropbear uhttpd rpcd dnsmasq odhcpd sysntpd log cron ttyd nodectl-console clusterbox openvpn tailscale prometheus-node-exporter-lua; do
	[ -x /etc/init.d/$s ] || { r FAIL "svc-$s" "init script missing"; continue; }
	if /etc/init.d/$s enabled; then
		running "$s" && r PASS "svc-$s" running || {
			# Some only run when configured.
			case $s in openvpn|cron|clusterbox|nodectl-console) r INFO "svc-$s" "enabled, no instance (nothing configured)" ;;
			*) r FAIL "svc-$s" "enabled but not running" ;; esac; }
	else
		r INFO "svc-$s" disabled
	fi
done
nft list ruleset >/dev/null 2>&1 && n=$(nft list ruleset | grep -c masquerade) && [ "$n" -gt 0 ]
ok $? firewall-nat "fw4 loaded, masquerade rules: ${n:-0}"

# OpenMIOP (BMC side)
lsmod | grep -q '^omi_rc '; ok $? omi-rc "module loaded"
ip -4 addr show omi0 | grep -q '10.20.0.1/24'; ok $? omi0-addr "$(ip -4 -br addr show omi0 | awk '{ print $3 }')"
mtu=$(cat /sys/class/net/omi0/mtu); [ "$mtu" = 9000 ]; ok $? omi0-mtu "$mtu"
act=$(dmesg | grep -c 'omi0: node [0-9] active')
[ "$act" -ge 4 ]; ok $? omi0-nodes "nodes active since boot: $act"
st=$(ubus call nodectl status)
for i in 1 2 3 4; do
	blk=$(echo "$st" | jsonfilter -e "@.nodes[@.id=$i]")
	ip=$(echo "$blk" | jsonfilter -e '@.ipaddr')
	gen=$(echo "$blk" | jsonfilter -e '@.link_gen'); w=$(echo "$blk" | jsonfilter -e '@.link_width')
	mg=$(echo "$blk" | jsonfilter -e '@.link_max_gen'); mw=$(echo "$blk" | jsonfilter -e '@.link_max_width')
	reach=$(echo "$blk" | jsonfilter -e '@.reachable'); tty=$(echo "$blk" | jsonfilter -e '@.tty_present')
	[ "$(echo "$blk" | jsonfilter -e '@.power')" = true ]; ok $? "node$i-power" "on"
	if [ "$gen" = "$mg" ] && [ "$w" = "$mw" ]; then r PASS "node$i-link" "Gen$gen x$w"
	else r WARN "node$i-link" "Gen$gen x$w, capable Gen$mg x$mw"; fi
	[ "$reach" = true ]; ok $? "node$i-check" "$ip $(echo "$blk" | jsonfilter -e '@.check')"
	ping -q -c 3 -W 2 -I omi0 "$ip" >/dev/null 2>&1; ok $? "node$i-ping-omi0" "$ip"
	[ "$tty" = true ]; ok $? "node$i-console-tty" "$(echo "$blk" | jsonfilter -e '@.tty')"
	f=$(ls -t /overlay/log/nodectl/node$i/* 2>/dev/null | head -1)
	[ -n "$f" ]; ok $? "node$i-console-log" "${f:-no archive}"
done

# Fans, GPIO, LED
for c in 0 1; do
	d=/sys/class/pwm/pwmchip$c/pwm0
	if [ -r $d/duty_cycle ] && [ "$(cat $d/enable)" = 1 ]; then
		r PASS "fan$((c + 1))" "duty $(( $(cat $d/duty_cycle) * 100 / $(cat $d/period) ))%"
	else r FAIL "fan$((c + 1))" "pwm not enabled"; fi
done
for g in sel_pcie sel_i2c ext_en_power; do
	v=$(cat /sys/class/gpio/$g/value 2>/dev/null)
	[ -n "$v" ]; ok $? "gpio-$g" "value ${v:-?}"
done
[ "$(cat /sys/class/gpio/sel_pcie/value)" = 1 ]; ok $? oculink-mux "lane 0 on the MT7620A (1)"

# DHCP, DNS, time
uci show dhcp | grep -q "dhcp\..*\.interface='$(uci show network | sed -n "s/^network\.\([^.]*\)\.device='omi0'/\1/p" | head -1)'"
ok $? dhcp-omi0 "dhcp section on the omi0 interface"
nslookup openwrt.org 127.0.0.1 >/dev/null 2>&1; ok $? dns-local "resolver on 127.0.0.1"
nslookup openwrt.org 10.20.0.1 >/dev/null 2>&1; ok $? dns-blades "resolver on 10.20.0.1"
y=$(date -u +%Y); [ "$y" -ge 2026 ]; ok $? clock "$(date -u '+%F %TZ')"

# Logs and history
[ -s /overlay/log/messages ]; ok $? persistent-log "$(ls -l /overlay/log/messages | awk '{ print $5 }') bytes"
[ -s /overlay/log/clusterbox/availability ]; ok $? availability-log "/overlay/log/clusterbox/availability"
n=$(ubus call clusterbox history_list 2>/dev/null | grep -c '"id"')
[ "$n" -gt 0 ]; ok $? config-history "snapshots: $n"
sysupgrade -b /tmp/selftest-backup.tar.gz >/dev/null 2>&1 && tar tzf /tmp/selftest-backup.tar.gz >/dev/null 2>&1
ok $? config-backup "sysupgrade -b: $(tar tzf /tmp/selftest-backup.tar.gz 2>/dev/null | wc -l) files"
rm -f /tmp/selftest-backup.tar.gz

# rpcd backends of the web UI (read-only methods)
for m in "clusterbox topology" "clusterbox admin_get" "clusterbox fw_status" "clusterbox info_get" \
	"clusterbox availability" "clusterbox tailscale_status" "clusterbox ovpn_list" "clusterbox pkg_status" \
	"nodectl leases" "nodectl pubkey" "luci getFeatures" "system board"; do
	ubus call $m >/dev/null 2>&1; ok $? "rpc-$(echo "$m" | tr " " .)" ""
done

# Updates
mu=$(mixtile-update check 2>/dev/null)
s=$(echo "$mu" | jsonfilter -e '@.status'); v=$(echo "$mu" | jsonfilter -e '@.latest_version')
[ "$s" = ok ]; ok $? update-check "status ${s:-?}, latest ${v:-?}, update $(echo "$mu" | jsonfilter -e '@.update_available')"

# Security
[ "$(uci -q get dropbear.@dropbear[0].RootPasswordAuth)" = off ]; ok $? ssh-root-password "RootPasswordAuth off"
awk -F: '$2 == "" { e = 1 } END { exit e }' /etc/shadow; ok $? no-empty-passwords "/etc/shadow"
[ "$(uci -q get ttyd.@ttyd[0].command)" = /bin/login ]; ok $? terminal-login "ttyd 7681 asks for a login"
r INFO packages "$(apk list -I 2>/dev/null | wc -l) installed; $(for p in libopenssl3 libmbedtls21 dropbear dnsmasq busybox uhttpd sudo tailscale openvpn-mbedtls; do apk list -I 2>/dev/null | grep -o "^$p-[^ ]*" ; done | tr '\n' ' ')"
EOF
)
rc=$?
[ "$rc" = 0 ] || [ -n "$remote" ] || { out FAIL ssh "cannot run on $HOST (rc $rc)"; exit 1; }
out PASS ssh "$HOST"
while IFS='|' read -r s n d; do [ -n "$s" ] && out "$s" "$n" "$d"; done <<<"$remote"

# --- from this computer ----------------------------------------------------
code() { curl -sk -o /dev/null -m 10 -w '%{http_code}' "$1"; }
adm=$(ssh "$HOST" 'sudo -n ubus call clusterbox admin_get' 2>/dev/null)
hp=$(echo "$adm" | sed -n 's/.*"http_port": "\([0-9]*\)".*/\1/p'); hp=${hp:-80}
sp=$(echo "$adm" | sed -n 's/.*"https_port": "\([0-9]*\)".*/\1/p'); sp=${sp:-443}
c=$(code "http://$ADDR:$hp/"); [ "$c" = 200 ] && out PASS web-http "$ADDR:$hp $c" || out FAIL web-http "$ADDR:$hp $c"
c=$(code "https://$ADDR:$sp/"); [ "$c" = 200 ] && out PASS web-https "$ADDR:$sp $c" || out FAIL web-https "$ADDR:$sp $c"
t=$(curl -sk -m 10 "https://$ADDR:$sp/" | grep -o '<title>[^<]*' | head -1)
case "$t" in *ClusterBox*) out PASS web-ui "${t#<title>}" ;; *) out FAIL web-ui "title '${t#<title>}'" ;; esac
c=$(code "https://$ADDR:$sp/cgi-bin/luci/")
case "$c" in 200|403) out PASS luci "login page ($c)" ;; *) out FAIL luci "$c" ;; esac
j=$(curl -sk -m 10 "https://$ADDR:$sp/ubus" -d '{"jsonrpc":"2.0","id":1,"method":"call","params":["00000000000000000000000000000000","session","access",{}]}')
case "$j" in *'"result":[0'*) out PASS ubus-http "session access" ;; *) out FAIL ubus-http "$j" ;; esac
j=$(curl -sk -m 10 "https://$ADDR:$sp/ubus" -d '{"jsonrpc":"2.0","id":1,"method":"call","params":["00000000000000000000000000000000","nodectl","status",{}]}')
case "$j" in *'"result":[6'*|*'Access denied'*|*'"code":-32002'*) out PASS ubus-auth "nodectl refused without login" ;;
*'"nodes"'*) out FAIL ubus-auth "nodectl status answers without login" ;; *) out WARN ubus-auth "${j:0:80}" ;; esac
c=$(code "http://$ADDR:7681/"); [ "$c" = 200 ] && out PASS terminal "ttyd 7681 ($c)" || out WARN terminal "ttyd 7681 $c"
for p in 23 53 9100; do
	if timeout 3 bash -c ">/dev/tcp/$ADDR/$p" 2>/dev/null; then
		case $p in 53) out INFO "port-$p" "open (DNS on the management side)" ;;
		*) out WARN "port-$p" "open from here" ;; esac
	else out PASS "port-$p" "closed from here"; fi
done
# Forwarding to the blades (the route via the BMC on this computer, if any).
ip route get 10.20.0.1 2>/dev/null | grep -q " via " &&
	{ timeout 4 bash -c ">/dev/tcp/10.20.0.1/53" 2>/dev/null && out PASS route-omi0 "10.20.0.0/24 via the BMC" ||
	  out FAIL route-omi0 "10.20.0.1 not reachable"; }

echo "--"
echo "pass $pass, warn $warn, fail $fail"
[ "$fail" = 0 ]
