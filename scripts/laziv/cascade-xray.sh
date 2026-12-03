#!/usr/bin/env bash
# Configure the optional VLESS/REALITY RU<->EU inter-server transport.
# Local Xray template updates are additive; no user-routing rules are installed.
set -Eeuo pipefail
export LC_ALL=C.UTF-8

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
BUILDER="$HERE/xray-cascade-config.py"
XUI_ENV=/etc/x-ui/install-result.env
KIT_ENV=/etc/kit/kit.env
PAIR_DEFAULT=/etc/kit/cascade/eu-peer.json
REMARK="LazIv RU-EU"
XRAY_PIN="v26.6.27"
declare -A XRAY_PIN_SHA256=(
  [64]=b3e5902d06d6282fe53cfa2fc426058b9aeaa429b2c812e20887cd47f26d08bf
  [arm64-v8a]=13a251379bea366c2cf10363ad71e75734193d401f26f518bf0c25e5c8f8c931
)
XRAY_PIN_MIRRORS=("https://github.com" "https://ghfast.top/https://github.com")
TRANSPORT_TAG="laziv-eu-transport"
CLEANUP_PATH=""
CLEANUP_FILE=""
cleanup_temporary_files() {
  [[ -z $CLEANUP_FILE ]] || rm -f -- "$CLEANUP_FILE"
  [[ -z $CLEANUP_PATH ]] || rm -rf -- "$CLEANUP_PATH"
}
trap cleanup_temporary_files EXIT

say() { printf '==> %s\n' "$*"; }
warn() { printf '!  %s\n' "$*" >&2; }
die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
VLESS/Xray inter-server transport for LazIv

EU server:
  cascade-xray.sh server [--port PORT] [--public-port PORT]
    [--ipv4 ADDRESS] [--ipv6 ADDRESS] [--sni NAME --target HOST:PORT]
    [--peer-file PATH] [--open-firewall]

RU server:
  cascade-xray.sh client --peer-file PATH [--probe-url HTTPS_URL] [--probe-interval 30s] [--no-test]

Bootstrap (Debian 13 only):
  cascade-xray.sh bootstrap [--yes]

Check:
  cascade-xray.sh verify-xray  # проверить запущенное ядро Xray
  cascade-xray.sh test         # проверить межсерверные VLESS outbounds

Bootstrap checks Debian 13, installs required tools, and, when the panel is
absent, asks before delegating to the repository's supported installer with
minimal REALITY protocol and without changing UFW. This installs the KIT base
stack as well as 3X-UI; it does not configure the RU-EU cascade.

Server creates a VLESS + REALITY + Vision inbound and a root-only peer bundle.
By default, the server reuses the SNI and REALITY target from an existing
VLESS/REALITY inbound. Set both --sni and --target to use a dedicated pair.
Client adds the IPv6-first / IPv4-fallback transport to the Xray template.
Neither command adds routing rules for user traffic.
For NAT, provide public endpoint addresses and configure the provider firewall
and port forwarding separately. Local UFW is changed only with --open-firewall.
USAGE
}

require_root() {
  [[ $EUID -eq 0 ]] || die "Запустите от root."
  local command_name
  for command_name in jq curl python3 openssl ss ip getent; do
    command -v "$command_name" >/dev/null 2>&1 || die "Не найдена команда $command_name."
  done
  [[ -r $BUILDER ]] || die "Не найден или недоступен для чтения генератор $BUILDER."
}

bootstrap_confirm() {
  local answer
  if [[ -t 0 ]]; then
    printf 'Установить 3X-UI KIT (минимальный REALITY, без изменения UFW)? [y/N] ' >/dev/tty
    IFS= read -r answer </dev/tty || answer=''
    [[ $answer =~ ^([yY]|[yY][eE][sS]|[дД]|[дД]а)$ ]] || die "Установка отменена; сервер не изменён."
  else
    die "Нет интерактивного терминала. Для осознанного запуска используйте bootstrap --yes."
  fi
}

