#!/usr/bin/env bash
# Network health check of the machine it runs on, DNS included. Read-only, no root.
#
#   nsa check                  # all checks
#   nsa check nas.example.com  # also resolve these names
#
# Order: links, gateway, internet by IP, DNS, HTTPS, Tailscale. The first layer that
# fails is usually the cause, and the last line names it.
# Exit code: 0 = no failure (warnings are allowed), 1 = a check failed, 2 = wrong usage.
#
# Needs ip, ping, curl and getent. Uses dig, resolvectl, iw, tailscale and jq if present.
set -uo pipefail
export LC_ALL=C

case "${1:-}" in
    -h|--help) sed -n '2,/^set /{/^set /d;s/^# \{0,1\}//;p}' "$0"; exit 0 ;;
    -*) echo "Unknown option: $1 (see --help)" >&2; exit 2 ;;
esac
extra_names=("$@")

TEST_NAMES=(example.com cloudflare.com)
PUBLIC_IPS=(1.1.1.1 9.9.9.9)
PUBLIC_DNS=9.9.9.9
SLOW_DNS_MS=200
SLOW_GATEWAY_MS=20
SLOW_INTERNET_MS=200

for tool in ip ping curl getent timeout; do
    command -v "$tool" >/dev/null || { echo "Missing command: $tool" >&2; exit 2; }
done
have() { command -v "$1" >/dev/null; }

red='' yellow='' green='' bold='' off=''
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    red=$'\e[31m' yellow=$'\e[33m' green=$'\e[32m' bold=$'\e[1m' off=$'\e[0m'
fi
failures=0 warnings=0 layer='' first_failure=''
section() { layer=$1; printf '\n%s%s%s\n' "$bold" "$1" "$off"; }
ok()   { printf '  %sOK%s    %s\n' "$green" "$off" "$*"; }
info() { printf '  --    %s\n' "$*"; }
warn() { printf '  %sWARN%s  %s\n' "$yellow" "$off" "$*"; warnings=$((warnings + 1)); }
fail() {
    printf '  %sFAIL%s  %s\n' "$red" "$off" "$*"
    failures=$((failures + 1))
    [ -n "$first_failure" ] || first_failure="$layer: $*"
}

# ping_stats <ping args>: sets loss (percent) and rtt (average ms, empty without a reply)
ping_stats() {
    local out
    out=$(ping -n -q -c 5 -i 0.2 -W 1 "$@" 2>/dev/null)
    loss=$(sed -nE 's/.* ([0-9.]+)% packet loss.*/\1/p' <<<"$out")
    loss=${loss:-100}
    rtt=$(sed -nE 's#^(rtt|round-trip).* = [0-9.]+/([0-9.]+)/.*#\2#p' <<<"$out")
}
tcp_open() { timeout 3 bash -c 'exec 3<>"/dev/tcp/$1/$2"' _ "$1" "$2" 2>/dev/null; }

# dns_query <server> <name> [dig options]: sets status, answer and ms.
# status is the DNS reply code, or "no reply".
dns_query() {
    local server=$1 name=$2 out
    shift 2
    out=$(dig "@$server" "$name" +tries=2 +time=2 "$@" 2>/dev/null)
    status=$(sed -nE 's/.*status: ([A-Z]+),.*/\1/p' <<<"$out" | head -1)
    status=${status:-no reply}
    ms=$(sed -nE 's/^;; Query time: ([0-9]+) msec.*/\1/p' <<<"$out" | head -1)
    answer=$(awk '!/^;/ && $4 == "A" {print $5; exit}' <<<"$out")
}

printf '%sNetwork check: %s, %s%s\n' "$bold" "$(uname -n)" "$(date '+%F %T %Z')" "$off"

# ---------------------------------------------------------------- links
section "Links"
default_devs=$( { ip -4 route show default; ip -6 route show default; } 2>/dev/null |
    sed -nE 's/.* dev ([^ ]+).*/\1/p' | sort -u)
