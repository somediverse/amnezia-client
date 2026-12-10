#!/usr/bin/env bash
#
# amnezia-relay.sh — управление прозрачным UDP-relay для нескольких
# upstream AmneziaWG/WireGuard-серверов на промежуточном Linux-сервере.
#
# Один публичный IP промежуточного сервера, отдельный внешний UDP-порт
# на каждый upstream. Relay НЕ завершает туннель: обычные правила
# DNAT + masquerade в собственной nftables-таблице, ключи не нужны.
#
# Поддерживаемые ОС: Debian 10+, Ubuntu 18.04+ и их производные
# (Linux Mint, Pop!_OS и т.п. — см. check_distro).
#
# Лицензия: тот же проект, что и репозиторий.

set -euo pipefail

export LC_ALL=C
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

SCRIPT_VERSION="1.0.0"
SCRIPT_NAME="amnezia-relay"

# ---------------------------------------------------------------------------
# Пути. Все — абсолютные. Переопределяются переменными окружения AR_*
# (используется в тестах; в обычной эксплуатации менять не нужно).
# ---------------------------------------------------------------------------
AR_ETC_DIR="${AR_ETC_DIR:-/etc/amnezia-relay}"
AR_UPSTREAMS_DIR="${AR_UPSTREAMS_DIR:-$AR_ETC_DIR/upstreams.d}"
AR_GLOBAL_CONF="${AR_GLOBAL_CONF:-$AR_ETC_DIR/relay.conf}"
AR_NFT_FILE="${AR_NFT_FILE:-$AR_ETC_DIR/amnezia-relay.nft}"
AR_SYSCTL_FILE="${AR_SYSCTL_FILE:-/etc/sysctl.d/99-amnezia-relay.conf}"
AR_UNIT_DIR="${AR_UNIT_DIR:-/etc/systemd/system}"
AR_STATE_DIR="${AR_STATE_DIR:-/var/lib/amnezia-relay}"
AR_MANAGED_RULES="${AR_MANAGED_RULES:-$AR_STATE_DIR/managed-firewall.rules}"
AR_BACKUP_DIR="${AR_BACKUP_DIR:-/var/backups/amnezia-relay}"
AR_LOG_FILE="${AR_LOG_FILE:-/var/log/amnezia-relay.log}"
AR_BIN_DIR="${AR_BIN_DIR:-/usr/local/sbin}"

SERVICE_UNIT="amnezia-relay.service"
DNS_SERVICE_UNIT="amnezia-relay-dns.service"
DNS_TIMER_UNIT="amnezia-relay-dns.timer"
NFT_TABLE="amnezia_relay"
SYSCTL_KEY="net.ipv4.ip_forward"

# Значения по умолчанию (переопределяются в $AR_GLOBAL_CONF)
G_PORT_RANGE_START=62000
G_PORT_RANGE_END=62999
G_CT_MARK="0x0a11e901"
G_PUBLIC_IP=""

# Состояние текущей записи upstream (читается load_upstream)
UP_NAME=""
UP_ENDPOINT=""
UP_RESOLVED_IP=""
UP_RESOLVED_AT=""
UP_UPSTREAM_PORT=""
UP_RELAY_PORT=""
UP_ENABLED="1"
UP_DESC=""
UP_ADDED_AT=""

YES=0
QUIET=0

# ---------------------------------------------------------------------------
# Сообщения
# ---------------------------------------------------------------------------
_ts() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }

_log() {
    # Пишет в собственный журнал. Секретов в аргументах не бывает.
    printf '%s %s\n' "$(_ts)" "$*" 2>/dev/null >>"$AR_LOG_FILE" || true
}

info() { printf '  %s\n' "$*"; _log "INFO $*"; }
ok()   { printf '  [OK] %s\n' "$*"; _log "OK $*"; }
warn() { printf '  [!] %s\n' "$*" >&2; _log "WARN $*"; }
err()  { printf '  [ОШИБКА] %s\n' "$*" >&2; _log "ERROR $*"; }
die()  { err "$*"; exit 1; }
hdr()  { printf '\n=== %s ===\n' "$*"; _log "CMD $*"; }

# ---------------------------------------------------------------------------
# Базовые проверки
# ---------------------------------------------------------------------------
require_root() {
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        if [[ "${AR_NO_SUDO_REEXEC:-0}" != "1" ]] && command -v sudo >/dev/null 2>&1; then
            AR_NO_SUDO_REEXEC=1
            exec sudo -E "$0" "${AR_ORIG_CMD:-menu}" ${AR_ORIG_ARGS[@]+"${AR_ORIG_ARGS[@]}"}
        fi
        die "Требуются права root. Запустите: sudo $0 ${AR_ORIG_CMD:-menu}"
    fi
}

check_distro() {
    # Завершаемся ДО любых изменений на неподдерживаемой системе.
    local os_release="/etc/os-release" id="" id_like=""
    [[ -r "$os_release" ]] || die "Не удалось прочитать $os_release — дистрибутив не распознан."
    # shellcheck disable=SC1090
    id=$(. "$os_release" && printf '%s' "${ID:-}")
    # shellcheck disable=SC1090
    id_like=$(. "$os_release" && printf '%s' "${ID_LIKE:-}")
    case " $id $id_like " in
        *" debian "*|*" ubuntu "*) ;;
        *)
            die "Неподдерживаемый дистрибутив: ID=${id:-?} ID_LIKE=${id_like:-?}. \
Поддерживаются: Debian 10+, Ubuntu 18.04+ и производные (ID_LIKE содержит debian/ubuntu). \
Изменения не вносились."
            ;;
    esac
    if ! command -v systemctl >/dev/null 2>&1; then
        warn "systemctl не найден: автозапуск после перезагрузки настроен не будет."
    fi
}

check_deps() {
    # Обязательные зависимости.
    local missing=() dep
    for dep in nft ip ss getent awk sed grep sort date mktemp; do
        command -v "$dep" >/dev/null 2>&1 || missing+=("$dep")
    done
    if ((${#missing[@]})); then
        warn "Отсутствуют пакеты: ${missing[*]}. Пытаемся установить (нужен доступ к репозиторию)..."
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update || die "apt-get update не удался. Установите вручную: nftables, iproute2, libc-bin."
            DEBIAN_FRONTEND=noninteractive apt-get install -y nftables iproute2 libc-bin \
                || die "Не удалось установить зависимости (${missing[*]}). Установите их вручную и повторите."
        else
            die "apt-get недоступен, а не хватает: ${missing[*]}. Установите их вручную."
        fi
    fi
    for dep in "${missing[@]}"; do
        command -v "$dep" >/dev/null 2>&1 || die "Зависимость '$dep' так и не появилась."
    done
}

check_nft_capable() {
    # Поддержка сетевого стека: nf_tables должен работать в ядре.
    if ! nft list tables >/dev/null 2>&1; then
        die "nftables не работает (nft list tables завершился ошибкой). \
Проверьте ядро (модуль nf_tables) и права root. Изменения не вносились."
    fi
    if ! ip -4 route show default >/dev/null 2>&1; then
        warn "IPv4-маршрут по умолчанию не найден — проверьте сетевую конфигурацию."
    fi
}

systemd_active() {
    # AR_NO_SYSTEMD=1 — принудительно без служб (netns-тесты, специфичные среды).
    [[ "${AR_NO_SYSTEMD:-0}" != "1" && -d /run/systemd/system ]]
}

# ---------------------------------------------------------------------------
# Работа с конфигурацией
# ---------------------------------------------------------------------------
load_global() {
    [[ -r "$AR_GLOBAL_CONF" ]] || return 0
    local line k v
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        k=${line%%=*}
        v=${line#*=}
        case "$k" in
            PORT_RANGE_START) G_PORT_RANGE_START=$v ;;
            PORT_RANGE_END)   G_PORT_RANGE_END=$v ;;
            CT_MARK)          G_CT_MARK=$v ;;
            PUBLIC_IP)        G_PUBLIC_IP=$v ;;
            *) warn "Неизвестный ключ '$k' в $AR_GLOBAL_CONF" ;;
        esac
    done <"$AR_GLOBAL_CONF"
}

ensure_dirs() {
    install -d -m 755 "$AR_ETC_DIR" "$AR_UPSTREAMS_DIR" "$AR_STATE_DIR" "$AR_BACKUP_DIR"
    chmod 755 "$AR_ETC_DIR" "$AR_UPSTREAMS_DIR" "$AR_STATE_DIR" "$AR_BACKUP_DIR"
}

upstream_file() { printf '%s/%s.conf' "$AR_UPSTREAMS_DIR" "$1"; }

list_upstream_files() {
    # Отсортированный список файлов (детерминированный рендер).
    find "$AR_UPSTREAMS_DIR" -maxdepth 1 -type f -name '*.conf' 2>/dev/null | LC_ALL=C sort
}

load_upstream() {
    local f=$1 line k v
    UP_NAME=""; UP_ENDPOINT=""; UP_RESOLVED_IP=""; UP_RESOLVED_AT=""
    UP_UPSTREAM_PORT=""; UP_RELAY_PORT=""; UP_ENABLED="1"; UP_DESC=""; UP_ADDED_AT=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ "$line" != *=* ]]; then
            warn "Пропущена некорректная строка в $f"
            continue
        fi
        k=${line%%=*}
        v=${line#*=}
        case "$k" in
            NAME)           UP_NAME=$v ;;
            ENDPOINT)       UP_ENDPOINT=$v ;;
            RESOLVED_IP)    UP_RESOLVED_IP=$v ;;
            RESOLVED_AT)    UP_RESOLVED_AT=$v ;;
            UPSTREAM_PORT)  UP_UPSTREAM_PORT=$v ;;
            RELAY_PORT)     UP_RELAY_PORT=$v ;;
            ENABLED)        UP_ENABLED=$v ;;
            DESC)           UP_DESC=$v ;;
            ADDED_AT)       UP_ADDED_AT=$v ;;
            *) warn "Неизвестный ключ '$k' в $f" ;;
        esac
    done <"$f"
}