cmd_bootstrap() {
  local auto_yes=no os_id os_version arch package
  local -a missing=()
  while (($#)); do
    case "$1" in
      --yes) auto_yes=yes; shift ;;
      -h|--help) usage; return 0 ;;
      *) die "Неизвестный параметр bootstrap: $1" ;;
    esac
  done
  [[ $EUID -eq 0 ]] || die "Запустите bootstrap от root."
  [[ -r /etc/os-release ]] || die "Не найден /etc/os-release; требуется Debian 13."
  # shellcheck disable=SC1091
  . /etc/os-release
  os_id=${ID:-}
  os_version=${VERSION_ID:-}
  [[ $os_id == debian && $os_version == 13 ]] || die "Поддерживается только Debian 13 (Trixie); обнаружено: ${PRETTY_NAME:-неизвестно}."
  arch=$(dpkg --print-architecture 2>/dev/null || true)
  [[ $arch == amd64 || $arch == arm64 ]] || die "Поддерживаются только архитектуры amd64 и arm64; обнаружено: ${arch:-неизвестно}."
  command -v systemctl >/dev/null 2>&1 || die "Для Debian 13 требуется systemd."
  local systemd_version
  systemd_version=$(systemctl --version 2>/dev/null | awk 'NR == 1 {print $2}')
  [[ $systemd_version =~ ^[0-9]+$ ]] && ((systemd_version >= 247)) || die "Нужен systemd версии 247 или новее."

  for package in jq curl python3 openssl iproute2 unzip; do
    case "$package" in
      iproute2) command -v ip >/dev/null 2>&1 && command -v ss >/dev/null 2>&1 && continue ;;
      *) command -v "$package" >/dev/null 2>&1 && continue ;;
    esac
    missing+=("$package")
  done
  if ((${#missing[@]})); then
    say "Устанавливаю системные зависимости: ${missing[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y --no-install-recommends "${missing[@]}"
  fi

  if [[ -f $XUI_ENV && -x /usr/local/x-ui/x-ui ]]; then
    systemctl is-active --quiet x-ui || die "3X-UI найдена, но x-ui.service не активна. Сначала восстановите панель; bootstrap не переустанавливает её."
    say "3X-UI KIT уже установлена; повторной установки не будет."
    load_panel
    install_pinned_xray
    verify_xray_core
    return 0
  fi
  if [[ -e /usr/local/x-ui || -e $XUI_ENV ]]; then
    die "Обнаружена частичная или сторонняя установка 3X-UI. Не трогаю её автоматически; сначала проверьте /usr/local/x-ui и $XUI_ENV."
  fi

  if [[ $auto_yes == no ]]; then bootstrap_confirm; fi
  local installer="$HERE/../3x-ui.sh"
  [[ -x $installer || -r $installer ]] || die "Не найден штатный установщик $installer."
  say "Запускаю штатный установщик KIT: minimal REALITY, UFW не изменяется."
  bash "$installer" --protocols minimal --no-ufw -y
  [[ -f $XUI_ENV && -x /usr/local/x-ui/x-ui ]] || die "Установщик завершился, но файлы 3X-UI не обнаружены."
  systemctl is-active --quiet x-ui || die "3X-UI установлена, но x-ui.service не активна."
  load_panel
  verify_xray_core
  say "Базовая установка и проверка Xray завершены. Межсерверный inbound/outbound ещё не настроен."
}
load_panel() {
  [[ -r $XUI_ENV ]] || die "Нет $XUI_ENV. Сначала установите 3X-UI."
  # shellcheck disable=SC1090
  . "$XUI_ENV"
  if [[ -r $KIT_ENV ]]; then
    # shellcheck disable=SC1090
    . "$KIT_ENV"
  fi
  [[ ${XUI_PANEL_PORT-} =~ ^[0-9]{1,5}$ ]] || die "Нет корректного XUI_PANEL_PORT."
  [[ ${XUI_API_TOKEN-} =~ ^[A-Za-z0-9._+/=-]{16,200}$ ]] || die "Нет корректного XUI_API_TOKEN."
  local base_path=${XUI_WEB_BASE_PATH-}
  base_path=${base_path#/}; base_path=${base_path%/}
  local suffix=""
  [[ -z $base_path ]] || suffix="/$base_path"
  local scheme
  for scheme in https http; do
    API="$scheme://127.0.0.1:$XUI_PANEL_PORT$suffix/panel/api"
    if curl -fsSk -m 5 -o /dev/null -H @<(printf 'Authorization: Bearer %s\n' "$XUI_API_TOKEN") \
      "$API/server/getNewUUID" 2>/dev/null; then return 0; fi
  done
  die "Локальная API 3X-UI не отвечает. Проверьте x-ui.service и токен."
}

install_pinned_xray() {
  local d zip_arch bin_arch want got base bin version old pid attempt
  case "$(uname -m)" in
    x86_64|amd64) zip_arch=64; bin_arch=amd64 ;;
    aarch64|arm64) zip_arch=arm64-v8a; bin_arch=arm64 ;;
    *) die "Неподдерживаемая архитектура для Xray." ;;
  esac
  bin="/usr/local/x-ui/bin/xray-linux-$bin_arch"
  [[ -x $bin ]] || die "Не найден бинарник Xray $bin."
  version=$("$bin" version 2>/dev/null | awk 'NR==1 {print "v" $2}')
  pid=$(systemctl show -p MainPID --value x-ui 2>/dev/null || true)
  if [[ $version == "$XRAY_PIN" && $pid =~ ^[1-9][0-9]*$ ]] \
    && pgrep -P "$pid" -f '(^|/)xray-linux-[^ ]*([[:space:]]|$)' >/dev/null 2>&1; then
    say "Xray $XRAY_PIN уже установлен и запущен."; return 0
  fi
  command -v unzip >/dev/null 2>&1 || die "Не найдена unzip после установки системных зависимостей."
  d=$(mktemp -d) || die "Не удалось создать временный каталог."
  want=${XRAY_PIN_SHA256[$zip_arch]}
  for base in "${XRAY_PIN_MIRRORS[@]}"; do
    curl -fsSL --connect-timeout 10 --max-time 180 --retry 1 -o "$d/xray.zip" \
      "$base/XTLS/Xray-core/releases/download/$XRAY_PIN/Xray-linux-$zip_arch.zip" 2>/dev/null || continue
    got=$(sha256sum "$d/xray.zip" | awk '{print $1}')
    [[ $got == "$want" ]] && break
    warn "Архив Xray с ${base#https://} не прошёл SHA256."
    rm -f "$d/xray.zip"
  done
  [[ -s $d/xray.zip && $(sha256sum "$d/xray.zip" | awk '{print $1}') == "$want" ]] || {
    rm -rf "$d"; die "Не удалось скачать проверенный архив Xray $XRAY_PIN."
  }
  unzip -tq "$d/xray.zip" >/dev/null && unzip -p "$d/xray.zip" xray >"$d/xray" || {
    rm -rf "$d"; die "Архив Xray повреждён или не содержит бинарник."
  }
  chmod 755 "$d/xray"
  version=$("$d/xray" version 2>/dev/null | awk 'NR==1 {print "v" $2}')
  [[ $version == "$XRAY_PIN" ]] || { rm -rf "$d"; die "Ожидался Xray $XRAY_PIN, получен ${version:-?}."; }
  [[ -s /usr/local/x-ui/bin/config.json ]] || { rm -rf "$d"; die "Нет config.json для проверки Xray."; }
  "$d/xray" run -test -c /usr/local/x-ui/bin/config.json >/dev/null 2>&1 || {
    rm -rf "$d"; die "Текущая конфигурация несовместима с Xray $XRAY_PIN; бинарник не менял."
  }
  old=$("$bin" version 2>/dev/null | awk 'NR==1 {print "v" $2}')
  cp -a "$bin" "$d/xray.before" || { rm -rf "$d"; die "Не удалось сохранить резервную копию Xray."; }
  install -m 755 "$d/xray" "$bin.new" && mv -f "$bin.new" "$bin" || {
    rm -f "$bin.new"; rm -rf "$d"; die "Не удалось атомарно заменить Xray."
  }
  say "Перезапускаю x-ui для запуска Xray $XRAY_PIN."
  systemctl restart x-ui || true
  for attempt in $(seq 1 30); do
    pid=$(systemctl show -p MainPID --value x-ui 2>/dev/null || true)
    if [[ $pid =~ ^[1-9][0-9]*$ ]] && pgrep -P "$pid" -f '(^|/)xray-linux-[^ ]*([[:space:]]|$)' >/dev/null 2>&1; then
      version=$("$bin" version 2>/dev/null | awk 'NR==1 {print "v" $2}')
      if [[ $version == "$XRAY_PIN" ]]; then rm -rf "$d"; say "Xray $version установлен и запущен."; return 0; fi
    fi
    sleep 1
  done
  warn "Xray $XRAY_PIN не запустился; восстанавливаю прежний бинарник ($old)."
  install -m 755 "$d/xray.before" "$bin"
  systemctl restart x-ui || true
  rm -rf "$d"
  die "Xray не запустился после замены. Прежний бинарник восстановлен; журнал: journalctl -u x-ui -n 80."
}