usable=0
for path in /sys/class/net/*; do
    dev=${path##*/}
    # Real network cards, plus whatever carries a default route (container, VPN).
    [ -e "$path/device" ] || grep -qxF -- "$dev" <<<"$default_devs" || continue
    # carrier is not readable when the interface is off
    if [ "$(cat "$path/carrier" 2>/dev/null)" != 1 ]; then
        info "$dev: no link"
        continue
    fi
    addrs=$(ip -o addr show dev "$dev" scope global | awk '{print $4}' | paste -sd' ')
    if [ -z "$addrs" ]; then
        if [ -e "$path/master" ]; then info "$dev: link up, member of $(basename "$(readlink "$path/master")")"
        else warn "$dev: link up, but no IP address"; fi
        continue
    fi
    usable=$((usable + 1))
    detail=''
    speed=$(cat "$path/speed" 2>/dev/null)
    [ "${speed:-0}" -gt 0 ] 2>/dev/null && detail=", $speed Mb/s"
    if [ -d "$path/wireless" ] && have iw; then
        signal=$(iw dev "$dev" link 2>/dev/null | sed -nE 's/.*signal: (-?[0-9]+) dBm.*/\1/p')
        [ -n "$signal" ] && detail+=", signal $signal dBm"
        [ -n "$signal" ] && [ "$signal" -lt -75 ] && warn "$dev: weak Wi-Fi signal ($signal dBm)"
    fi
    ok "$dev: $addrs$detail"
    s=$path/statistics
    errors=$(( $(cat "$s/rx_errors") + $(cat "$s/tx_errors") ))
    packets=$(( $(cat "$s/rx_packets") + $(cat "$s/tx_packets") ))
    [ "$errors" -gt 0 ] && [ $((errors * 1000)) -gt "$packets" ] &&
        warn "$dev: $errors errors in $packets packets since the interface came up"
done
[ "$usable" -gt 0 ] || fail "no interface has a link and an IP address"

# ---------------------------------------------------------------- gateway
section "Gateway"
routes=$(ip -4 route show default)
if [ -z "$routes" ]; then
    fail "no IPv4 default route"
else
    while read -r route; do
        gw=$(sed -nE 's/.* via ([0-9.]+).*/\1/p' <<<"$route")
        dev=$(sed -nE 's/.* dev ([^ ]+).*/\1/p' <<<"$route")
        [ -n "$gw" ] || { info "default route on $dev has no gateway address"; continue; }
        ping_stats -I "$dev" "$gw"
        if [ -z "$rtt" ]; then
            # ping -I <device> takes replies from that device only, ping -I <address> from
            # any. Only the second works: the gateway sends the replies to another card.
            src=$(ip -4 -o addr show dev "$dev" scope global | awk 'NR == 1 {sub("/.*", "", $4); print $4}')
            [ -n "$src" ] && ping_stats -I "$src" "$gw"
            if [ -n "$rtt" ]; then
                warn "$gw on $dev: replies to $src come back on another interface ($loss% loss, $rtt ms)." \
                    "Two interfaces in one subnet cause this"
            # Some gateways drop ping. A known MAC address shows that it is there.
            elif ip neigh show "$gw" dev "$dev" | grep -qE 'REACHABLE|DELAY|PROBE'; then
                warn "$gw on $dev does not answer ping, but it answers ARP"
            else
                fail "$gw on $dev does not answer"
            fi
        elif [ "$loss" != 0 ]; then warn "$gw on $dev: $loss% packet loss, $rtt ms"
        elif [ "${rtt%.*}" -ge "$SLOW_GATEWAY_MS" ]; then warn "$gw on $dev: slow, $rtt ms"
        else ok "$gw on $dev: 0% loss, $rtt ms"
        fi
    done <<<"$routes"
fi