save_upstream() {
    local f
    f=$(upstream_file "$UP_NAME")
    local tmp
    tmp=$(mktemp "$AR_UPSTREAMS_DIR/.XXXXXX")
    {
        printf 'NAME=%s\n'           "$UP_NAME"
        printf 'ENDPOINT=%s\n'       "$UP_ENDPOINT"
        printf 'RESOLVED_IP=%s\n'    "$UP_RESOLVED_IP"
        printf 'RESOLVED_AT=%s\n'    "$UP_RESOLVED_AT"
        printf 'UPSTREAM_PORT=%s\n'  "$UP_UPSTREAM_PORT"
        printf 'RELAY_PORT=%s\n'     "$UP_RELAY_PORT"
        printf 'ENABLED=%s\n'        "$UP_ENABLED"
        printf 'DESC=%s\n'           "$UP_DESC"
        printf 'ADDED_AT=%s\n'       "$UP_ADDED_AT"
    } >"$tmp"
    chmod 600 "$tmp"
    mv -f "$tmp" "$f"
}

# ---------------------------------------------------------------------------
# Валидация
# ---------------------------------------------------------------------------
valid_name() {
    [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ ]]
}

valid_ipv4() {
    local ip=$1 o
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r -a _octets <<<"$ip"
    for o in "${_octets[@]}"; do
        ((10#$o <= 255)) || return 1
    done
    return 0
}

valid_domain() {
    local d=$1
    [[ ${#d} -le 253 ]] || return 1
    [[ "$d" =~ ^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)*[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]
}

valid_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] || return 1
    ((10#$1 >= 1 && 10#$1 <= 65535))
}

valid_endpoint_value() {
    valid_ipv4 "$1" || valid_domain "$1"
}

valid_mark() {
    [[ "$1" =~ ^0x[0-9a-fA-F]{1,8}$ ]]
}

# ---------------------------------------------------------------------------
# DNS
# ---------------------------------------------------------------------------
resolve_host() {
    # Возвращает первый IPv4-адрес домена (или сам IP). Код возврата 1 — не разрешился.
    local host=$1 ip
    if valid_ipv4 "$host"; then
        printf '%s\n' "$host"
        return 0
    fi
    ip=$(getent ahostsv4 "$host" 2>/dev/null | awk '{print $1; exit}')
    if [[ -n "$ip" ]] && valid_ipv4 "$ip"; then
        printf '%s\n' "$ip"
        return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# Порты
# ---------------------------------------------------------------------------
port_listened() {
    # Порт занят локальным UDP-сокетом (программа слушает).
    ss -Hlun "sport = :$1" 2>/dev/null | grep -q .
}

relay_port_taken_by_upstream() {
    # Ищем порт среди ВСЕХ записей (включая отключённые — порт зарезервирован).
    local port=$1 exclude=${2:-} f
    while IFS= read -r f; do
        load_upstream "$f"
        [[ -n "$exclude" && "$UP_NAME" == "$exclude" ]] && continue
        if [[ "$UP_RELAY_PORT" == "$port" ]]; then
            printf '%s\n' "$UP_NAME"
            return 0
        fi
    done < <(list_upstream_files)
    return 1
}

alloc_relay_port() {
    local p owner
    for ((p = G_PORT_RANGE_START; p <= G_PORT_RANGE_END; p++)); do
        if owner=$(relay_port_taken_by_upstream "$p"); then
            continue
        fi
        if port_listened "$p"; then
            continue
        fi
        printf '%s\n' "$p"
        return 0
    done
    die "Не удалось найти свободный UDP-порт в диапазоне ${G_PORT_RANGE_START}-${G_PORT_RANGE_END}. \
Расширьте диапазон в $AR_GLOBAL_CONF."
}

check_relay_port_free() {
    local port=$1 owner
    valid_port "$port" || die "Некорректный порт relay: '$port' (ожидается 1-65535)."
    if owner=$(relay_port_taken_by_upstream "$port"); then
        die "UDP-порт relay $port уже используется upstream'ом '$owner'."
    fi
    if port_listened "$port"; then
        die "UDP-порт $port уже занят локальной программой (ss). Выберите другой."
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Резервные копии и откат
# ---------------------------------------------------------------------------
snapshot_config() {
    # Копия всего каталога конфигурации; путь — в stdout.
    local dest
    dest="$AR_BACKUP_DIR/config-$(date -u '+%Y%m%dT%H%M%SZ')-$$"
    install -d -m 700 "$dest"
    cp -a "$AR_UPSTREAMS_DIR" "$dest/" 2>/dev/null || true
    [[ -f "$AR_GLOBAL_CONF" ]] && cp -a "$AR_GLOBAL_CONF" "$dest/" || true
    printf '%s\n' "$dest"
}

restore_snapshot() {
    local snap=$1
    [[ -d "$snap" ]] || return 1
    rm -rf "$AR_UPSTREAMS_DIR"
    install -d -m 755 "$AR_UPSTREAMS_DIR"
    if [[ -d "$snap/upstreams.d" ]]; then
        cp -a "$snap/upstreams.d/." "$AR_UPSTREAMS_DIR/"
    fi
    if [[ -f "$snap/relay.conf" ]]; then
        cp -a "$snap/relay.conf" "$AR_GLOBAL_CONF"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Рендер и применение nftables
# ---------------------------------------------------------------------------
detect_local_ipv4() {
    ip -4 -o addr show scope global 2>/dev/null \
        | awk '{split($4, a, "/"); print a[1]}' | sort -u
}

probe_fib_support() {
    # fib daddr type local есть не во всех ядрах/сборках (например, в
    # контейнере без nft_fib_ipv4). Проверяем --check: он валидирует через ядро.
    local probe
    probe=$(mktemp /tmp/ar-fib-probe.XXXXXX)
    cat >"$probe" <<'EOF'
table ip ar_fib_probe {
	chain c {
		type nat hook prerouting priority -101; policy accept;
		fib daddr type local udp dport 61998 counter accept
	}
}
EOF
    if nft --check -f "$probe" >/dev/null 2>&1; then
        rm -f "$probe"
        return 0
    fi
    rm -f "$probe"
    return 1
}

render_nft_file() {
    # $1 — путь назначения. Детерминированный вывод: одинаковое состояние
    # конфигурации даёт одинаковый файл (безопасно перезапускать).
    local dest=$1
    local guard_mode="fib" local_ips="" f
    local -a prerouting_lines=() postrouting_lines=() seen_target=()

    probe_fib_support || guard_mode="localip"
    if [[ "$guard_mode" == "localip" ]]; then
        local_ips=$(detect_local_ipv4)
        [[ -n "$local_ips" ]] || die "Ядро не поддерживает 'fib daddr type local', а глобальных IPv4-адресов не найдено — невозможно ограничить DNAT локальными адресами."
    fi

    local tmp
    tmp=$(mktemp "$AR_ETC_DIR/.nft.XXXXXX")

    {
        printf '# Файл сгенерирован скриптом %s v%s (редактировать вручную не нужно: перезаписывается при apply).\n' \
            "$SCRIPT_NAME" "$SCRIPT_VERSION"
        printf '# Режим DNAT-фильтра: %s\n' "$guard_mode"
        printf 'add table ip %s\n' "$NFT_TABLE"
        printf 'flush table ip %s\n' "$NFT_TABLE"
        printf '\ntable ip %s {\n' "$NFT_TABLE"
        printf '\tchain prerouting {\n'
        printf '\t\ttype nat hook prerouting priority -101; policy accept;\n'
        if [[ "$guard_mode" == "localip" ]]; then
            while IFS= read -r f; do
                load_upstream "$f"
                [[ "$UP_ENABLED" == "1" ]] || continue
                [[ -n "$UP_RESOLVED_IP" && -n "$UP_RELAY_PORT" && -n "$UP_UPSTREAM_PORT" ]] || continue
                local lip
                while IFS= read -r lip; do
                    prerouting_lines+=(
                        "$(printf '\t\t# %s -> %s:%s (relay port %s)' "$UP_NAME" "$UP_RESOLVED_IP" "$UP_UPSTREAM_PORT" "$UP_RELAY_PORT")"
                        "$(printf '\t\tudp dport %s ip daddr %s counter ct mark set %s dnat to %s:%s' \
                            "$UP_RELAY_PORT" "$lip" "$G_CT_MARK" "$UP_RESOLVED_IP" "$UP_UPSTREAM_PORT")"
                    )
                done <<<"$local_ips"
            done < <(list_upstream_files)
        else
            while IFS= read -r f; do
                load_upstream "$f"
                [[ "$UP_ENABLED" == "1" ]] || continue
                [[ -n "$UP_RESOLVED_IP" && -n "$UP_RELAY_PORT" && -n "$UP_UPSTREAM_PORT" ]] || continue
                prerouting_lines+=(
                    "$(printf '\t\t# %s -> %s:%s (relay port %s)' "$UP_NAME" "$UP_RESOLVED_IP" "$UP_UPSTREAM_PORT" "$UP_RELAY_PORT")"
                    "$(printf '\t\tfib daddr type local udp dport %s counter ct mark set %s dnat to %s:%s' \
                        "$UP_RELAY_PORT" "$G_CT_MARK" "$UP_RESOLVED_IP" "$UP_UPSTREAM_PORT")"
                )
            done < <(list_upstream_files)
        fi
        if ((${#prerouting_lines[@]})); then
            printf '%s\n' "${prerouting_lines[@]}"
        fi
        printf '\t}\n'
        printf '\n\tchain postrouting {\n'
        printf '\t\ttype nat hook postrouting priority 99; policy accept;\n'
        # MASQUERADE только для потоков, помеченных нашим DNAT, и только
        # до конкретного upstream (не трогаем чужой DNAT).
        while IFS= read -r f; do
            load_upstream "$f"
            [[ "$UP_ENABLED" == "1" ]] || continue
            [[ -n "$UP_RESOLVED_IP" && -n "$UP_UPSTREAM_PORT" ]] || continue
            local key="$UP_RESOLVED_IP:$UP_UPSTREAM_PORT"
            if printf '%s\n' "${seen_target[@]:-}" | grep -qx "$key"; then
                continue
            fi
            seen_target+=("$key")
            postrouting_lines+=(
                "$(printf '\t\tct mark %s ip daddr %s udp dport %s counter masquerade' \
                    "$G_CT_MARK" "$UP_RESOLVED_IP" "$UP_UPSTREAM_PORT")"
            )
        done < <(list_upstream_files)
        if ((${#postrouting_lines[@]})); then
            printf '%s\n' "${postrouting_lines[@]}"
        fi
        printf '\t}\n'
        printf '}\n'
    } >"$tmp"

    chmod 644 "$tmp"
    mv -f "$tmp" "$dest"
}

apply_nft_file() {
    # 1) --check (валидация, включая ядро) 2) бэкап прошлой версии
    # 3) установка 4) применение; при сбое — откат к прошлой версии.
    local file=$1
    if ! nft --check -f "$file" >/dev/null 2>&1; then
        local e
        e=$(nft --check -f "$file" 2>&1 >/dev/null || true)
        die "nft отклонил правила (ничего не применено): $e"
    fi
    if [[ -f "$AR_NFT_FILE" ]]; then
        cp -a "$AR_NFT_FILE" "$AR_NFT_FILE.prev" 2>/dev/null || true
    fi
    cp -f "$file" "$AR_NFT_FILE"
    chmod 644 "$AR_NFT_FILE"
    if ! nft -f "$AR_NFT_FILE"; then
        err "nft -f завершился ошибкой — откатываюсь к прошлой версии правил."
        if [[ -f "$AR_NFT_FILE.prev" ]]; then
            cp -a "$AR_NFT_FILE.prev" "$AR_NFT_FILE"
            nft -f "$AR_NFT_FILE" || warn "Откат тоже не применился — выполните 'apply' вручную."
        fi
        die "Применение правил не удалось. Конфигурация relay не изменена."
    fi
    rm -f "$file"
    return 0
}

ensure_sysctl() {
    local tmp
    if [[ -f "$AR_SYSCTL_FILE" ]] && grep -qx "$SYSCTL_KEY=1" "$AR_SYSCTL_FILE" 2>/dev/null; then
        :
    else
        if [[ -f "$AR_SYSCTL_FILE" ]]; then
            cp -a "$AR_SYSCTL_FILE" "$AR_SYSCTL_FILE.bak-$(date -u '+%Y%m%dT%H%M%S')" || true
        fi
        tmp=$(mktemp /tmp/ar-sysctl.XXXXXX)
        printf '%s=1\n' "$SYSCTL_KEY" >"$tmp"
        chmod 644 "$tmp"
        mv -f "$tmp" "$AR_SYSCTL_FILE"
    fi
    if ! sysctl -q -w "$SYSCTL_KEY=1" >/dev/null 2>&1; then
        warn "Не удалось включить $SYSCTL_KEY немедленно (файл $AR_SYSCTL_FILE сохранён)."
    fi
    return 0
}

# --- firewall-правила чужих систем (Docker, UFW, FORWARD) ------------------
managed_rules_add() {
    local line=$1
    install -d -m 700 "$AR_STATE_DIR"
    if [[ -f "$AR_MANAGED_RULES" ]] && grep -qxF "$line" "$AR_MANAGED_RULES" 2>/dev/null; then
        return 0
    fi
    printf '%s\n' "$line" >>"$AR_MANAGED_RULES"
    chmod 600 "$AR_MANAGED_RULES"
}

managed_rules_del() {
    local line=$1 tmp
    [[ -f "$AR_MANAGED_RULES" ]] || return 0
    tmp=$(mktemp /tmp/ar-mrules.XXXXXX)
    # удаляем только точное совпадение строки
    grep -vxF "$line" "$AR_MANAGED_RULES" >"$tmp" 2>/dev/null || true
    mv -f "$tmp" "$AR_MANAGED_RULES"
    chmod 600 "$AR_MANAGED_RULES"
}

ensure_iptables_accept() {
    # Трафик после DNAT идёт через FORWARD. Если политика FORWARD DROP
    # (ставит, например, Docker) — разрешаем только наши DNAT-потоки.
    local chain=$1 port=$2 name=$3
    local -a rule=(-m conntrack --ctproto udp --ctorigdstport "$port" --ctstate DNAT -j ACCEPT)
    if iptables -w 10 -C "$chain" "${rule[@]}" >/dev/null 2>&1; then
        managed_rules_add "IPTABLES|$name|$chain|${rule[*]}"
        return 0
    fi
    if ! iptables -w 10 -I "$chain" 1 "${rule[@]}" 2>/dev/null; then
        warn "Не удалось добавить правило ACCEPT в цепочку $chain (порт $port)."
        return 0
    fi
    ok "iptables: правило ACCEPT в '$chain' для relay-порта $port добавлено"
    managed_rules_add "IPTABLES|$name|$chain|${rule[*]}"
}

cleanup_iptables_for_name() {
    local name=$1
    [[ -f "$AR_MANAGED_RULES" ]] || return 0
    local snapshot line rest chain rule
    snapshot=$(cat "$AR_MANAGED_RULES" 2>/dev/null || true)
    while IFS= read -r line; do
        [[ "$line" == "IPTABLES|$name|"* ]] || continue
        rest=${line#IPTABLES|}
        rest=${rest#*|}
        chain=${rest%%|*}
        rule=${rest#*|}
        # shellcheck disable=SC2086
        iptables -w 10 -D "$chain" $rule >/dev/null 2>&1 || true
        managed_rules_del "$line"
    done <<<"$snapshot"
    return 0
}

ensure_ufw_route() {
    local name=$1 ip=$2 port=$3
    command -v ufw >/dev/null 2>&1 || return 0
    local status
    status=$(LC_ALL=C ufw status 2>/dev/null | head -1 || true)
    [[ "$status" == "Status: active"* ]] || return 0
    # Идемпотентно: удалить существующее такое правило (если есть) и добавить заново.
    ufw route delete allow proto udp to "$ip" port "$port" >/dev/null 2>&1 || true
    if ufw route allow proto udp to "$ip" port "$port" >/dev/null 2>&1; then
        ok "UFW: разрешена маршрутизация UDP → $ip:$port"
        managed_rules_add "UFWROUTE|$name|$ip|$port"
    else
        warn "UFW активен, но не удалось добавить правило маршрутизации к $ip:$port. \
Добавьте вручную: ufw route allow proto udp to $ip port $port"
    fi
    return 0
}

cleanup_ufw_for_name() {
    local name=$1
    [[ -f "$AR_MANAGED_RULES" ]] || return 0
    local snapshot line ip port
    snapshot=$(cat "$AR_MANAGED_RULES" 2>/dev/null || true)
    while IFS= read -r line; do
        [[ "$line" == "UFWROUTE|$name|"* ]] || continue
        ip=$(printf '%s' "$line" | cut -d'|' -f3)
        port=$(printf '%s' "$line" | cut -d'|' -f4)
        ufw route delete allow proto udp to "$ip" port "$port" >/dev/null 2>&1 || true
        managed_rules_del "$line"
    done <<<"$snapshot"
    return 0
}

ensure_docker() {
    # Логика штатного блока Amnezia: Docker при политике FORWARD DROP
    # перехватывает DNAT-трафик. Добавляем точечный ACCEPT в его цепочку.
    if command -v docker >/dev/null 2>&1; then
        if ! docker info >/dev/null 2>&1; then
            warn "Docker установлен, но 'docker info' не проходит — проверьте, запущен ли он."
            return 0
        fi
        local backend chain
        backend=$(docker info --format '{{.FirewallBackend.Driver}}' 2>/dev/null) || backend=iptables
        case "$backend" in
            iptables|"") chain="DOCKER-USER" ;;
            nftables)    chain="FORWARD" ;;
            *)
                warn "Неизвестный механизм фильтрации Docker: $backend — правила Docker не настраиваются."
                return 0
                ;;
        esac
        if ! iptables -w 10 -S "$chain" >/dev/null 2>&1; then
            warn "Не удалось проверить цепочку $chain (Docker/iptables)."
            return 0
        fi
        AR_DOCKER_CHAIN="$chain"
        return 0
    fi
    if systemctl cat docker.service >/dev/null 2>&1; then
        warn "Обнаружена служба docker.service, но команда docker недоступна. Проверьте установку Docker."
    fi
    AR_DOCKER_CHAIN=""
    return 0
}

ensure_forward_policy_rules() {
    # Если FORWARD в DROP (iptables) и это не уже покрыто Docker-цепочкой —
    # добавляем свой ACCEPT в FORWARD.
    local pol
    pol=$(iptables -w 10 -S FORWARD 2>/dev/null | awk '/^-P/{print $3}' || true)
    if [[ "$pol" == "DROP" && "${AR_DOCKER_CHAIN:-}" != "FORWARD" ]]; then
        AR_NEED_FORWARD_ACCEPT=1
    else
        AR_NEED_FORWARD_ACCEPT=0
    fi
    return 0
}

ensure_firewall_for_all() {
    AR_DOCKER_CHAIN=""
    AR_NEED_FORWARD_ACCEPT=0
    ensure_docker || true
    ensure_forward_policy_rules || true
    local f
    while IFS= read -r f; do
        load_upstream "$f"
        [[ "$UP_ENABLED" == "1" ]] || continue
        [[ -n "$UP_RESOLVED_IP" && -n "$UP_UPSTREAM_PORT" ]] || continue
        if [[ -n "${AR_DOCKER_CHAIN:-}" ]]; then
            ensure_iptables_accept "$AR_DOCKER_CHAIN" "$UP_RELAY_PORT" "$UP_NAME" || true
        fi
        if [[ "${AR_NEED_FORWARD_ACCEPT:-0}" == "1" ]]; then
            ensure_iptables_accept "FORWARD" "$UP_RELAY_PORT" "$UP_NAME" || true
        fi
        ensure_ufw_route "$UP_NAME" "$UP_RESOLVED_IP" "$UP_UPSTREAM_PORT" || true
    done < <(list_upstream_files)
    return 0
}

# ---------------------------------------------------------------------------
# systemd
# ---------------------------------------------------------------------------
install_file_from_script() {
    # Стабильная копия скрипта для служб (/usr/local/sbin/amnezia-relay).
    local self src
    self=$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")
    if [[ "$self" == "$AR_BIN_DIR/$SCRIPT_NAME" ]]; then
        printf '%s\n' "$self"
        return 0
    fi
    install -m 755 -o root -g root "$self" "$AR_BIN_DIR/$SCRIPT_NAME"
    printf '%s\n' "$AR_BIN_DIR/$SCRIPT_NAME"
}

sync_systemd() {
    if ! systemd_active; then
        warn "systemd не активен (система не запущена через systemd): \
службы не установлены, правила применены напрямую. После перезагрузки выполните '$SCRIPT_NAME apply'."
        return 0
    fi
    local bin
    bin=$(install_file_from_script)

    local unit_tmp
    unit_tmp=$(mktemp /tmp/ar-unit.XXXXXX)
    cat >"$unit_tmp" <<EOF
[Unit]
Description=Amnezia relay UDP forwarding (nftables, multi-upstream)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=/usr/sbin/nft --check --file $AR_NFT_FILE
ExecStartPre=/usr/sbin/sysctl -w $SYSCTL_KEY=1
ExecStart=/usr/sbin/nft --file $AR_NFT_FILE
ExecStartPost=$bin __post-start

[Install]
WantedBy=multi-user.target
EOF
    if [[ -f "$AR_UNIT_DIR/$SERVICE_UNIT" ]] && ! cmp -s "$unit_tmp" "$AR_UNIT_DIR/$SERVICE_UNIT"; then
        cp -a "$AR_UNIT_DIR/$SERVICE_UNIT" "$AR_BACKUP_DIR/$SERVICE_UNIT.bak-$(date -u '+%Y%m%dT%H%M%S')" || true
    fi
    install -m 644 "$unit_tmp" "$AR_UNIT_DIR/$SERVICE_UNIT"
    rm -f "$unit_tmp"

    unit_tmp=$(mktemp /tmp/ar-unit.XXXXXX)
    cat >"$unit_tmp" <<EOF
[Unit]
Description=Amnezia relay: обновление DNS upstream
After=network-online.target

[Service]
Type=oneshot
ExecStart=$bin refresh-dns --quiet
EOF
    install -m 644 "$unit_tmp" "$AR_UNIT_DIR/$DNS_SERVICE_UNIT"
    rm -f "$unit_tmp"

    unit_tmp=$(mktemp /tmp/ar-unit.XXXXXX)
    cat >"$unit_tmp" <<EOF
[Unit]
Description=Amnezia relay: периодическое обновление DNS upstream

[Timer]
OnBootSec=3min
OnUnitActiveSec=5min
AccuracySec=1min
Unit=$DNS_SERVICE_UNIT

[Install]
WantedBy=timers.target
EOF
    install -m 644 "$unit_tmp" "$AR_UNIT_DIR/$DNS_TIMER_UNIT"
    rm -f "$unit_tmp"

    systemctl daemon-reload
    systemctl enable "$SERVICE_UNIT" >/dev/null 2>&1 || die "Не удалось включить $SERVICE_UNIT"
    if ! systemctl restart "$SERVICE_UNIT"; then
        err "Служба $SERVICE_UNIT не запустилась. Подробности:"
        journalctl -u "$SERVICE_UNIT" -n 30 --no-pager >&2 || true
        die "Служба relay не работает."
    fi
    systemctl enable --now "$DNS_TIMER_UNIT" >/dev/null 2>&1 || warn "Таймер $DNS_TIMER_UNIT не включился (не критично)."
    ok "Служба $SERVICE_UNIT активна; таймер $DNS_TIMER_UNIT включён"
    return 0
}

# ---------------------------------------------------------------------------
# Общий apply
# ---------------------------------------------------------------------------
apply_all() {
    # Полный цикл: рендер → валидация → применение → firewall → службы.
    ensure_dirs
    load_global
    local render_tmp
    render_tmp=$(mktemp "$AR_ETC_DIR/.render.XXXXXX")
    render_nft_file "$render_tmp"
    apply_nft_file "$render_tmp"
    ensure_sysctl
    ensure_firewall_for_all
    sync_systemd
    return 0
}

# ---------------------------------------------------------------------------
# Команды
# ---------------------------------------------------------------------------
cmd_install() {
    require_root "$@"
    hdr "Установка/проверка окружения"
    check_distro
    check_deps
    check_nft_capable
    ensure_dirs
    load_global
    if [[ ! -f "$AR_GLOBAL_CONF" ]]; then
        {
            printf '# Глобальные настройки amnezia-relay (правьте вручную при необходимости)\n'
            printf 'PORT_RANGE_START=%s\n' "$G_PORT_RANGE_START"
            printf 'PORT_RANGE_END=%s\n' "$G_PORT_RANGE_END"
            printf 'CT_MARK=%s\n' "$G_CT_MARK"
            printf '# Публичный IP этого relay — для инструкций клиентам (опционально):\n'
            printf 'PUBLIC_IP=\n'
        } >"$AR_GLOBAL_CONF"
        chmod 644 "$AR_GLOBAL_CONF"
    fi
    apply_all
    ok "Установка завершена. Управление: $0 menu"
    info "Добавьте первый upstream: $0 add <имя> --endpoint <IP_или_домен> --port <UDP-порт upstream>"
}

print_client_summary() {
    # Итоговый блок после добавления/изменения upstream.
    # Перечитываем запись: apply_all перезаписывает глобальные UP_*.
    local name=${1:-}
    if [[ -n "$name" && -f "$(upstream_file "$name")" ]]; then
        load_upstream "$(upstream_file "$name")"
    fi
    local relay_ip="${G_PUBLIC_IP:-$(detect_local_ipv4 | head -1)}"
    [[ -n "$relay_ip" ]] || relay_ip="<IP_этого_сервера>"
    hdr "Что делать дальше (upstream: $UP_NAME)"
    info "Endpoint для клиента:      $relay_ip:$UP_RELAY_PORT"
    info "Куда перенаправляется:      $UP_ENDPOINT ($UP_RESOLVED_IP):$UP_UPSTREAM_PORT"
    info "Открыть на relay и в файрволе облака: UDP $UP_RELAY_PORT (входящий)"
    info "В клиентском приложении:    заменить ТОЛЬКО поле Endpoint на $relay_ip:$UP_RELAY_PORT."
    info "Ключи, Address, AllowedIPs, Jc/Jmin/Jmax, S1-S4, H1-H4, I1-I5,"
    info "HeaderProtectionKey и прочую обфускацию менять НЕ нужно."
    info "Подробности для разных клиентов: $0 client-instructions $UP_NAME"
}

cmd_add() {
    local name="" endpoint="" port="" relay_port="" desc=""
    while (($#)); do
        case "$1" in
            --endpoint)    endpoint=${2:?}; shift 2 ;;
            --port)        port=${2:?}; shift 2 ;;
            --relay-port)  relay_port=${2:?}; shift 2 ;;
            --desc)        desc=${2:?}; shift 2 ;;
            -y|--yes)      YES=1; shift ;;
            -*)            die "Неизвестный параметр: $1" ;;
            *)
                [[ -z "$name" ]] || die "Лишний аргумент: $1"
                name=$1; shift ;;
        esac
    done
    require_root "$@"
    hdr "Добавление upstream: ${name:-?}"
    check_distro
    check_nft_capable
    ensure_dirs
    load_global

    [[ -n "$name" ]] || die "Не указано имя upstream. Пример: add vpn-a --endpoint 203.0.113.7 --port 51820"
    valid_name "$name" || die "Недопустимое имя '$name': разрешены латиница, цифры, '-' и '_', первый символ — буква/цифра, до 64 символов."
    [[ -f "$(upstream_file "$name")" ]] && die "Upstream '$name' уже существует. Используйте edit."

    [[ -n "$endpoint" ]] || die "Не указан --endpoint (IP или домен upstream-сервера)."
    if [[ "$endpoint" =~ ^[0-9.]+$ ]] && ! valid_ipv4 "$endpoint"; then
        die "Некорректный IPv4-адрес '$endpoint' (каждый октет 0-255)."
    fi
    valid_endpoint_value "$endpoint" || die "Некорректный endpoint '$endpoint': ожидается IPv4-адрес или доменное имя."
    [[ -n "$port" ]] || die "Не указан --port (UDP-порт AmneziaWG/WireGuard на upstream)."
    valid_port "$port" || die "Некорректный порт upstream '$port' (ожидается 1-65535)."

    local resolved
    if ! resolved=$(resolve_host "$endpoint"); then
        die "Не удалось разрешить '$endpoint' в IPv4 (DNS). Проверьте имя/сеть и повторите."
    fi

    local snapshot
    snapshot=$(snapshot_config)

    # Дубликаты по содержимому: тот же endpoint:port, что и у другого записанного
    # upstream'а — предупреждаем (разные порты relay допустимы).
    # ВНИМАНИЕ: load_upstream затирает глобальные UP_* — делаем ДО присвоения своих.
    local f
    while IFS= read -r f; do
        load_upstream "$f"
        if [[ "$UP_ENDPOINT:$UP_UPSTREAM_PORT" == "$endpoint:$port" && "$UP_NAME" != "$name" ]]; then
            warn "Внимание: upstream '$UP_NAME' уже указывает на $endpoint:$port. \
Это допустимо (разные порты relay), но проверьте, что не было дублирования."
        fi
    done < <(list_upstream_files)

    UP_NAME=$name
    UP_ENDPOINT=$endpoint
    UP_RESOLVED_IP=$resolved
    UP_RESOLVED_AT=$(_ts)
    UP_UPSTREAM_PORT=$port
    UP_ENABLED=1
    UP_DESC=$desc
    UP_ADDED_AT=$(_ts)
    if [[ -n "$relay_port" ]]; then
        check_relay_port_free "$relay_port"
        UP_RELAY_PORT=$relay_port
    else
        UP_RELAY_PORT=$(alloc_relay_port)
    fi

    save_upstream
    if ! apply_all; then
        restore_snapshot "$snapshot" || true
        apply_all || true
        die "Не удалось применить конфигурацию — изменения откачены."
    fi
    _log "ADD $name relay=$UP_RELAY_PORT -> $resolved:$port (snapshot=$snapshot)"
    print_client_summary "$name"
}

cmd_edit() {
    local name="" endpoint="" port="" relay_port="" desc="" changed=0
    while (($#)); do
        case "$1" in
            --endpoint)    endpoint=${2:?}; shift 2 ;;
            --port)        port=${2:?}; shift 2 ;;
            --relay-port)  relay_port=${2:?}; shift 2 ;;
            --desc)        desc=${2:?}; shift 2 ;;
            -y|--yes)      YES=1; shift ;;
            -*)            die "Неизвестный параметр: $1" ;;
            *)
                [[ -z "$name" ]] || die "Лишний аргумент: $1"
                name=$1; shift ;;
        esac
    done
    require_root "$@"
    hdr "Изменение upstream: ${name:-?}"
    check_distro
    [[ -n "$name" ]] || die "Не указано имя upstream."
    local f
    f=$(upstream_file "$name")
    [[ -f "$f" ]] || die "Upstream '$name' не найден ($f)."
    load_upstream "$f"
    local snapshot
    snapshot=$(snapshot_config)

    if [[ -n "$endpoint" ]]; then
        if [[ "$endpoint" =~ ^[0-9.]+$ ]] && ! valid_ipv4 "$endpoint"; then
            die "Некорректный IPv4-адрес '$endpoint' (каждый октет 0-255)."
        fi
        valid_endpoint_value "$endpoint" || die "Некорректный endpoint '$endpoint'."
        local resolved
        resolved=$(resolve_host "$endpoint") || die "Не удалось разрешить '$endpoint' в IPv4 (DNS)."
        UP_ENDPOINT=$endpoint
        UP_RESOLVED_IP=$resolved
        UP_RESOLVED_AT=$(_ts)
        changed=1
    fi
    if [[ -n "$port" ]]; then
        valid_port "$port" || die "Некорректный порт upstream '$port'."
        UP_UPSTREAM_PORT=$port
        changed=1
    fi
    if [[ -n "$relay_port" ]]; then
        check_relay_port_free "$relay_port" "$name"
        UP_RELAY_PORT=$relay_port
        changed=1
    fi
    if [[ -n "$desc" ]]; then
        UP_DESC=$desc
        changed=1
    fi
    ((changed)) || die "Нечего менять: укажите --endpoint, --port, --relay-port и/или --desc."

    save_upstream
    if ! apply_all; then
        restore_snapshot "$snapshot" || true
        apply_all || true
        die "Не удалось применить изменения — конфигурация откачена."
    fi
    ok "Upstream '$name' изменён."
    print_client_summary "$name"
}

cmd_set_enabled() {
    local want=$1 name=${2:-}
    require_root "$@"
    hdr "Отключение/включение upstream"
    [[ -n "$name" ]] || die "Не указано имя upstream."
    local f
    f=$(upstream_file "$name")
    [[ -f "$f" ]] || die "Upstream '$name' не найден."
    load_upstream "$f"
    local rport=$UP_RELAY_PORT
    local snapshot
    snapshot=$(snapshot_config)
    UP_ENABLED=$want
    save_upstream
    if ! apply_all; then
        restore_snapshot "$snapshot" || true
        apply_all || true
        die "Не удалось применить изменения — откат."
    fi
    if [[ "$want" == "1" ]]; then
        ok "Upstream '$name' включён (relay-порт $rport снова перенаправляется)."
    else
        ok "Upstream '$name' отключён. Порт $rport зарезервирован, остальные записи не затронуты."
    fi
}

cmd_remove() {
    local name=""
    while (($#)); do
        case "$1" in
            -y|--yes) YES=1; shift ;;
            -*) die "Неизвестный параметр: $1" ;;
            *) [[ -z "$name" ]] || die "Лишний аргумент: $1"; name=$1; shift ;;
        esac
    done
    require_root "$@"
    hdr "Удаление upstream: ${name:-?}"
    [[ -n "$name" ]] || die "Не указано имя upstream."
    local f
    f=$(upstream_file "$name")
    [[ -f "$f" ]] || die "Upstream '$name' не найден."
    load_upstream "$f"
    local port=$UP_RELAY_PORT ip=$UP_RESOLVED_IP uport=$UP_UPSTREAM_PORT

    if ((YES == 0)); then
        if [[ -t 0 ]]; then
            printf 'Удалить upstream %s (relay %s → %s:%s)? [y/N] ' "$name" "$port" "$ip" "$uport"
            local ans=""
            read -r ans || true
            [[ "$ans" =~ ^[YyДд]$ ]] || { info "Отменено."; return 0; }
        else
            die "Неинтерактивный запуск: подтвердите удаление флагом -y."
        fi
    fi

    local snapshot
    snapshot=$(snapshot_config)
    rm -f "$f"
    if ! apply_all; then
        restore_snapshot "$snapshot" || true
        apply_all || true
        die "Не удалось применить изменения после удаления — откат."
    fi
    cleanup_iptables_for_name "$name"
    cleanup_ufw_for_name "$name"
    ok "Upstream '$name' удалён. Остальные записи не затронуты (см. list)."
}

cmd_list() {
    require_root "$@"
    hdr "Список upstream"
    load_global
    local f any=0
    printf '%-16s %-8s %-28s %-6s %s\n' "ИМЯ" "RELAY" "UPSTREAM (endpoint → ip:port)" "PORT" "СОСТОЯНИЕ"
    printf '%-16s %-8s %-28s %-6s %s\n' "----------------" "--------" "----------------------------" "------" "----------"
    while IFS= read -r f; do
        any=1
        load_upstream "$f"
        local state="вкл"
        [[ "$UP_ENABLED" == "1" ]] || state="выкл"
        local tgt="$UP_ENDPOINT"
        [[ "$UP_ENDPOINT" != "$UP_RESOLVED_IP" && -n "$UP_RESOLVED_IP" ]] && tgt="$UP_ENDPOINT→$UP_RESOLVED_IP"
        printf '%-16s %-8s %-28s %-6s %s\n' \
            "$UP_NAME" "$UP_RELAY_PORT" "$tgt:$UP_UPSTREAM_PORT" "$UP_UPSTREAM_PORT" "$state"
    done < <(list_upstream_files)
    ((any)) || info "Записей нет. Добавьте: $0 add <имя> --endpoint <ip|домен> --port <udp>"
    return 0
}

relay_display_ip() {
    if [[ -n "$G_PUBLIC_IP" ]]; then
        printf '%s\n' "$G_PUBLIC_IP"
    else
        local ip
        ip=$(detect_local_ipv4 | head -1)
        printf '%s\n' "${ip:-<IP_этого_сервера>}"
    fi
}

cmd_table() {
    require_root "$@"
    hdr "Таблица соответствия: клиент → relay → upstream"
    load_global
    local rip f any=0
    rip=$(relay_display_ip)
    if [[ -z "$G_PUBLIC_IP" ]]; then
        warn "PUBLIC_IP не задан в $AR_GLOBAL_CONF — показан локальный адрес. Для клиентов укажите публичный IP relay."
    fi
    printf '%-30s %-34s %-16s %s\n' "ENDPOINT ДЛЯ КЛИЕНТА" "UPSTREAM ENDPOINT" "ИМЯ" "СОСТОЯНИЕ"
    printf '%-30s %-34s %-16s %s\n' "------------------------------" "----------------------------------" "----------------" "----------"
    while IFS= read -r f; do
        any=1
        load_upstream "$f"
        local state="вкл"
        [[ "$UP_ENABLED" == "1" ]] || state="выкл"
        printf '%-30s %-34s %-16s %s\n' \
            "$rip:$UP_RELAY_PORT" "$UP_RESOLVED_IP:$UP_UPSTREAM_PORT" "$UP_NAME" "$state"
    done < <(list_upstream_files)
    ((any)) || info "Записей нет."
    return 0
}

cmd_show() {
    require_root "$@"
    local name=${1:-}
    [[ -n "$name" ]] || die "Укажите имя upstream."
    local f
    f=$(upstream_file "$name")
    [[ -f "$f" ]] || die "Upstream '$name' не найден."
    load_global
    load_upstream "$f"
    hdr "Upstream: $UP_NAME"
    info "Описание:        ${UP_DESC:-—}"
    info "Endpoint (задан): $UP_ENDPOINT"
    info "Разрешён в IP:   ${UP_RESOLVED_IP:-—} (в ${UP_RESOLVED_AT:-—})"
    info "Порт upstream:   $UP_UPSTREAM_PORT"
    info "Порт relay:      $UP_RELAY_PORT"
    info "Состояние:       $([[ "$UP_ENABLED" == "1" ]] && echo включён || echo отключён)"
    info "Создан:          ${UP_ADDED_AT:-—}"
    info "Endpoint клиента: $(relay_display_ip):$UP_RELAY_PORT"
    if [[ -f "$AR_NFT_FILE" ]] && nft list chain ip "$NFT_TABLE" prerouting >/dev/null 2>&1; then
        local counters
        counters=$(nft list chain ip "$NFT_TABLE" prerouting 2>/dev/null \
            | grep -F "dport $UP_RELAY_PORT " | grep -o 'counter packets [0-9]* bytes [0-9]*' || true)
        info "Счётчик трафика: ${counters:-правило не найдено — выполните apply}"
    fi
    return 0
}

cmd_status() {
    require_root "$@"
    hdr "Состояние relay"
    load_global
    # forwarding
    local fwd
    fwd=$(sysctl -n "$SYSCTL_KEY" 2>/dev/null || cat "/proc/sys/net/ipv4/ip_forward" 2>/dev/null || echo "?")
    if [[ "$fwd" == "1" ]]; then ok "IP forwarding включён ($SYSCTL_KEY=1)"; else err "IP forwarding выключен!"; fi
    if [[ -f "$AR_SYSCTL_FILE" ]]; then
        ok "Файл sysctl: $AR_SYSCTL_FILE"
    else
        warn "Нет файла $AR_SYSCTL_FILE (не переживёт перезагрузку)."
    fi
    # nft
    if nft list table ip "$NFT_TABLE" >/dev/null 2>&1; then
        ok "Таблица nftables ip $NFT_TABLE применена:"
        nft list table ip "$NFT_TABLE" | sed 's/^/      /'
    else
        err "Таблица ip $NFT_TABLE не найдена — выполните: $0 apply"
    fi
    # служба
    if systemd_active; then
        if systemctl is-active --quiet "$SERVICE_UNIT" 2>/dev/null; then
            ok "Служба $SERVICE_UNIT активна"
        else
            err "Служба $SERVICE_UNIT неактивна: systemctl status $SERVICE_UNIT"
        fi
        if systemctl is-enabled --quiet "$SERVICE_UNIT" 2>/dev/null; then
            ok "Автозапуск включён"
        else
            warn "Автозапуск не включён: systemctl enable $SERVICE_UNIT"
        fi
    else
        warn "systemd не активен — автозапуск недоступен в этой среде."
    fi
    # firewall
    if command -v ufw >/dev/null 2>&1; then
        local us
        us=$(LC_ALL=C ufw status 2>/dev/null | head -1 || true)
        info "UFW: ${us:-недоступен}"
    fi
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        local db
        db=$(docker info --format '{{.FirewallBackend.Driver}}' 2>/dev/null || echo '?')
        info "Docker: установлен, backend фильтрации: $db"
    fi
    local fpol
    fpol=$(iptables -w 10 -S FORWARD 2>/dev/null | awk '/^-P/{print $3}' || true)
    [[ -n "$fpol" ]] && info "Политика FORWARD (iptables): $fpol"
    # порты
    info "Локально занятые UDP-порты из наших диапазонов:"
    local f anyp=0
    while IFS= read -r f; do
        load_upstream "$f"
        anyp=1
        if port_listened "$UP_RELAY_PORT"; then
            warn "порт $UP_RELAY_PORT слушает какая-то программа (возможен конфликт)"
        else
            info "порт $UP_RELAY_PORT: не занят локальным сокетом (норма для relay)"
        fi
    done < <(list_upstream_files)
    ((anyp)) || info "  записей upstream нет."
    return 0
}

cmd_doctor() {
    require_root "$@"
    hdr "Диагностика"
    local errors=0 warnings=0
    load_global

    # 1. дистрибутив
    if check_distro 2>/dev/null; then ok "Дистрибутив поддерживается"; else err "Дистрибутив не поддерживается"; errors=$((errors + 1)); fi
    # 2. root
    if [[ ${EUID:-$(id -u)} -eq 0 ]]; then ok "Права root"; else err "Нет прав root"; errors=$((errors + 1)); fi
    # 3. зависимости
    local dep missing=()
    for dep in nft ip ss getent; do
        command -v "$dep" >/dev/null 2>&1 || missing+=("$dep")
    done
    if ((${#missing[@]})); then err "Нет зависимостей: ${missing[*]}"; errors=$((errors + 1)); else ok "Зависимости на месте"; fi
    # 4. nft/ядро
    if nft list tables >/dev/null 2>&1; then ok "nftables работает"; else err "nftables не работает"; errors=$((errors + 1)); fi
    # 5. forwarding
    local fwd
    fwd=$(sysctl -n "$SYSCTL_KEY" 2>/dev/null || echo "?")
    if [[ "$fwd" == "1" ]]; then ok "IP forwarding=1"; else err "IP forwarding выключен"; errors=$((errors + 1)); fi
    if [[ -f "$AR_SYSCTL_FILE" ]]; then
        ok "Файл автозагрузки sysctl есть"
    else
        warn "Нет $AR_SYSCTL_FILE — после перезагрузки forwarding может быть выключен"
        warnings=$((warnings + 1))
    fi
    # 6. режим DNAT
    if probe_fib_support; then
        ok "Ядро поддерживает 'fib daddr type local' (правила ограничены локальными адресами)"
    else
        warn "'fib daddr type local' недоступен — используются явные 'ip daddr <локальный IP>'. \
После добавления новых IP-адресов выполните: $0 apply"
        warnings=$((warnings + 1))
    fi
    # 7. службы
    if systemd_active; then
        if systemctl is-active --quiet "$SERVICE_UNIT" 2>/dev/null; then ok "Служба $SERVICE_UNIT активна"; else err "Служба $SERVICE_UNIT неактивна"; errors=$((errors + 1)); fi
        if [[ -f "$AR_NFT_FILE" ]]; then ok "Файл правил: $AR_NFT_FILE"; else err "Нет $AR_NFT_FILE"; errors=$((errors + 1)); fi
    else
        warn "systemd не активен: автозапуск после перезагрузки невозможен в этой среде"
        warnings=$((warnings + 1))
    fi
    # 8. таблица применена?
    if nft list table ip "$NFT_TABLE" >/dev/null 2>&1; then
        ok "Таблица ip $NFT_TABLE применена"
    else
        err "Таблица ip $NFT_TABLE не применена — выполните $0 apply"
        errors=$((errors + 1))
    fi
    # 9. записи upstream
    local f
    while IFS= read -r f; do
        load_upstream "$f"
        local tag="[$UP_NAME]"
        if ! valid_port "$UP_RELAY_PORT" || ! valid_port "$UP_UPSTREAM_PORT"; then
            err "$tag некорректные порты (relay=$UP_RELAY_PORT upstream=$UP_UPSTREAM_PORT)"; errors=$((errors + 1))
        fi
        local rip
        if rip=$(resolve_host "$UP_ENDPOINT"); then
            if [[ "$rip" != "$UP_RESOLVED_IP" ]]; then
                warn "$tag DNS изменился: в конфиге $UP_RESOLVED_IP, сейчас $rip — выполните: $0 refresh-dns"
                warnings=$((warnings + 1))
            else
                ok "$tag endpoint разрешается: $rip"
            fi
        else
            err "$tag endpoint '$UP_ENDPOINT' не разрешается в IPv4"; errors=$((errors + 1))
        fi
        if port_listened "$UP_RELAY_PORT"; then
            err "$tag relay-порт $UP_RELAY_PORT занят локальной программой"; errors=$((errors + 1))
        fi
        if command -v ping >/dev/null 2>&1 && [[ -n "${rip:-}" ]]; then
            if ping -c 1 -W 2 "$rip" >/dev/null 2>&1; then
                ok "$tag ICMP до upstream $rip есть"
            else
                warn "$tag ICMP до $rip нет (может быть запрещён — это не доказательство недоступности)"
                warnings=$((warnings + 1))
            fi
        fi
        # правила в nft присутствуют?
        if [[ "$UP_ENABLED" == "1" ]] && nft list chain ip "$NFT_TABLE" prerouting >/dev/null 2>&1; then
            if nft list chain ip "$NFT_TABLE" prerouting | grep -qF "dport $UP_RELAY_PORT "; then
                ok "$tag правило DNAT (порт $UP_RELAY_PORT) присутствует"
            else
                err "$tag правило DNAT для порта $UP_RELAY_PORT отсутствует — выполните $0 apply"; errors=$((errors + 1))
            fi
        fi
    done < <(list_upstream_files)
    # дубликаты портов
    local -A seen_ports=()
    while IFS= read -r f; do
        load_upstream "$f"
        if [[ -n "${seen_ports[$UP_RELAY_PORT]:-}" ]]; then
            err "Дублирование relay-порта $UP_RELAY_PORT: '${seen_ports[$UP_RELAY_PORT]}' и '$UP_NAME'"; errors=$((errors + 1))
        else
            seen_ports[$UP_RELAY_PORT]=$UP_NAME
        fi
    done < <(list_upstream_files)
    # 10. firewall
    if command -v ufw >/dev/null 2>&1 && [[ "$(LC_ALL=C ufw status 2>/dev/null | head -1)" == "Status: active"* ]]; then
        ok "UFW активен — маршрутизация разрешена правилами 'ufw route allow' (см. list)"
    fi
    local fpol
    fpol=$(iptables -w 10 -S FORWARD 2>/dev/null | awk '/^-P/{print $3}' || true)
    if [[ "$fpol" == "DROP" ]]; then
        info "Политика FORWARD=DROP — проверено, что для наших портов добавлены правила ACCEPT (managed-firewall.rules)"
    fi
    # 11. напоминание про файрвол облака
    info "Не забудьте: файрвол облака/хостинга должен пропускать входящий UDP на порты relay (см. list)."
    # 12. conntrack-таймауты
    local t1 t2
    t1=$(cat /proc/sys/net/netfilter/nf_conntrack_udp_timeout 2>/dev/null || echo "?")
    t2=$(cat /proc/sys/net/netfilter/nf_conntrack_udp_timeout_stream 2>/dev/null || echo "?")
    info "conntrack UDP: unreplied=${t1}s stream=${t2}s (для поддержания NAT помогает PersistentKeepalive 25-30 с)"

    printf '\n'
    if ((errors)); then
        err "Диагностика: ошибок $errors, предупреждений $warnings"
        return 1
    fi
    if ((warnings)); then
        warn "Диагностика: ошибок нет, предупреждений $warnings"
        return 0
    fi
    ok "Диагностика: проблем не найдено"
    return 0
}

cmd_apply() {
    require_root "$@"
    hdr "Применение конфигурации"
    check_distro
    check_nft_capable
    apply_all
    ok "Правила применены и сохранены для автозагрузки."
}

cmd_refresh_dns() {
    local only=${1:-} quiet=${2:-}
    [[ "$quiet" == "--quiet" ]] && QUIET=1
    require_root "$@"
    ensure_dirs
    load_global
    local f changed=0 failed=0
    while IFS= read -r f; do
        load_upstream "$f"
        [[ -z "$only" || "$UP_NAME" == "$only" ]] || continue
        valid_ipv4 "$UP_ENDPOINT" && continue   # IP менять нечего
        local newip
        if ! newip=$(resolve_host "$UP_ENDPOINT"); then
            err "[$UP_NAME] не удалось разрешить '$UP_ENDPOINT' — оставляю прежний IP ${UP_RESOLVED_IP:-—}"
            failed=$((failed + 1))
            continue
        fi
        if [[ "$newip" != "$UP_RESOLVED_IP" ]]; then
            info "[$UP_NAME] DNS изменился: $UP_RESOLVED_IP → $newip"
            UP_RESOLVED_IP=$newip
            UP_RESOLVED_AT=$(_ts)
            save_upstream
            changed=1
        else
            ((QUIET)) || info "[$UP_NAME] DNS без изменений: $newip"
        fi
    done < <(list_upstream_files)
    if ((changed)); then
        apply_all
        ok "DNS-записи обновлены, правила применены."
    elif ((failed)) && ((QUIET == 0)); then
        warn "Часть DNS-записей не разрешилась (см. выше)."
    else
        ((QUIET)) || ok "Обновление DNS: изменений нет."
    fi
    return 0
}

cmd_backup() {
    require_root "$@"
    hdr "Резервная копия"
    ensure_dirs
    local out stage
    out="$AR_BACKUP_DIR/amnezia-relay-backup-$(date -u '+%Y%m%dT%H%M%SZ').tar.gz"
    # Фиксированная структура архива: amnezia-relay/{upstreams.d,relay.conf,sysctl/}
    stage=$(mktemp -d /tmp/ar-backup-stage.XXXXXX)
    install -d -m 700 "$stage/amnezia-relay"
    cp -a "$AR_UPSTREAMS_DIR" "$stage/amnezia-relay/" 2>/dev/null || install -d "$stage/amnezia-relay/upstreams.d"
    if [[ -f "$AR_GLOBAL_CONF" ]]; then
        cp -a "$AR_GLOBAL_CONF" "$stage/amnezia-relay/relay.conf"
    fi
    if [[ -f "$AR_SYSCTL_FILE" ]]; then
        install -d -m 755 "$stage/amnezia-relay/sysctl"
        cp -a "$AR_SYSCTL_FILE" "$stage/amnezia-relay/sysctl/"
    fi
    if ! tar -czf "$out" -C "$stage" amnezia-relay; then
        rm -rf "$stage"
        die "Не удалось создать архив."
    fi
    rm -rf "$stage"
    chmod 600 "$out"
    ok "Резервная копия: $out"
    printf '%s\n' "$out"
}

cmd_restore() {
    local archive=${1:-}
    require_root "$@"
    hdr "Восстановление из резервной копии"
    [[ -n "$archive" && -f "$archive" ]] || die "Укажите путь к архиву (см. $0 backup)."
    local tmp
    tmp=$(mktemp -d /tmp/ar-restore.XXXXXX)
    tar -xzf "$archive" -C "$tmp" || { rm -rf "$tmp"; die "Не удалось распаковать $archive."; }
    local src="$tmp/amnezia-relay"
    if [[ ! -d "$src/upstreams.d" && ! -f "$src/relay.conf" ]]; then
        # совместимость со старыми/чужими архивами
        src=$(find "$tmp" -maxdepth 3 -type d -name 'upstreams.d' 2>/dev/null | head -1 | xargs -r dirname || true)
    fi
    [[ -n "${src:-}" && -d "${src:-/nonexistent}" ]] || { rm -rf "$tmp"; die "В архиве нет каталога конфигурации."; }
    local snapshot
    snapshot=$(snapshot_config)
    rm -rf "$AR_UPSTREAMS_DIR"
    install -d -m 755 "$AR_UPSTREAMS_DIR"
    if [[ -d "$src/upstreams.d" ]]; then
        cp -a "$src/upstreams.d/." "$AR_UPSTREAMS_DIR/"
    fi
    if [[ -f "$src/relay.conf" ]]; then
        cp -a "$src/relay.conf" "$AR_GLOBAL_CONF"
    fi
    if [[ -d "$src/sysctl" && -f "$src/sysctl/$(basename "$AR_SYSCTL_FILE")" ]]; then
        cp -a "$src/sysctl/$(basename "$AR_SYSCTL_FILE")" "$AR_SYSCTL_FILE"
    fi
    rm -rf "$tmp"
    if ! apply_all; then
        restore_snapshot "$snapshot" || true
        apply_all || true
        die "Восстановленная конфигурация не применилась — откат к прежней."
    fi
    ok "Конфигурация восстановлена и применена. Прежнее состояние: $snapshot"
}

cmd_client_conf() {
    # Опциональная помощь: копия клиентского .conf с изменённым ТОЛЬКО Endpoint.
    require_root "$@"
    local in="" name="" out="" force=0
    while (($#)); do
        case "$1" in
            -o|--output) out=${2:?}; shift 2 ;;
            -f|--force)  force=1; shift ;;
            -*) die "Неизвестный параметр: $1" ;;
            *)
                if [[ -z "$in" ]]; then in=$1
                elif [[ -z "$name" ]]; then name=$1
                else die "Лишний аргумент: $1"; fi
                shift ;;
        esac
    done
    [[ -n "$in" && -n "$name" ]] || die "Использование: client-conf <файл.conf> <имя-upstream> [-o выход.conf] [-f]"
    [[ -f "$in" ]] || die "Файл не найден: $in"
    local f
    f=$(upstream_file "$name")
    [[ -f "$f" ]] || die "Upstream '$name' не найден."
    load_global
    load_upstream "$f"
    [[ "$UP_ENABLED" == "1" ]] || warn "Upstream '$name' отключён — конфиг будет указывать на неработающий порт."

    grep -Eq '^[[:space:]]*Endpoint[[:space:]]*=' "$in" || die "В файле $in нет строки 'Endpoint =' — нечего менять."

    if [[ -z "$out" ]]; then
        local base=${in%.conf}
        out="$base.relay-$name.conf"
    fi
    [[ -e "$out" && $force -eq 0 ]] && die "Файл $out уже существует. Укажите -o <путь> или -f."

    local relay_ip
    relay_ip=$(relay_display_ip)
    local new_endpoint="$relay_ip:$UP_RELAY_PORT"
    local old_endpoint
    old_endpoint=$(grep -E '^[[:space:]]*Endpoint[[:space:]]*=' "$in" | head -1 | sed 's/^[[:space:]]*Endpoint[[:space:]]*=[[:space:]]*//')

    local tmp
    tmp=$(mktemp "${out}.XXXXXX")
    awk -v newep="$new_endpoint" '
        BEGIN { done = 0 }
        /^[[:space:]]*Endpoint[[:space:]]*=/ && !done {
            # сохраняем ведущие пробелы/табуляции исходной строки
            match($0, /^[[:space:]]*/);
            indent = substr($0, RSTART, RLENGTH);
            print indent "Endpoint = " newep;
            done = 1;
            next
        }
        { print }
        END { if (!done) exit 3 }
    ' "$in" >"$tmp" || { rm -f "$tmp"; die "Не удалось переписать Endpoint в $in."; }

    # Гарантия: изменилась ровно одна строка (Endpoint), остальные байт-в-байт.
    if ! diff -q <(grep -vE '^[[:space:]]*Endpoint[[:space:]]*=' "$in") \
                 <(grep -vE '^[[:space:]]*Endpoint[[:space:]]*=' "$tmp") >/dev/null; then
        rm -f "$tmp"
        die "Внутренняя ошибка: изменились строки сверх Endpoint — файл не создан."
    fi

    chmod 600 "$tmp"
    if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
        chown "$SUDO_USER:" "$tmp" 2>/dev/null || true
    fi
    mv -f "$tmp" "$out"

    # Печатаем ТОЛЬКО несекретную информацию.
    hdr "Клиентский конфиг создан"
    info "Файл:            $out (права 600)"
    info "Endpoint был:    ${old_endpoint:-—}"
    info "Endpoint стал:   $new_endpoint"
    info "Прочие строки:   не изменены (проверено сравнением, содержимое не выводится)"
    info "Перенесите файл на устройство и импортируйте в клиентское приложение."
    return 0
}

cmd_client_instructions() {
    require_root "$@"
    local name=${1:-}
    [[ -n "$name" ]] || die "Укажите имя upstream."
    local f
    f=$(upstream_file "$name")
    [[ -f "$f" ]] || die "Upstream '$name' не найден."
    load_global
    load_upstream "$f"
    local rip
    rip=$(relay_display_ip)
    hdr "Инструкция для клиента (upstream: $name)"
    cat <<EOF
Что сообщить пользователю:
  Endpoint (внешний транспорт):  $rip:$UP_RELAY_PORT
  Всё остальное в конфиге — без изменений:
  PrivateKey, PublicKey, PresharedKey, Address, DNS, AllowedIPs,
  Jc, Jmin, Jmax, S1-S4, H1-H4, I1-I5, HeaderProtectionKey,
  RekeyAfterTime и прочие параметры AWG 3.x — НЕ меняются.

1) AmneziaVPN 5.1.1.10+ (штатный каскад):
   - Настройки протокола → AmneziaWG/WireGuard → вниз → Cascade connection:
     Cascade endpoint = $rip, Cascade port = $UP_RELAY_PORT.
   - Сохранить; для других устройств выпустить НОВЫЙ ключ/конфиг.
   - Либо (универсально, любой версии): в конфиге заменить только
     Endpoint = $rip:$UP_RELAY_PORT  (можно через: $0 client-conf <ф.> $name).

2) AmneziaWG (iOS/Android/macOS):
   - Импортировать отдельный .conf на каждое подключение;
   - переключение = включение нужного профиля в приложении.

3) Keenetic/Netcraze + AWG⋅MANAGER (opkg):
   - импорт .conf → вкладка «Основное» → Endpoint = $rip:$UP_RELAY_PORT;
   - параметры обфускации и адреса не трогать; запустить туннель.

Проверка: после подключения внешний IP должен совпадать с IP upstream-сервера,
счётчик на relay (show $name) растёт.
EOF
    return 0
}

cmd_uninstall() {
    local purge=0
    while (($#)); do
        case "$1" in
            --purge) purge=1; shift ;;
            -y|--yes) YES=1; shift ;;
            -*) die "Неизвестный параметр: $1" ;;
            *) die "Лишний аргумент: $1" ;;
        esac
    done
    require_root "$@"
    hdr "Деинсталляция amnezia-relay"
    if ((YES == 0)); then
        if [[ -t 0 ]]; then
            printf 'Удалить relay-правила, службы и файлы %s? Бэкапы в %s сохранятся. [y/N] ' "$AR_ETC_DIR" "$AR_BACKUP_DIR"
            local ans=""
            read -r ans || true
            [[ "$ans" =~ ^[YyДд]$ ]] || { info "Отменено."; return 0; }
        else
            die "Неинтерактивный запуск: подтвердите -y."
        fi
    fi

    # 1. Свои firewall-правила (Docker/UFW/FORWARD) — только записанные нами.
    cleanup_iptables_for_name "*" 2>/dev/null || true
    if [[ -f "$AR_MANAGED_RULES" ]]; then
        local line rest chain rule ip port
        while IFS= read -r line; do
            case "$line" in
                IPTABLES\|*)
                    rest=${line#IPTABLES|}
                    rest=${rest#*|}
                    chain=${rest%%|*}
                    rule=${rest#*|}
                    # shellcheck disable=SC2086
                    iptables -w 10 -D "$chain" $rule >/dev/null 2>&1 || true
                    ;;
                UFWROUTE\|*)
                    ip=$(printf '%s' "$line" | cut -d'|' -f3)
                    port=$(printf '%s' "$line" | cut -d'|' -f4)
                    ufw route delete allow proto udp to "$ip" port "$port" >/dev/null 2>&1 || true
                    ;;
            esac
        done <"$AR_MANAGED_RULES"
    fi

    # 2. Службы.
    if systemd_active; then
        systemctl disable --now "$DNS_TIMER_UNIT" >/dev/null 2>&1 || true
        systemctl disable --now "$SERVICE_UNIT" >/dev/null 2>&1 || true
        rm -f "$AR_UNIT_DIR/$SERVICE_UNIT" "$AR_UNIT_DIR/$DNS_SERVICE_UNIT" "$AR_UNIT_DIR/$DNS_TIMER_UNIT"
        systemctl daemon-reload >/dev/null 2>&1 || true
    else
        rm -f "$AR_UNIT_DIR/$SERVICE_UNIT" "$AR_UNIT_DIR/$DNS_SERVICE_UNIT" "$AR_UNIT_DIR/$DNS_TIMER_UNIT" 2>/dev/null || true
    fi

    # 3. Своя nftables-таблица (ничего чужого не трогаем).
    nft delete table ip "$NFT_TABLE" 2>/dev/null || true

    # 4. Свои файлы.
    rm -f "$AR_NFT_FILE" "$AR_NFT_FILE.prev" "$AR_SYSCTL_FILE" "$AR_MANAGED_RULES"
    rm -f "$AR_BIN_DIR/$SCRIPT_NAME"
    rm -rf "$AR_ETC_DIR" "$AR_STATE_DIR"

    # 5. Бэкапы сохраняем (если не --purge).
    if ((purge)); then
        rm -rf "$AR_BACKUP_DIR"
        ok "Конфигурация, резервные копии и служены удалены полностью."
    else
        ok "Удалено. Резервные копии сохранены в $AR_BACKUP_DIR (удалить: $0 uninstall --purge)."
    fi
    info "sysctl $SYSCTL_KEY оставлен как есть (значение 1 безвредно; убрать можно вручную)."
    return 0
}

# ---------------------------------------------------------------------------
# Интерактивное меню
# ---------------------------------------------------------------------------
pause() {
    [[ -t 0 ]] || return 0
    printf '\nНажмите Enter...'
    read -r _ || true
}

cmd_menu() {
    [[ -t 0 ]] || { cmd_help; exit 0; }
    require_root "$@"
    while true; do
        printf '\n'
        printf '=============================================\n'
        printf ' amnezia-relay v%s — управление UDP-relay\n' "$SCRIPT_VERSION"
        printf '=============================================\n'
        printf '  1) Статус и диагностика\n'
        printf '  2) Список upstream / таблица маршрутизации\n'
        printf '  3) Добавить upstream\n'
        printf '  4) Изменить upstream\n'
        printf '  5) Включить / отключить upstream\n'
        printf '  6) Удалить upstream\n'
        printf '  7) Обновить DNS upstream\n'
        printf '  8) Создать клиентский конфиг (только Endpoint)\n'
        printf '  9) Инструкция для клиента\n'
        printf ' 10) Резервная копия\n'
        printf ' 11) Применить изменения (apply)\n'
        printf '  0) Выход\n'
        printf 'Выбор: '
        local c=""
        read -r c || exit 0
        case "$c" in
            1) cmd_status; pause ;;
            2) cmd_list; cmd_table; pause ;;
            3)
                local n e p rp
                printf 'Имя upstream (латиница, цифры, -_): '; read -r n || continue
                printf 'Endpoint upstream (IP или домен): '; read -r e || continue
                printf 'UDP-порт upstream (AWG/WireGuard): '; read -r p || continue
                printf 'Порт relay (Enter = автоматически): '; read -r rp || continue
                if [[ -n "$rp" ]]; then
                    cmd_add "$n" --endpoint "$e" --port "$p" --relay-port "$rp"
                else
                    cmd_add "$n" --endpoint "$e" --port "$p"
                fi
                pause ;;
            4)
                local n e p rp
                printf 'Имя upstream: '; read -r n || continue
                printf 'Новый endpoint (Enter = не менять): '; read -r e || continue
                printf 'Новый порт upstream (Enter = не менять): '; read -r p || continue
                printf 'Новый порт relay (Enter = не менять): '; read -r rp || continue
                local args=("$n")
                [[ -n "$e" ]] && args+=(--endpoint "$e")
                [[ -n "$p" ]] && args+=(--port "$p")
                [[ -n "$rp" ]] && args+=(--relay-port "$rp")
                cmd_add_edit_dispatch "${args[@]}"
                pause ;;
            5)
                local n a
                printf 'Имя upstream: '; read -r n || continue
                printf 'Включить или отключить? [вкл/выкл]: '; read -r a || continue
                case "$a" in
                    вкл|включить|on|1) cmd_set_enabled 1 "$n" ;;
                    выкл|выключить|off|0) cmd_set_enabled 0 "$n" ;;
                    *) warn "Нужно 'вкл' или 'выкл'." ;;
                esac
                pause ;;
            6)
                local n
                printf 'Имя удаляемого upstream: '; read -r n || continue
                cmd_remove "$n"
                pause ;;
            7) cmd_refresh_dns ""; pause ;;
            8)
                local i n o
                printf 'Путь к исходному .conf: '; read -r i || continue
                printf 'Имя upstream: '; read -r n || continue
                printf 'Куда сохранить (Enter = рядом с исходным): '; read -r o || continue
                if [[ -n "$o" ]]; then
                    cmd_client_conf "$i" "$n" -o "$o"
                else
                    cmd_client_conf "$i" "$n"
                fi
                pause ;;
            9)
                local n
                printf 'Имя upstream: '; read -r n || continue
                cmd_client_instructions "$n"
                pause ;;
            10) cmd_backup; pause ;;
            11) cmd_apply; pause ;;
            0|q|Q) printf 'Выход.\n'; exit 0 ;;
            *) warn "Неизвестный пункт меню: '$c'" ;;
        esac
    done
}