verify_xray_core() {
  local binary version main_pid attempt
  local -a candidates=()
  shopt -s nullglob
  candidates=(/usr/local/x-ui/bin/xray-linux-*)
  shopt -u nullglob
  (("${#candidates[@]}" > 0)) || die "Не найден управляемый 3X-UI бинарник Xray в /usr/local/x-ui/bin/."
  binary=${candidates[0]}
  [[ -x $binary ]] || die "Бинарник Xray не исполняемый: $binary"
  version=$("$binary" version 2>/dev/null | awk 'NR == 1 {print $2}')
  [[ $version == "${XRAY_PIN#v}" ]] || die "Нужен закреплённый Xray ${XRAY_PIN#v}, обнаружен ${version:-неизвестно}. Запустите bootstrap для безопасной установки закреплённой версии."
  systemctl is-active --quiet x-ui || die "x-ui.service не активна; Xray не может быть подтверждён."
  main_pid=$(systemctl show -p MainPID --value x-ui 2>/dev/null || true)
  [[ $main_pid =~ ^[1-9][0-9]*$ ]] || die "У x-ui.service нет рабочего MainPID."
  for attempt in {1..10}; do
    if pgrep -P "$main_pid" -f '(^|/)xray-linux-[^ ]*([[:space:]]|$)' >/dev/null 2>&1; then
      say "Xray работает: версия $version, процесс является дочерним для x-ui.service."
      return 0
    fi
    sleep 2
    main_pid=$(systemctl show -p MainPID --value x-ui 2>/dev/null || true)
    [[ $main_pid =~ ^[1-9][0-9]*$ ]] || break
  done
  die "Бинарник Xray ($version) установлен, но процесс Xray не появился под x-ui.service за 20 секунд. Проверьте journalctl -u x-ui и /var/log/x-ui/3xui.log."
}