# ---------------------------------------------------------------- internet
section "Internet by IP address (no DNS)"
reached=0
for ip in "${PUBLIC_IPS[@]}"; do
    ping_stats "$ip"
    if [ -n "$rtt" ]; then
        reached=1
        if [ "$loss" != 0 ]; then warn "$ip: $loss% packet loss, $rtt ms"
        elif [ "${rtt%.*}" -ge "$SLOW_INTERNET_MS" ]; then warn "$ip: slow, $rtt ms"
        else ok "$ip: 0% loss, $rtt ms"; fi
    elif tcp_open "$ip" 443; then reached=1; warn "$ip does not answer ping, but TCP port 443 is open"
    else warn "$ip does not answer ping or TCP port 443"
    fi
done
if [ "$reached" = 0 ]; then
    fail "no internet access by IP address"
elif ping -n -q -c 2 -W 2 -M do -s 1472 "${PUBLIC_IPS[0]}" >/dev/null 2>&1; then
    ok "MTU: 1500-byte packets pass"
else
    info "MTU: 1500-byte packets do not pass (normal on a VPN, PPPoE or LTE)"
fi
if [ -n "$(ip -6 route show default 2>/dev/null)" ]; then
    ping_stats -6 2606:4700:4700::1111
    if [ -n "$rtt" ]; then ok "IPv6: $loss% loss, $rtt ms"
    else warn "IPv6 has a default route, but no internet access"; fi
else
    info "IPv6: no default route"
fi

# ---------------------------------------------------------------- DNS
section "DNS"
# What programs get: the full system path (nsswitch, systemd-resolved, resolv.conf).
for name in "${TEST_NAMES[@]}" ${extra_names[@]+"${extra_names[@]}"}; do
    start=$(date +%s%N)
    addr=$(timeout 10 getent ahosts "$name" | awk 'NR == 1 {print $1}')
    took=$(( ($(date +%s%N) - start) / 1000000 ))
    if [ -n "$addr" ] && [ "$took" -ge "$SLOW_DNS_MS" ]; then warn "system resolver: $name -> $addr, slow, $took ms"
    elif [ -n "$addr" ]; then ok "system resolver: $name -> $addr, $took ms"
    else fail "system resolver: $name does not resolve ($took ms)"; fi
done

if ! have dig; then
    warn "dig is not installed: the DNS servers were not tested one by one"
else
    # Lines of "server<TAB>source<TAB>domain". A domain means a split-DNS server, which
    # has to answer only for that domain.
    servers=$(
        if have resolvectl && resolvectl dns >/dev/null 2>&1; then
            while IFS= read -r line; do
                label=${line%%:*} list=${line#*:}
                dev=$(sed -nE 's/^Link [0-9]+ \((.*)\)$/\1/p' <<<"$label")
                domain=''
                if [ -n "$dev" ] && resolvectl default-route "$dev" 2>/dev/null | grep -q ': no$'; then
                    domain=$(resolvectl domain "$dev" 2>/dev/null | awk 'NR == 1 {sub(/^[^:]*: */, ""); print $1}')
                    domain=${domain#\~}
                    [ -n "$domain" ] || continue   # never asked
                fi
                for server in $list; do
                    printf '%s\t%s\t%s\n' "${server%%#*}" "${dev:-global}" "$domain"
                done
            done < <(resolvectl dns)
        fi
        awk '$1 == "nameserver" {print $2 "\tresolv.conf\t"}' /etc/resolv.conf 2>/dev/null
    )
    # One line per server and domain, first source wins.
    servers=$(awk -F'\t' 'NF && !seen[$1 FS $3]++' <<<"$servers")
    [ -n "$servers" ] || fail "no DNS server is configured"

    main_servers=()
    while IFS=$'\t' read -r server source domain; do
        [ -n "$server" ] || continue
        if [ -n "$domain" ]; then
            dns_query "$server" "$domain"
            case $status in
                NOERROR|NXDOMAIN) ok "server $server ($source), only for $domain: $ms ms" ;;
                *) fail "server $server ($source), only for $domain: $status" ;;
            esac
            continue
        fi
        main_servers+=("$server")
        dns_query "$server" "${TEST_NAMES[0]}"
        if [ "$status" != NOERROR ] || [ -z "$answer" ]; then
            fail "server $server ($source): $status for ${TEST_NAMES[0]}"
            continue
        fi
        if [ "$ms" -ge "$SLOW_DNS_MS" ]; then warn "server $server ($source): slow, $ms ms"
        else ok "server $server ($source): $ms ms"; fi
        # Large answers need TCP.
        dns_query "$server" "${TEST_NAMES[0]}" +tcp
        [ "$status" = NOERROR ] || warn "server $server: UDP works, but TCP gives: $status"
    done <<<"$servers"

    # A fault here too points to the internet line, not to the configured servers.
    dns_query "$PUBLIC_DNS" "${TEST_NAMES[0]}"
    if [ "$status" = NOERROR ]; then ok "public server $PUBLIC_DNS (comparison): $ms ms"
    else info "public server $PUBLIC_DNS (comparison): $status (port 53 can be blocked here)"; fi

    if [ "${#main_servers[@]}" -gt 0 ]; then
        # .invalid never exists (RFC 6761): an address means that the server fakes answers.
        dns_query "${main_servers[0]}" "nsa-check-$RANDOM.invalid"
        if [ "$status" = NXDOMAIN ]; then ok "a name that does not exist gives NXDOMAIN"
        elif [ -n "$answer" ]; then warn "a name that does not exist gives $answer: the server fakes answers"
        else warn "a name that does not exist gives: $status (expected NXDOMAIN)"; fi

        # This zone has a bad signature on purpose: SERVFAIL normally, an answer with +cd.
        dns_query "${main_servers[0]}" dnssec-failed.org
        if [ "$status" = SERVFAIL ]; then
            dns_query "${main_servers[0]}" dnssec-failed.org +cd
            if [ "$status" = NOERROR ]; then ok "DNSSEC: ${main_servers[0]} rejects a bad signature"
            else info "DNSSEC: no result, the test zone gives $status"; fi
        elif [ "$status" = NOERROR ]; then info "DNSSEC: ${main_servers[0]} does not validate"
        else info "DNSSEC: no result, the test zone gives $status"; fi
    fi