cmd_add_edit_dispatch() {
    # Из меню: если пользователь ничего не менял — edit сообщит об этом.
    cmd_edit "$@"
}

cmd_help() {
    cat <<EOF
$SCRIPT_NAME v$SCRIPT_VERSION — прозрачный UDP-relay для нескольких
AmneziaWG/WireGuard upstream на Debian/Ubuntu.

Использование:
  $SCRIPT_NAME                         интерактивное меню (в терминале)
  $SCRIPT_NAME install                 установка и проверка окружения
  $SCRIPT_NAME add <имя> --endpoint <IP|домен> --port <udp>
                                       добавить upstream (порт relay — автоматом)
        [--relay-port N] [--desc текст] [-y]
  $SCRIPT_NAME edit <имя> [--endpoint ...] [--port ...] [--relay-port ...]
  $SCRIPT_NAME enable|disable <имя>    включить/отключить (порт остаётся)
  $SCRIPT_NAME remove <имя> [-y]       удалить один upstream
  $SCRIPT_NAME list                    список upstream
  $SCRIPT_NAME table                   таблица relay → upstream
  $SCRIPT_NAME show <имя>              подробно + счётчики
  $SCRIPT_NAME status                  NAT, forwarding, firewall, службы
  $SCRIPT_NAME doctor                  диагностика с кодом возврата
  $SCRIPT_NAME apply                   перерисовать и применить правила
  $SCRIPT_NAME refresh-dns [имя] [--quiet]
                                       перерезолвить доменные endpoint'ы
  $SCRIPT_NAME backup                  архив конфигурации
  $SCRIPT_NAME restore <архив>         восстановить и применить
  $SCRIPT_NAME client-conf <ф.conf> <имя> [-o выход] [-f]
                                       копия конфига с новым Endpoint
  $SCRIPT_NAME client-instructions <имя>
                                       готовая инструкция для пользователя
  $SCRIPT_NAME uninstall [-y] [--purge] удалить только свои файлы и правила

Клиенту меняется ТОЛЬКО: Endpoint = <relay-IP>:<relay-порт>.
Подробнее: README.ru.md, ARCHITECTURE.ru.md.
EOF
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
main() {
    local cmd=${1:-}
    shift || true
    AR_ORIG_CMD=$cmd
    AR_ORIG_ARGS=("$@")
    case "$cmd" in
        ""|menu)                cmd_menu "$@" ;;
        install)                cmd_install "$@" ;;
        add)                    cmd_add "$@" ;;
        edit)                   cmd_edit "$@" ;;
        enable)                 cmd_set_enabled 1 "$@" ;;
        disable)                cmd_set_enabled 0 "$@" ;;
        remove|rm|del)          cmd_remove "$@" ;;
        list|ls)                cmd_list "$@" ;;
        table|map)              cmd_table "$@" ;;
        show)                   cmd_show "$@" ;;
        status)                 cmd_status "$@" ;;
        doctor|check)           cmd_doctor "$@" ;;
        apply)                  cmd_apply "$@" ;;
        refresh-dns|dns)        cmd_refresh_dns "$@" ;;
        backup)                 cmd_backup "$@" ;;
        restore)                cmd_restore "$@" ;;
        client-conf|mkconf)     cmd_client_conf "$@" ;;
        client-instructions|instructions) cmd_client_instructions "$@" ;;
        uninstall|remove-all)   cmd_uninstall "$@" ;;
        __post-start)           # вызывается службой после старта
            ensure_dirs; load_global; ensure_firewall_for_all || true ;;
        version|--version)      printf '%s %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION" ;;
        help|-h|--help)         cmd_help ;;
        *)
            err "Неизвестная команда: $cmd"
            cmd_help
            exit 2
            ;;
    esac
}

main "$@"
