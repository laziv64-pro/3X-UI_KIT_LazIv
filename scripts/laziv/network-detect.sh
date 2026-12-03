#!/usr/bin/env bash
# Read-only IPv4/IPv6 and NAT diagnostics for the optional LazIv cascade.
# This script does not change routes, firewall rules, addresses, or services.
set -Eeuo pipefail
export LC_ALL=C

usage() {
  cat <<'USAGE'
Сетевая диагностика LazIv (только чтение)

Использование:
  network-detect.sh [--role ROLE] [--json] [--no-public-check]

Роль (только метка отчёта, конфигурацию не меняет):
  unassigned | single | ru-entry | eu-exit | relay

По умолчанию проверяется исходящий IPv4/IPv6 с помощью публичного сервиса
определения IP. Для режима без внешних запросов используйте --no-public-check.
Отчёт не подтверждает входящую доступность портов и не выполняет NAT traversal.
USAGE
}

ROLE=unassigned
FORMAT=text
PUBLIC_CHECK=yes

while (($#)); do
  case "$1" in
    --role)
      (($# >= 2)) || { echo "Для --role нужно значение." >&2; exit 2; }
      ROLE=$2
      shift 2
      ;;
    --json)
      FORMAT=json
      shift
      ;;
    --no-public-check)
      PUBLIC_CHECK=no
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Неизвестный параметр: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$ROLE" in
  unassigned|single|ru-entry|eu-exit|relay) ;;
  *) echo "Недопустимая роль: $ROLE" >&2; exit 2 ;;
esac

command -v ip >/dev/null 2>&1 || { echo "Не найдена команда ip (пакет iproute2)." >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "Нужен python3 для проверки адресов и формирования отчёта." >&2; exit 1; }

default4=$(ip -4 route show default 2>/dev/null | head -n 1 || true)
default6=$(ip -6 route show default 2>/dev/null | head -n 1 || true)
route4=$(ip -4 route get 1.1.1.1 2>/dev/null | head -n 1 || true)
route6=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | head -n 1 || true)
addr4=$(ip -o -4 addr show scope global 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="inet") {split($(i+1),a,"/"); print a[1]}}' | sort -u || true)
addr6=$(ip -o -6 addr show scope global 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="inet6") {split($(i+1),a,"/"); print a[1]}}' | sort -u || true)

route_field() {
  local field=$1 line=$2
  awk -v key="$field" '{for (i=1;i<NF;i++) if ($i==key) {print $(i+1); exit}}' <<<"$line"
}
default4_dev=$(route_field dev "$default4")
route4_dev=$(route_field dev "$route4")
route4_src=$(route_field src "$route4")
default6_dev=$(route_field dev "$default6")
route6_dev=$(route_field dev "$route6")
route6_src=$(route_field src "$route6")

valid_ip() {
  python3 - "$1" "$2" <<'PY' >/dev/null 2>&1
import ipaddress
import sys
try:
    address = ipaddress.ip_address(sys.argv[1])
    raise SystemExit(0 if address.version == int(sys.argv[2]) else 1)
except ValueError:
    raise SystemExit(1)
PY
}