fi

# ---------------------------------------------------------------- HTTPS
section "Web"
# This URL gives 204 and no content. A login page (captive portal) gives something else.
code=$(curl -s -o /dev/null -m 8 -w '%{http_code}' http://www.gstatic.com/generate_204)
case $code in
    204) ok "HTTP: no login page (captive portal) in the path" ;;
    000) fail "HTTP: no connection to www.gstatic.com" ;;
    *) warn "HTTP: status $code, expected 204. A login page (captive portal) can be in the path" ;;
esac
if out=$(curl -sS -o /dev/null -m 8 -w '%{http_code} %{time_total}' https://www.cloudflare.com/cdn-cgi/trace 2>&1); then
    ok "HTTPS: www.cloudflare.com, status ${out% *}, ${out#* } s"
else
    fail "HTTPS: www.cloudflare.com: $(grep -m1 '^curl:' <<<"$out")"
fi

# ---------------------------------------------------------------- Tailscale
if have tailscale && have jq; then
    section "Tailscale"
    if ! ts=$(timeout 5 tailscale status --json 2>/dev/null) || [ -z "$ts" ]; then
        warn "tailscaled does not answer"
    else
        state=$(jq -r '.BackendState' <<<"$ts")
        if [ "$state" = Running ]; then
            ok "running, $(jq '[.Peer[]? | select(.Online)] | length' <<<"$ts") of $(jq '.Peer // {} | length' <<<"$ts") peers online"
        else
            warn "state: $state"
        fi
        while IFS= read -r line; do
            [ -n "$line" ] && warn "$line"
        done < <(jq -r '.Health[]? | gsub("\n"; " ")' <<<"$ts")
    fi
fi

# ---------------------------------------------------------------- verdict
echo
if [ "$failures" -gt 0 ]; then
    printf '%sRESULT: %d failed, %d warnings.%s First failure: %s\n' "$bold$red" "$failures" "$warnings" "$off" "$first_failure"
    exit 1
fi
printf '%sRESULT: healthy, %d warnings.%s\n' "$bold$green" "$warnings" "$off"
