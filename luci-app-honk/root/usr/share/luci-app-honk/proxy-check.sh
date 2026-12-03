#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
# proxy-check.sh [flush-dns|matrix|<url>]
# Tests domestic and overseas connectivity concurrently for the Honk workspace topbar.

CONFIG="${HONK_CONFIG:-/etc/honk/config.dae}"
# The system resolver (dnsmasq) forwards to the upstream it was configured
# with, and that upstream can answer with a hijacked address. A probe that
# resolves through it reports a timeout for a site that is reachable, because
# the connection goes to an address that does not serve the site. The LAN
# clients do not see this: honk answers the DNS queries that leave the device
# with its own routing. The probe therefore asks honk for the address, through
# the dns.bind listener when the configuration names one and through a public
# resolver otherwise, which honk's transparent port 53 listener answers with
# the same routing.
DEFAULT_DNS_SERVER="${HONK_DNS_SERVER:-8.8.8.8:53}"
DNS_TIMEOUT="${HONK_DNS_TIMEOUT:-2}"

flush_dns() {
	killall -HUP dnsmasq 2>/dev/null || true
}

if [ "${1:-}" = "flush-dns" ]; then
	flush_dns
	exit 0
fi

# The dns block's bind endpoint as host:port. The core accepts a bare IP:port
# or a udp://, tcp:// or tcp+udp:// endpoint. The configuration file is read
# here: when the state database holds the effective revision the file can be
# older, and the public resolver gives the same answer either way.
dns_bind_endpoint() {
	[ -r "$CONFIG" ] || return 0
	awk '
		/^[[:space:]]*dns[[:space:]]*\{/ { indns = 1; next }
		indns && /^[[:space:]]*bind[[:space:]]*:/ {
			value = $0
			sub(/^[^:]*:[[:space:]]*/, "", value)
			gsub(/[\047"]/, "", value)
			sub(/[[:space:]]*(#.*)?$/, "", value)
			print value
			exit
		}
		indns && /^[[:space:]]*\}/ { indns = 0 }
	' "$CONFIG" 2>/dev/null |
		sed -e 's#^[A-Za-z+]*://##' -e 's#/.*$##' |
		awk -F: 'NF >= 2 && $2 ~ /^[0-9]+$/ { print $1 ":" $2 }'
}

# The server the probe asks.
dns_server() {
	local bind
	bind="$(dns_bind_endpoint)"
	if [ -n "$bind" ]; then
		printf '%s' "$bind"
		return 0
	fi
	printf '%s' "$DEFAULT_DNS_SERVER"
}

# The IPv4 addresses of a name, as the comma separated list curl --resolve
# takes. Empty when the query fails or the name has no address.
resolve_ipv4() {
	local name="$1" server="$2"
	command -v nslookup >/dev/null 2>&1 || return 0
	# The group keeps the shell from reporting the timeout it sends to
	# nslookup; the probe reads the addresses, not the noise.
	{
		timeout "$DNS_TIMEOUT" nslookup -type=A "$name" "$server" 2>/dev/null |
			awk '
				/^Name:/ { seen = 1; next }
				seen && /^Address:/ { print $2 }
			' |
			grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' |
			sort -u | tr '\n' ',' | sed -e 's/,$//'
	} 2>/dev/null
}

# The host and the port of a URL, as "host port".
url_host_port() {
	local rest host port
	rest="${1#*://}"
	host="${rest%%/*}"
	host="${host%%\?*}"
	port=""
	case "$host" in
		*:*)
			port="${host##*:}"
			host="${host%:*}"
			;;
	esac
	[ -n "$port" ] || case "$1" in
		https://*) port=443 ;;
		*) port=80 ;;
	esac
	printf '%s %s' "$host" "$port"
}

# The --resolve argument for a URL, empty when the name cannot be resolved.
resolve_for_url() {
	local host_port host port addresses
	host_port="$(url_host_port "$1")"
	host="${host_port% *}"
	port="${host_port#* }"
	[ -n "$host" ] || return 0
	case "$host" in
		*.*) : ;;
		*) return 0 ;;
	esac
	addresses="$(resolve_ipv4 "$host" "$(dns_server)")"
	[ -n "$addresses" ] || return 0
	printf '%s:%s:%s' "$host" "$port" "$addresses"
}

probe_once() {
	local url="$1" code="000" ms="0" ip="" out t ok="0" resolve
	if command -v curl >/dev/null 2>&1; then
		resolve="$(resolve_for_url "$url")"
		if [ -n "$resolve" ]; then
			out="$(curl -4 --noproxy '*' -sL --max-time 6 --connect-timeout 4 \
				--resolve "$resolve" \
				-o /dev/null -w '%{http_code} %{time_total} %{remote_ip}' "$url" 2>/dev/null)"
		else
			out="$(curl -4 -sL --max-time 6 --connect-timeout 4 \
				-o /dev/null -w '%{http_code} %{time_total} %{remote_ip}' "$url" 2>/dev/null)"
		fi
		code="$(printf '%s' "$out" | awk '{print $1}')"
		t="$(printf '%s' "$out" | awk '{print $2}')"
		ip="$(printf '%s' "$out" | awk '{print $3}')"
		[ -n "$code" ] || code="000"
		ms="$(awk -v x="${t:-0}" 'BEGIN{printf "%d", x*1000}')"
	else
		if wget -q -T 6 -O /dev/null "$url" 2>/dev/null; then code="204"; else code="000"; fi
	fi
	case "$code" in 200|204|301|302|304) ok="1" ;; esac
	printf '%s %s %s %s' "$ok" "$code" "$ms" "$ip"
}

probe_one() {
	local url="$1" res ok code ms ip
	res="$(probe_once "$url")"
	ok="$(printf '%s' "$res" | awk '{print $1}')"
	code="$(printf '%s' "$res" | awk '{print $2}')"
	ms="$(printf '%s' "$res" | awk '{print $3}')"
	ip="$(printf '%s' "$res" | awk '{print $4}')"
	if [ "$ok" = "0" ]; then
		case "$ip" in
			198.18.*|198.19.*)
				flush_dns
				sleep 1
				res="$(probe_once "$url")"
				ok="$(printf '%s' "$res" | awk '{print $1}')"
				code="$(printf '%s' "$res" | awk '{print $2}')"
				ms="$(printf '%s' "$res" | awk '{print $3}')"
				;;
		esac
	fi
	printf 'ok=%s code=%s ms=%s' "$ok" "$code" "$ms"
}

if [ "${1:-}" = "matrix" ]; then
	TMPDIR="$(mktemp -d /tmp/honk-probe.XXXXXX)"
	trap 'rm -rf "$TMPDIR"' EXIT INT TERM

	( printf 'id=bytedance %s\n' "$(probe_one 'https://www.bytedance.com')" > "$TMPDIR/1" ) &
	( printf 'id=youtube %s\n' "$(probe_one 'https://www.youtube.com/generate_204')" > "$TMPDIR/2" ) &
	wait
	cat "$TMPDIR/1" "$TMPDIR/2" 2>/dev/null
	exit 0
fi

printf '%s\n' "$(probe_one "${1:-https://www.youtube.com/generate_204}")"