api_raw() { # GET path
  [[ ${1:-} == GET ]] || die "api_raw разрешает только GET; для POST используйте file-based helper."
  local path=${2:-} response
  [[ -n $path ]] || die "Не указан API path."
  response=$(curl -sSk -m 20 -H @<(printf 'Authorization: Bearer %s\n' "$XUI_API_TOKEN") "$API/$path") \
    || die "Нет ответа API: $path"
  [[ $(jq -r '.success // false' <<<"$response") == true ]] || \
    die "API $path: $(jq -r '.msg // .message // .' <<<"$response" | head -c 400)"
  printf '%s' "$response"
}

api_post_empty() { # path (no request body)
  local path=$1 response
  response=$(curl -sSk -m 20 -X POST -H @<(printf 'Authorization: Bearer %s\n' "$XUI_API_TOKEN") "$API/$path") \
    || die "Нет ответа API: $path"
  [[ $(jq -r '.success // false' <<<"$response") == true ]] || \
    die "API $path: $(jq -r '.msg // .message // .' <<<"$response" | head -c 400)"
  printf '%s' "$response"
}

api_post_file() { # path JSON-file
  local path=$1 json_file=$2 response
  [[ -r $json_file ]] || die "Не найден временный JSON для API: $path"
  response=$(curl -sSk -m 30 -H @<(printf 'Authorization: Bearer %s\n' "$XUI_API_TOKEN") \
    -H 'Content-Type: application/json' --data-binary "@$json_file" "$API/$path") \
    || die "Нет ответа API: $path"
  [[ $(jq -r '.success // false' <<<"$response") == true ]] || \
    die "API $path: $(jq -r '.msg // .message // .' <<<"$response" | head -c 400)"
  printf '%s' "$response"
}

api_obj() {
  local response
  response=$(api_raw "$@")
  jq -c '.obj // empty' <<<"$response"
}

valid_ip() {
  python3 - "$1" "$2" <<'PY' >/dev/null 2>&1
import ipaddress, sys
try:
    a = ipaddress.ip_address(sys.argv[1])
    raise SystemExit(0 if a.version == int(sys.argv[2]) and a.is_global else 1)
except ValueError:
    raise SystemExit(1)
PY
}

