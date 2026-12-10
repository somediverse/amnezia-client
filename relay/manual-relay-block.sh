#!/usr/bin/env bash
# =============================================================================
# Ручная настройка промежуточного сервера (relay) для ОДНОГО ИЛИ НЕСКОЛЬКИХ
# upstream AmneziaWG/WireGuard-серверов. Замена официального блока команд
# Cascade connection (docs.amnezia.org) — с исправлениями см. ANALYSIS.ru.md.
#
# Как использовать:
#   1. Скопируйте весь блок в текстовый редактор.
#   2. Заполните три переменные в первых строках (значения через ПРОБЕЛ,
#      количество должно совпадать: i-й порт relay → i-й upstream).
#   3. Вставьте в терминал с SSH-подключением к промежуточному серверу
#      под root (или после sudo -i).
#
# Ключевые отличия от исходного блока:
#   - поддержка НЕСКОЛЬКИХ upstream (несколько портов relay);
#   - DNAT-правило ограничено локальными адресами (fib, с запасным
#     вариантом ip daddr, если ядро не поддерживает fib);
#   - согласованный маскарад через ct mark (вместе ct original proto-dst,
#     который не парсится в nft 1.0.6 Debian 12 — см. ANALYSIS.ru.md);
#   - валидация входных данных и занятости портов ДО изменений;
#   - nft --check и бэкап прошлого файла правил ДО применения;
#   - идемпотентно: повторный запуск не дублирует правила;
#   - ufw: delete с || true (в исходном блоке падение под set -e);
#   - точечные правила ACCEPT в FORWARD/DOCKER-USER только для наших портов.
#
# НЕ запускайте этот блок одновременно с amnezia-relay.sh (разные таблицы
# nftables будут конкурировать за одни и те же порты).
# =============================================================================
(
set -eu

# --- ЗАПОЛНИТЕ (значения через пробел, по одному на каждый upstream) --------
CASCADE_PORTS=        # например: 62001 62002
EXIT_IPS=             # например: 203.0.113.7 198.51.100.9
EXIT_PORTS=           # например: 51820 51821
# ---------------------------------------------------------------------------

: "${CASCADE_PORTS:?Заполните CASCADE_PORTS (UDP-порты relay через пробел)}" \
  "${EXIT_IPS:?Заполните EXIT_IPS (IPv4 upstream-серверов через пробел)}" \
  "${EXIT_PORTS:?Заполните EXIT_PORTS (UDP-порты upstream через пробел)}"

CT_MARK=0x0a11e902
NFT_FILE=/etc/amnezia-cascade.nft
UNIT_FILE=/etc/systemd/system/amnezia-cascade.service
SYSCTL_FILE=/etc/sysctl.d/99-amnezia-cascade.conf
BACKUP_DIR=/var/backups/amnezia-cascade

read -ra CPORTS <<<"$CASCADE_PORTS"
read -ra EIPS <<<"$EXIT_IPS"
read -ra EPORTS <<<"$EXIT_PORTS"

if ((${#CPORTS[@]} == 0)); then
    printf '%s\n' 'CASCADE_PORTS пуст — укажите хотя бы один порт.' >&2
    exit 1
fi
if ((${#CPORTS[@]} != ${#EIPS[@]})) || ((${#CPORTS[@]} != ${#EPORTS[@]})); then
    printf '%s\n' "Количество значений должно совпадать: портов relay=${#CPORTS[@]}, IP=${#EIPS[@]}, портов upstream=${#EPORTS[@]}." >&2
    exit 1
fi

is_ipv4() {
    local ip=$1 o
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -ra _o <<<"$ip"
    for o in "${_o[@]}"; do ((10#$o <= 255)) || return 1; done
    return 0
}

is_port() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }

i=0
declare -A _seen_cport=() _seen_target=()
while ((i < ${#CPORTS[@]})); do
    cp=${CPORTS[$i]}
    ip=${EIPS[$i]}
    ep=${EPORTS[$i]}
    if ! is_port "$cp"; then
        printf '%s\n' "Некорректный порт relay: '$cp' (позиция $((i + 1)))." >&2
        exit 1
    fi
    if ! is_port "$ep"; then
        printf '%s\n' "Некорректный порт upstream: '$ep' (позиция $((i + 1)))." >&2
        exit 1
    fi
    if ! is_ipv4 "$ip"; then
        printf '%s\n' "Некорректный IPv4 upstream: '$ip' (позиция $((i + 1))). Укажите именно IP-адрес, не домен (для доменов используйте amnezia-relay.sh)." >&2
        exit 1
    fi
    if [[ -n "${_seen_cport[$cp]:-}" ]]; then
        printf '%s\n' "Порт relay $cp указан дважды (позиции ${_seen_cport[$cp]} и $((i + 1)))." >&2
        exit 1
    fi
    _seen_cport[$cp]=$((i + 1))
    i=$((i + 1))
done

# Занятость портов локальными программами (relay не слушает сокет, но порт
# не должен принадлежать другому сервису).
if command -v ss >/dev/null 2>&1; then
    for cp in "${CPORTS[@]}"; do
        if [ -n "$(ss -Hlun "sport = :$cp" 2>/dev/null)" ]; then
            printf '%s\n' "UDP-порт $cp уже занят другой программой. Выберите другой порт." >&2
            exit 1
        fi
    done
fi

# --- Docker: определение цепочки для точечных ACCEPT-правил ----------------
CASCADE_DOCKER_UNIT=''
CASCADE_DOCKER_EXEC=''
CASCADE_DOCKER_WANTED_BY=''
DOCKER_CHAIN=''
if command -v docker >/dev/null 2>&1; then
    if ! docker info >/dev/null; then
        printf '%s\n' 'Не удалось подключиться к Docker. Проверьте, запущен ли он.' >&2
        exit 1
    fi
    CASCADE_DOCKER_BACKEND=$(docker info --format '{{.FirewallBackend.Driver}}' 2>/dev/null) || CASCADE_DOCKER_BACKEND=iptables
    case "$CASCADE_DOCKER_BACKEND" in
        iptables | '') DOCKER_CHAIN='DOCKER-USER' ;;
        nftables) DOCKER_CHAIN='FORWARD' ;;
        *)
            printf '%s\n' "Неизвестный механизм фильтрации Docker: $CASCADE_DOCKER_BACKEND" >&2
            exit 1
            ;;
    esac
    if ! iptables -w 10 -S "$DOCKER_CHAIN" >/dev/null 2>&1; then
        printf '%s\n' "Не удалось проверить цепочку $DOCKER_CHAIN. Проверьте состояние Docker и iptables." >&2
        exit 1
    fi
    CASCADE_DOCKER_UNIT='After=docker.service
Requires=docker.service
PartOf=docker.service'
    CASCADE_DOCKER_WANTED_BY=docker.service
elif systemctl cat docker.service >/dev/null 2>&1; then
    printf '%s\n' 'Обнаружена служба Docker, но команда docker недоступна. Проверьте установку Docker.' >&2
    exit 1
fi

# --- nftables ---------------------------------------------------------------
if ! command -v nft >/dev/null 2>&1; then
    apt-get update
    apt-get install -y nftables
fi
if ! nft list tables >/dev/null 2>&1; then
    printf '%s\n' 'nftables не работает в ядре (nft list tables завершился ошибкой). Изменения не вносились.' >&2
    exit 1
fi

# Поддержка 'fib daddr type local': если нет — ограничиваем DNAT явными
# локальными адресами (перечисляются все текущие глобальные IPv4).
FIB_OK=0
_fib_probe=$(mktemp /tmp/cascade-fib.XXXXXX)
cat >"$_fib_probe" <<'PROBE'
table ip cascade_fib_probe {
	chain c {
		type nat hook prerouting priority -101; policy accept;
		fib daddr type local udp dport 61997 counter accept
	}
}
PROBE
if nft --check -f "$_fib_probe" >/dev/null 2>&1; then
    FIB_OK=1
fi
rm -f "$_fib_probe"

LOCAL_IPS=''
if [ "$FIB_OK" -eq 0 ]; then
    LOCAL_IPS=$(ip -4 -o addr show scope global | awk '{split($4, a, "/"); print a[1]}' | sort -u)
    if [ -z "$LOCAL_IPS" ]; then
        printf '%s\n' 'Ядро не поддерживает fib, а глобальных IPv4 не найдено — DNAT невозможен.' >&2
        exit 1
    fi
fi

# --- sysctl: пересылка пакетов ---------------------------------------------
echo 'net.ipv4.ip_forward=1' >"$SYSCTL_FILE"
sysctl -q -p "$SYSCTL_FILE"

# --- Рендер правил (собственная таблица; НИКОГДА не используем flush ruleset)
install -d -m 700 "$BACKUP_DIR"
if [ -f "$NFT_FILE" ]; then
    cp -a "$NFT_FILE" "$BACKUP_DIR/amnezia-cascade.nft.bak-$(date -u '+%Y%m%dT%H%M%S')"
fi

TMP_NFT=$(mktemp /tmp/cascade-nft.XXXXXX)
{
    printf '# Сгенерировано ручным блоком amnezia-cascade. Не редактируйте вручную.\n'
    printf 'add table ip amnezia_cascade\n'
    printf 'flush table ip amnezia_cascade\n'
    printf '\ntable ip amnezia_cascade {\n'
    printf '\tchain prerouting {\n'
    printf '\t\ttype nat hook prerouting priority -101; policy accept;\n'
    i=0
    while ((i < ${#CPORTS[@]})); do
        cp=${CPORTS[$i]}
        ip=${EIPS[$i]}
        ep=${EPORTS[$i]}
        if [ "$FIB_OK" -eq 1 ]; then
            printf '\t\t# relay %s -> %s:%s\n' "$cp" "$ip" "$ep"
            printf '\t\tfib daddr type local udp dport %s counter ct mark set %s dnat to %s:%s\n' \
                "$cp" "$CT_MARK" "$ip" "$ep"
        else
            for lip in $LOCAL_IPS; do
                printf '\t\t# relay %s @%s -> %s:%s\n' "$cp" "$lip" "$ip" "$ep"
                printf '\t\tudp dport %s ip daddr %s counter ct mark set %s dnat to %s:%s\n' \
                    "$cp" "$lip" "$CT_MARK" "$ip" "$ep"
            done
        fi
        i=$((i + 1))
    done
    printf '\t}\n'
    printf '\n\tchain postrouting {\n'
    printf '\t\ttype nat hook postrouting priority 99; policy accept;\n'
    # MASQUERADE только для потоков, помеченных НАШИМ ct mark, и только
    # до конкретного upstream (повторные цели не дублируем).
    i=0
    while ((i < ${#CPORTS[@]})); do
        ip=${EIPS[$i]}
        ep=${EPORTS[$i]}
        target="$ip:$ep"
        if [ -z "${_seen_target[$target]:-}" ]; then
            _seen_target[$target]=1
            printf '\t\tct mark %s ip daddr %s udp dport %s counter masquerade\n' \
                "$CT_MARK" "$ip" "$ep"
        fi
        i=$((i + 1))
    done
    printf '\t}\n'
    printf '}\n'
} >"$TMP_NFT"

if ! nft --check -f "$TMP_NFT" >/dev/null 2>&1; then
    printf '%s\n' 'nft отклонил сгенерированные правила (изменения не применены):' >&2
    nft --check -f "$TMP_NFT" >&2 || true
    rm -f "$TMP_NFT"
    exit 1
fi
install -m 644 "$TMP_NFT" "$NFT_FILE"
rm -f "$TMP_NFT"
nft --file "$NFT_FILE"

# --- Docker/FORWARD: точечные ACCEPT только для наших портов ---------------
DOCKER_EXEC_CMDS=''
for cp in "${CPORTS[@]}"; do
    if [ -n "$DOCKER_CHAIN" ]; then
        DOCKER_EXEC_CMDS="${DOCKER_EXEC_CMDS}/usr/sbin/iptables -w 10 -C $DOCKER_CHAIN -m conntrack --ctproto udp --ctorigdstport $cp --ctstate DNAT -j ACCEPT 2>/dev/null || /usr/sbin/iptables -w 10 -I $DOCKER_CHAIN 1 -m conntrack --ctproto udp --ctorigdstport $cp --ctstate DNAT -j ACCEPT; "
    fi
    # Политика FORWARD DROP без Docker — всё равно разрешаем наши DNAT-потоки.
    if [ -z "$DOCKER_CHAIN" ]; then
        _fpol=$(iptables -w 10 -S FORWARD 2>/dev/null | awk '/^-P/{print $3}' || true)
        if [ "$_fpol" = "DROP" ]; then
            iptables -w 10 -C FORWARD -m conntrack --ctproto udp --ctorigdstport "$cp" --ctstate DNAT -j ACCEPT 2>/dev/null \
                || iptables -w 10 -I FORWARD 1 -m conntrack --ctproto udp --ctorigdstport "$cp" --ctstate DNAT -j ACCEPT
        fi
    fi
done
if [ -n "$DOCKER_CHAIN" ] && [ -n "$DOCKER_EXEC_CMDS" ]; then
    CASCADE_DOCKER_EXEC="ExecStart=/bin/sh -c '$DOCKER_EXEC_CMDS'"
fi

# --- UFW: разрешить маршрутизацию к каждому upstream ------------------------
if command -v ufw >/dev/null 2>&1; then
    UFW_STATUS=$(LC_ALL=C ufw status 2>/dev/null | head -1 || true)
    case "$UFW_STATUS" in
        "Status: active")
            i=0
            while ((i < ${#CPORTS[@]})); do
                # delete с || true: в исходном блоке отсутствие правила
                # прерывало выполнение под set -e.
                ufw route delete allow proto udp to "${EIPS[$i]}" port "${EPORTS[$i]}" >/dev/null 2>&1 || true
                ufw route allow proto udp to "${EIPS[$i]}" port "${EPORTS[$i]}" >/dev/null
                i=$((i + 1))
            done
            ;;
    esac
fi

# --- Служба: применение после каждой перезагрузки ---------------------------
cat >"$UNIT_FILE" <<EOF
[Unit]
Description=Amnezia cascade UDP forwarding (multi-upstream)
After=network-online.target
Wants=network-online.target
$CASCADE_DOCKER_UNIT

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=/usr/sbin/nft --check --file $NFT_FILE
ExecStartPre=/usr/sbin/sysctl -w net.ipv4.ip_forward=1
ExecStart=/usr/sbin/nft --file $NFT_FILE
$CASCADE_DOCKER_EXEC

[Install]
WantedBy=multi-user.target $CASCADE_DOCKER_WANTED_BY
EOF

systemctl daemon-reload
systemctl enable amnezia-cascade.service >/dev/null 2>&1
systemctl restart amnezia-cascade.service
systemctl is-active amnezia-cascade.service

printf '\n%s\n' 'Готово. Таблица соответствия (relay → upstream):'
i=0
while ((i < ${#CPORTS[@]})); do
    printf '  UDP-порт relay %s  →  %s:%s\n' "${CPORTS[$i]}" "${EIPS[$i]}" "${EPORTS[$i]}"
    i=$((i + 1))
done
printf '%s\n' "IP этого сервера укажите в клиенте как Endpoint (порт = порт relay)."
printf '%s\n' "Откройте в файрволе облака входящий UDP: ${CPORTS[*]}"
printf '%s\n' "Клиенту меняется ТОЛЬКО Endpoint = <IP_relay>:<порт relay>; ключи и обфускация не трогаются."
)