probe_public() {
  local family=$1 url value
  local -a urls
  if [[ $family == 4 ]]; then
    urls=(https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip)
  else
    urls=(https://api6.ipify.org https://ipv6.icanhazip.com https://ifconfig.co/ip)
  fi
  for url in "${urls[@]}"; do
    value=$(curl "-$family" -fsS --connect-timeout 3 --max-time 6 --noproxy '*' "$url" 2>/dev/null | tr -d '[:space:]') || true
    if [[ -n $value ]] && valid_ip "$value" "$family"; then
      printf '%s' "$value"
      return 0
    fi
  done
  return 1
}

public4=
public6=
probe4=skipped
probe6=skipped
if [[ $PUBLIC_CHECK == yes ]]; then
  probe4=unavailable
  probe6=unavailable
  if [[ -n ${KIT_NET_PUBLIC_IPV4:-} ]] && valid_ip "$KIT_NET_PUBLIC_IPV4" 4; then
    public4=$KIT_NET_PUBLIC_IPV4
    probe4=available
  else
    public4=$(probe_public 4 || true)
    [[ -n $public4 ]] && probe4=available
  fi
  if [[ -n ${KIT_NET_PUBLIC_IPV6:-} ]] && valid_ip "$KIT_NET_PUBLIC_IPV6" 6; then
    public6=$KIT_NET_PUBLIC_IPV6
    probe6=available
  else
    public6=$(probe_public 6 || true)
    [[ -n $public6 ]] && probe6=available
  fi
fi

HOST_NAME=$(hostname 2>/dev/null || echo unknown)
OBSERVED_AT=$(date -u '+%Y-%m-%dT%H:%M:%SZ')

python3 - "$FORMAT" "$ROLE" "$HOST_NAME" "$OBSERVED_AT" \
  "$default4" "$default4_dev" "$route4" "$route4_dev" "$route4_src" "$addr4" "$public4" "$probe4" \
  "$default6" "$default6_dev" "$route6" "$route6_dev" "$route6_src" "$addr6" "$public6" "$probe6" <<'PY'
import ipaddress
import json
import sys

(_, output_format, role, hostname, observed_at,
 default4, default4_dev, route4, route4_dev, src4, raw4, public4, probe4,
 default6, default6_dev, route6, route6_dev, src6, raw6, public6, probe6) = sys.argv

def addresses(raw):
    return sorted({item for item in raw.splitlines() if item})

def family_report(version, default_route, default_device, route, route_device, source, raw_addresses, public, probe):
    local = addresses(raw_addresses)
    matched = ((public == source) if source else (public in local)) if public else None
    source_is_cgnat = False
    source_is_private = False
    if source:
        try:
            parsed = ipaddress.ip_address(source)
            if version == 4:
                source_is_cgnat = parsed in ipaddress.ip_network("100.64.0.0/10")
                source_is_private = any(parsed in ipaddress.ip_network(network) for network in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))
            else:
                source_is_private = parsed in ipaddress.ip_network("fc00::/7") or parsed.is_link_local
        except ValueError:
            pass
    suspected = bool(public and source and matched is False)
    if probe == "skipped":
        assessment = "not_checked"
    elif not public:
        assessment = "no_public_egress_observed"
    elif matched:
        assessment = "public_address_matches_interface"
    elif suspected:
        if source_is_cgnat:
            assessment = "cgnat_or_provider_nat_suspected"
        elif source_is_private:
            assessment = "private_network_nat_suspected"
        else:
            assessment = "upstream_address_translation_suspected"
    else:
        assessment = "comparison_inconclusive"
    return {
        "version": version,
        "probe": probe,
        "public_egress_address": public or None,
        "default_route_observed": bool(default_route),
        "route_to_probe_observed": bool(route),
        "default_interface": default_device or None,
        "route_to_probe_interface": route_device or None,
        "route_source_address": source or None,
        "global_scope_interface_addresses": local,
        "public_address_matches_interface": matched,
        "address_translation_suspected": suspected,
        "source_is_cgnat_range": source_is_cgnat,
        "assessment": assessment,
    }

ipv4 = family_report(4, default4, default4_dev, route4, route4_dev, src4, raw4, public4, probe4)
ipv6 = family_report(6, default6, default6_dev, route6, route6_dev, src6, raw6, public6, probe6)

suspected = [item["version"] for item in (ipv4, ipv6) if item["address_translation_suspected"]]
matched = [item["version"] for item in (ipv4, ipv6) if item["public_address_matches_interface"] is True]
attempted = [item for item in (ipv4, ipv6) if item["probe"] != "skipped"]
available = [item for item in attempted if item["public_egress_address"]]
if not attempted:
    nat_assessment = "not_assessed"
elif not available:
    nat_assessment = "no_public_egress_observed"
elif suspected and matched:
    nat_assessment = "mixed_direct_and_translated_families"
elif suspected:
    nat_assessment = "address_translation_likely"
elif matched:
    nat_assessment = "public_address_matches_local_interface"
else:
    nat_assessment = "inconclusive"

report = {
    "schema_version": 1,
    "observed_at": observed_at,
    "hostname": hostname,
    "role_label": role,
    "ipv4": ipv4,
    "ipv6": ipv6,
    "nat_assessment": nat_assessment,
    "inbound_reachability": "not_tested",
    "configuration_changed": False,
    "notes": [
        "Address comparison is an indication, not proof of NAT; upstream 1:1 NAT, provider routing, or egress proxies can produce the same result.",
        "Inbound reachability and port forwarding are not tested by this diagnostic.",
        "A public IPv6 address or an observed egress address does not prove that the peer can initiate a connection to this host.",
    ],
}

if output_format == "json":
    print(json.dumps(report, ensure_ascii=False, sort_keys=True, indent=2))
else:
    print("Сетевая диагностика LazIv (только чтение)")
    print(f"Узел: {hostname} | метка роли: {role} | UTC: {observed_at}")
    for label, item in (("IPv4", ipv4), ("IPv6", ipv6)):
        print(f"\n{label}:")
        print(f"  Default route: {'есть' if item['default_route_observed'] else 'не обнаружен'}"
              f" | интерфейс: {item['default_interface'] or '—'}")
        print(f"  Маршрут к контрольному адресу: {'есть' if item['route_to_probe_observed'] else 'нет'}"
              f" | интерфейс: {item['route_to_probe_interface'] or '—'}"
              f" | source: {item['route_source_address'] or '—'}")
        print(f"  Внешний адрес: {item['public_egress_address'] or 'не определён'}"
              f" | проверка: {item['probe']}")
        print(f"  Адреса интерфейсов: {', '.join(item['global_scope_interface_addresses']) or '—'}")
        print(f"  Оценка: {item['assessment']}")
    print(f"\nОбщая оценка NAT/трансляции: {nat_assessment}")
    print("Входящая доступность: не проверялась.")
    print("Изменения конфигурации: нет.")
PY