detect_ipv6() {
  ip -o -6 addr show scope global 2>/dev/null \
    | awk '$0 !~ / tentative| deprecated| temporary/ {split($4,a,"/"); print a[1]}' \
    | while IFS= read -r address; do
        if valid_ip "$address" 6; then printf '%s\n' "$address"; break; fi
      done
}

discover_reality_profile() {
  local inbounds
  inbounds=$(api_obj GET inbounds/list)
  jq -r '
    [
      .[]? | select(.enable == true and .protocol == "vless")
      | (.streamSettings | if type == "string" then fromjson else . end) as $stream
      | select($stream.security == "reality")
      | select(($stream.realitySettings.serverNames // []) | length > 0)
      | [$stream.realitySettings.serverNames[0],
         ($stream.realitySettings.target // $stream.realitySettings.dest // "")]
      | @tsv
    ][0] // empty
  ' <<<"$inbounds"
}

cmd_server() {
  local port=24443 public_port="" ipv4="" ipv6="" sni="" target=""
  local peer_file=$PAIR_DEFAULT open_firewall=no ipv4_given=no ipv6_given=no
  while (($#)); do
    case "$1" in
      --port) (($# >= 2)) || die "--port требует значение"; port=$2; shift 2 ;;
      --public-port) (($# >= 2)) || die "--public-port требует значение"; public_port=$2; shift 2 ;;
      --ipv4) (($# >= 2)) || die "--ipv4 требует значение"; ipv4=$2; ipv4_given=yes; shift 2 ;;
      --ipv6) (($# >= 2)) || die "--ipv6 требует значение"; ipv6=$2; ipv6_given=yes; shift 2 ;;
      --sni) (($# >= 2)) || die "--sni требует значение"; sni=$2; shift 2 ;;
      --target) (($# >= 2)) || die "--target требует значение"; target=$2; shift 2 ;;
      --peer-file) (($# >= 2)) || die "--peer-file требует путь"; peer_file=$2; shift 2 ;;
      --open-firewall) open_firewall=yes; shift ;;
      -h|--help) usage; return 0 ;;
      *) die "Неизвестный параметр server: $1" ;;
    esac
  done

  [[ $port =~ ^[0-9]{1,5}$ ]] && ((port >= 1 && port <= 65535)) || die "Некорректный локальный порт."
  [[ -n $public_port ]] || public_port=$port
  [[ $public_port =~ ^[0-9]{1,5}$ ]] && ((public_port >= 1 && public_port <= 65535)) || die "Некорректный публичный порт."
  if [[ -n $ipv4 ]]; then
    valid_ip "$ipv4" 4 || die "--ipv4 должен быть публичным глобальным IPv4."
  elif [[ $ipv4_given == no && -n ${HOST-} ]]; then
    if valid_ip "$HOST" 4; then
      ipv4=$HOST
    else
      ipv4=$(getent ahostsv4 "$HOST" 2>/dev/null | awk 'NR == 1 {print $1}' || true)
      [[ -n $ipv4 ]] && valid_ip "$ipv4" 4 || ipv4=""
    fi
  fi
  if [[ -n $ipv6 ]]; then
    valid_ip "$ipv6" 6 || die "--ipv6 должен быть публичным глобальным IPv6."
  elif [[ $ipv6_given == no ]]; then
    ipv6=$(detect_ipv6 || true)
    [[ -z $ipv6 ]] || valid_ip "$ipv6" 6 || ipv6=""
  fi
  [[ -n $ipv4 || -n $ipv6 ]] || die "Не найден глобальный endpoint. Передайте --ipv4 и/или --ipv6."
  [[ ! -e $peer_file ]] || die "Файл $peer_file уже существует. Укажите другой --peer-file."

  local inbounds count profile
  inbounds=$(api_obj GET inbounds/list)
  count=$(jq -r --arg r "$REMARK" '[.[]? | select(.remark == $r)] | length' <<<"$inbounds")
  [[ $count == 0 ]] || die "Inbound '$REMARK' уже существует. Не создаю дубликат."
  count=$(jq -r --argjson p "$port" '[.[]? | select(.port == $p)] | length' <<<"$inbounds")
  [[ $count == 0 ]] || die "Порт $port уже используется другим inbound."
  ss -H -ltn "sport = :$port" 2>/dev/null | grep -q . && die "Порт $port/tcp уже занят локальным процессом."

  if [[ -z $sni || -z $target ]]; then
    profile=$(discover_reality_profile)
    [[ -n $profile ]] || die "Нет существующего REALITY профиля. Передайте --sni и --target."
    local old_sni old_target
    IFS=$'\t' read -r old_sni old_target <<<"$profile"
    [[ -n $sni ]] || sni=$old_sni
    [[ -n $target ]] || target=$old_target
  fi
  [[ -n $target ]] || target="$sni:443"
  python3 - "$sni" "$target" <<'PY' >/dev/null || die "Некорректные --sni или --target."
import re, sys
sni, target = sys.argv[1:]
labels = sni.rstrip(".").split(".")
if len(labels) < 2 or any(not re.fullmatch(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", x) for x in labels):
    raise SystemExit(1)
if not re.fullmatch(r"[A-Za-z0-9.-]{1,253}:[0-9]{1,5}", target):
    raise SystemExit(1)
if not 1 <= int(target.rsplit(":", 1)[1]) <= 65535:
    raise SystemExit(1)
PY

  local keys private_key public_key user_id client_email short_id response
  local server_tmp auth_file settings_file stream_file body_file peer_tmp peer_json_file
  keys=$(api_obj GET server/getNewX25519Cert)
  private_key=$(jq -r '.privateKey // empty' <<<"$keys")
  public_key=$(jq -r '.publicKey // empty' <<<"$keys")
  [[ $private_key =~ ^[A-Za-z0-9_-]{43}$ && $public_key =~ ^[A-Za-z0-9_-]{43}$ ]] || die "Пара X25519 имеет неожиданный формат; inbound не создаю."
  user_id=$(cat /proc/sys/kernel/random/uuid)
  client_email="laziv-ru-eu-${user_id:0:8}"
  short_id=$(openssl rand -hex 8)

  # All generated authentication material lives in a root-only directory.
  # Secrets are read from files by jq/curl, never passed as process arguments.
  install -d -m 700 /etc/kit/cascade
  chmod 700 /etc/kit/cascade
  server_tmp=$(mktemp -d /etc/kit/cascade/.eu-build.XXXXXX)
  chmod 700 "$server_tmp"
  CLEANUP_PATH=$server_tmp
  auth_file="$server_tmp/auth.json"
  settings_file="$server_tmp/settings.json"
  stream_file="$server_tmp/stream.json"
  body_file="$server_tmp/inbound.json"

  printf '{"uuid":"%s","privateKey":"%s"}\n' "$user_id" "$private_key" >"$auth_file"
  chmod 600 "$auth_file"
  jq -nc --slurpfile auth "$auth_file" --arg email "$client_email" '{
    clients: [{id: $auth[0].uuid, email: $email, enable: true, flow: "xtls-rprx-vision"}],
    decryption: "none", fallbacks: []
  }' >"$settings_file"
  chmod 600 "$settings_file"

  jq -nc --slurpfile auth "$auth_file" --arg sni "$sni" --arg target "$target" \
    --arg sid "$short_id" --arg public "$public_key" '{
      network: "tcp", security: "reality", externalProxy: [],
      realitySettings: {
        show: false, xver: 0, target: $target, serverNames: [$sni],
        privateKey: $auth[0].privateKey, minClientVer: "", maxClientVer: "", maxTimediff: 0,
        shortIds: [$sid],
        settings: {publicKey: $public, fingerprint: "chrome", serverName: "", spiderX: "/"}
      },
      tcpSettings: {acceptProxyProtocol: false, header: {type: "none"}}
    }' >"$stream_file"
  chmod 600 "$stream_file"

  jq -nc --arg remark "$REMARK" --argjson port "$port" \
    --slurpfile settings "$settings_file" --slurpfile stream "$stream_file" '{
      remark: $remark, enable: true, listen: "", port: $port, protocol: "vless",
      settings: ($settings[0] | tojson), streamSettings: ($stream[0] | tojson),
      sniffing: "{\"enabled\":false}", expiryTime: 0, total: 0
    }' >"$body_file"
  chmod 600 "$body_file"

  local peer_dir
  peer_dir=$(dirname -- "$peer_file")
  if [[ $peer_dir == "." ]]; then
    warn "Файл будет в текущем каталоге; убедитесь, что каталог доступен только администратору."
  else
    install -d -m 700 "$peer_dir"
    chmod 700 "$peer_dir"
  fi

  # Prepare the pairing file before creating the inbound, so disk/JSON errors cannot leave an orphan.
  peer_json_file="$server_tmp/peer.json"
  jq -nc --arg ipv4 "$ipv4" --arg ipv6 "$ipv6" --argjson port "$public_port" \
    --slurpfile auth "$auth_file" --arg pub "$public_key" --arg sid "$short_id" --arg sni "$sni" '{
      schema_version: 1, transport: "vless-reality", role: "eu-exit",
      endpoints: ((if $ipv6 != "" then {ipv6: $ipv6} else {} end)
                  + (if $ipv4 != "" then {ipv4: $ipv4} else {} end)),
      port: $port, uuid: $auth[0].uuid, public_key: $pub, short_id: $sid,
      server_name: $sni, flow: "xtls-rprx-vision"
    }' >"$peer_json_file"
  chmod 600 "$peer_json_file"
  peer_tmp=$(mktemp "$peer_dir/.eu-peer.XXXXXX")
  CLEANUP_FILE=$peer_tmp
  install -m 600 "$peer_json_file" "$peer_tmp"

  if ! response=$(api_post_file inbounds/add "$body_file"); then
    die "3X-UI не создала межсерверный inbound; временные секреты будут удалены."
  fi
  local inbound_id
  inbound_id=$(jq -r '.obj.id // empty' <<<"$response")
  [[ -n $inbound_id ]] || die "Inbound создан, но API не вернула ID."
  mv -f "$peer_tmp" "$peer_file"
  CLEANUP_FILE=""
  chmod 600 "$peer_file"

  if [[ $open_firewall == yes ]]; then
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
      if [[ -n $ipv6 && -f /etc/default/ufw ]] && ! grep -qE '^IPV6=yes$' /etc/default/ufw; then
        warn "В UFW не включена обработка IPv6 (IPV6=yes); проверьте IPv6 firewall отдельно."
      fi
      if ufw allow "$port/tcp" comment "LazIv RU-EU Xray" >/dev/null; then
        say "Добавлено правило UFW для $port/tcp."
      else
        warn "Не удалось добавить правило UFW. Откройте $port/tcp вручную."
      fi
    else
      warn "UFW не активен; его не включал. Настройте firewall самостоятельно."
    fi
  fi

  say "Создан inbound '$REMARK' (ID $inbound_id), локальный порт $port/tcp."
  say "Файл сопряжения (права 600): $peer_file"
  say "Для NAT настройте проброс внешнего $public_port/tcp на локальный $port/tcp."
  say "Также разрешите порт в firewall провайдера и передайте peer-файл на RU по scp."
}

get_xray_wrapper() {
  local response
  response=$(api_post_empty xray/)
  jq -er '.obj | if type == "string" then fromjson else . end' <<<"$response"
}

update_xray_template() { # template-file test URL
  local template_file=$1 test_url=$2 response
  [[ -r $template_file ]] || { warn "Не найден Xray template: $template_file"; return 1; }
  response=$(curl -sSk -m 40 -H @<(printf 'Authorization: Bearer %s\n' "$XUI_API_TOKEN") \
    -F "xraySetting=<$template_file" -F "outboundTestUrl=$test_url" "$API/xray/update") \
    || { warn "Ошибка запроса xray/update."; return 1; }
  [[ $(jq -r '.success // false' <<<"$response") == true ]] || {
    warn "3X-UI не приняла Xray template: $(jq -r '.msg // .message // .' <<<"$response" | head -c 400)"
    return 1
  }
}

cmd_client() {
  local peer_file="" no_test=no probe_url="" probe_interval=""
  while (($#)); do
    case "$1" in
      --peer-file) (($# >= 2)) || die "--peer-file требует путь"; peer_file=$2; shift 2 ;;
      --probe-url) (($# >= 2)) || die "--probe-url требует значение"; probe_url=$2; shift 2 ;;
      --probe-interval) (($# >= 2)) || die "--probe-interval требует значение"; probe_interval=$2; shift 2 ;;
      --no-test) no_test=yes; shift ;;
      -h|--help) usage; return 0 ;;
      *) die "Неизвестный параметр client: $1" ;;
    esac
  done
  [[ -n $peer_file && -r $peer_file ]] || die "Укажите --peer-file PATH."
  if [[ $(stat -c '%a' "$peer_file" 2>/dev/null || true) != 600 ]]; then
    warn "Защитите файл сопряжения: chmod 600 '$peer_file'."
  fi

  local tmp wrapper test_url backup_dir backup
  tmp=$(mktemp -d /tmp/laziv-cascade.XXXXXX)
  chmod 700 "$tmp"
  CLEANUP_PATH=$tmp
  wrapper=$(get_xray_wrapper) || die "Не удалось получить Xray template."
  jq -c '.xraySetting' <<<"$wrapper" >"$tmp/current.json"
  test_url=$(jq -r '.outboundTestUrl // "https://www.google.com/generate_204"' <<<"$wrapper")
  local -a build_args=(build-client --peer "$peer_file" --template "$tmp/current.json"
    --output "$tmp/updated.json" --outbounds-output "$tmp/outbounds.json")
  [[ -z $probe_url ]] || build_args+=(--probe-url "$probe_url")
  [[ -z $probe_interval ]] || build_args+=(--probe-interval "$probe_interval")
  python3 "$BUILDER" "${build_args[@]}" \
    || die "Peer-файл или Xray template не прошли проверку."

  backup_dir=/etc/kit/cascade/backup
  install -d -m 700 "$backup_dir"
  backup="$backup_dir/xray-template-$(date -u '+%Y%m%dT%H%M%SZ').json"
  cp "$tmp/current.json" "$backup"
  chmod 600 "$backup"

  if [[ $no_test == no ]]; then
    local test_response
    test_response=$(curl -sSk -m 90 -H @<(printf 'Authorization: Bearer %s\n' "$XUI_API_TOKEN") \
      -F "outbounds=<$tmp/outbounds.json" -F "mode=real" "$API/xray/testOutbounds" || true)
    if [[ $(jq -r '.success // false' <<<"$test_response" 2>/dev/null || true) == true ]]; then
      say "Предварительная проверка outbound выполнена; результаты:"
      jq -c '.obj // .msg // .' <<<"$test_response"
    else
      warn "Предварительная проверка недоступна/неуспешна. Транспорт можно установить, но до включения маршрутизации проверьте соединение."
    fi
  fi

  if ! update_xray_template "$tmp/updated.json" "$test_url"; then
    warn "Пробую вернуть прежний Xray template."
    update_xray_template "$tmp/current.json" "$test_url" \
      || warn "Автоматический откат не подтверждён; резервная копия: $backup"
    die "Не удалось применить транспорт. Резервная копия: $backup"
  fi

  say "VLESS/REALITY transport добавлен в Xray template."
  say "Резервная копия: $backup"
  say "Тег транспорта: $TRANSPORT_TAG"
  say "Маршрутизация пользователей не менялась; транспорт пока не используется их трафиком."
}

cmd_test() {
  local wrapper tmp response
  wrapper=$(get_xray_wrapper) || die "Не удалось получить Xray template."
  tmp=$(mktemp)
  CLEANUP_PATH=$tmp
  jq -c '[.xraySetting.outbounds[]? | select(.tag == "laziv-eu-v6" or .tag == "laziv-eu-v4")]' <<<"$wrapper" >"$tmp"
  [[ $(jq 'length' "$tmp") -gt 0 ]] || die "LazIv VLESS outbound не найден. Сначала выполните client."
  response=$(curl -sSk -m 90 -H @<(printf 'Authorization: Bearer %s\n' "$XUI_API_TOKEN") \
    -F "outbounds=<$tmp" -F "mode=real" "$API/xray/testOutbounds") \
    || die "Ошибка вызова xray/testOutbounds."
  [[ $(jq -r '.success // false' <<<"$response") == true ]] \
    || die "Проверка outbound завершилась ошибкой: $(jq -r '.msg // .' <<<"$response" | head -c 400)"
  jq -c '.obj // .msg // .' <<<"$response"
}

main() {
  local command=${1-}
  [[ -n $command ]] || { usage; return 2; }
  shift || true
  case "$command" in
    -h|--help|help) usage ;;
    bootstrap) cmd_bootstrap "$@" ;;
    server) require_root; load_panel; cmd_server "$@" ;;
    client) require_root; load_panel; cmd_client "$@" ;;
    test) require_root; load_panel; cmd_test "$@" ;;
    verify-xray) require_root; load_panel; verify_xray_core ;;
    *) die "Неизвестная команда: $command" ;;
  esac
}
main "$@"
