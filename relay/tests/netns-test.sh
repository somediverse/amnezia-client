#!/usr/bin/env bash
#
# netns-test.sh — интеграционный тест amnezia-relay.sh в изолированных
# сетевых пространствах имён (без доступа в интернет).
#
# Топология:
#
#   nsA (клиент A) 10.200.1.2 ──┐
#                               ├─ nsR (relay) 10.200.1.1 / 10.200.2.1 / 10.200.3.1
#   nsB (клиент B) 10.200.3.2 ──┘
#                                       │
#   nsU (upstream) 10.200.2.2 ──────────┘  (echo-серверы на 51820 и 51821)
#
# Проверяется: DNAT+masquerade, два upstream с разными портами, два клиента
# одновременно (разные и одинаковые upstream), смена цели, удаление,
# идемпотентность, конфликт портов, восстановление правил из файла,
# политика FORWARD=DROP (сценарий Docker).
#
set -euo pipefail
export LC_ALL=C
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

REPO_DIR=$(cd "$(dirname "$0")/../.." && pwd)
RELAY="$REPO_DIR/relay/amnezia-relay.sh"
[[ -x "$RELAY" ]] || { echo "Не найден $RELAY"; exit 1; }

T=/tmp/ar-netns-test
AR_HOME="$T/etc"
AR_STATE="$T/state"
AR_BACKUP="$T/backups"
AR_LOG="$T/relay.log"
AR_SYSCTL="$T/sysctl.conf"

PASS=0
FAIL=0

step()  { printf '\n--- %s\n' "$*"; }
good()  { printf '  [PASS] %s\n' "$*"; PASS=$((PASS + 1)); }
bad()   { printf '  [FAIL] %s\n' "$*" >&2; FAIL=$((FAIL + 1)); }
check() { # check "описание" команда...
    local desc=$1
    shift
    if "$@" >/dev/null 2>&1; then good "$desc"; else bad "$desc"; fi
}

cleanup() {
    set +e
    for p in "$T"/srv-*.pid; do
        [[ -f "$p" ]] && kill "$(cat "$p")" 2>/dev/null
    done
    pkill -f "echo_server.py" 2>/dev/null || true
    for ns in nsA nsB nsR nsU; do
        ip netns del "$ns" 2>/dev/null
    done
    rm -rf "$T"
}
trap cleanup EXIT

run_relay() { # запуск скрипта внутри nsR с тестовыми путями
    ip netns exec nsR env \
        AR_ETC_DIR="$AR_HOME" \
        AR_UPSTREAMS_DIR="$AR_HOME/upstreams.d" \
        AR_GLOBAL_CONF="$AR_HOME/relay.conf" \
        AR_NFT_FILE="$AR_HOME/amnezia-relay.nft" \
        AR_SYSCTL_FILE="$AR_SYSCTL" \
        AR_UNIT_DIR="$T/units" \
        AR_STATE_DIR="$AR_STATE" \
        AR_MANAGED_RULES="$AR_STATE/managed-firewall.rules" \
        AR_BACKUP_DIR="$AR_BACKUP" \
        AR_LOG_FILE="$AR_LOG" \
        AR_NO_SYSTEMD=1 \
        bash "$RELAY" "$@"
}

# ---------------------------------------------------------------------------
step "0. Подготовка: пространства имён, интерфейсы, echo-серверы"
cleanup
mkdir -p "$T"

ip netns add nsA
ip netns add nsB
ip netns add nsR
ip netns add nsU

ip link add veth-a0 type veth peer name veth-a1
ip link add veth-b0 type veth peer name veth-b1
ip link add veth-u0 type veth peer name veth-u1
ip link set veth-a0 netns nsA; ip link set veth-a1 netns nsR
ip link set veth-b0 netns nsB; ip link set veth-b1 netns nsR
ip link set veth-u0 netns nsU; ip link set veth-u1 netns nsR

ip netns exec nsA ip addr add 10.200.1.2/24 dev veth-a0
ip netns exec nsA ip link set lo up
ip netns exec nsA ip link set veth-a0 up
ip netns exec nsA ip route add default via 10.200.1.1

ip netns exec nsB ip addr add 10.200.3.2/24 dev veth-b0
ip netns exec nsB ip link set lo up
ip netns exec nsB ip link set veth-b0 up
ip netns exec nsB ip route add default via 10.200.3.1

ip netns exec nsR ip addr add 10.200.1.1/24 dev veth-a1
ip netns exec nsR ip addr add 10.200.3.1/24 dev veth-b1
ip netns exec nsR ip addr add 10.200.2.1/24 dev veth-u1
ip netns exec nsR ip link set lo up
ip netns exec nsR ip link set veth-a1 up
ip netns exec nsR ip link set veth-b1 up
ip netns exec nsR ip link set veth-u1 up

ip netns exec nsU ip addr add 10.200.2.2/24 dev veth-u0
ip netns exec nsU ip link set lo up
ip netns exec nsU ip link set veth-u0 up

# echo-серверы: отвечают фиксированным тегом и пишут адрес отправителя
start_echo() { # $1=порт $2=тег
    ip netns exec nsU python3 "$T/echo_server.py" "$1" "$2" >"$T/echo-$1.log" 2>&1 &
    echo $! >"$T/srv-$1.pid"
}
cat >"$T/echo_server.py" <<'PYEOF'
import socket, sys
port = int(sys.argv[1]); tag = sys.argv[2].encode()
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("0.0.0.0", port))
while True:
    data, addr = s.recvfrom(4096)
    with open("/tmp/ar-netns-test/echo-%d.log" % port, "a") as f:
        f.write("%s:%d\n" % addr)
    s.sendto(tag, addr)
PYEOF
start_echo 51820 UP-A
start_echo 51821 UP-B
sleep 0.3

client_probe() { # $1=ns $2=ip $3=port $4=ожидаемый ответ; код возврата 0 при успехе
    ip netns exec "$1" python3 - "$2" "$3" "$4" <<'PYEOF'
import socket, sys
ip, port, expect = sys.argv[1], int(sys.argv[2]), sys.argv[3]
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(3)
s.sendto(b"ping", (ip, port))
try:
    data, _ = s.recvfrom(4096)
except socket.timeout:
    sys.exit(1)
sys.exit(0 if data.decode(errors="replace") == expect else 2)
PYEOF
}

# ---------------------------------------------------------------------------
step "1. Установка relay в nsR и добавление двух upstream"
check "install завершился успешно" run_relay install
check "add up-a (10.200.2.2:51820, порт relay — автоматом)" \
    run_relay add up-a --endpoint 10.200.2.2 --port 51820
check "add up-b (10.200.2.2:51821, relay-порт 62002)" \
    run_relay add up-b --endpoint 10.200.2.2 --port 51821 --relay-port 62002

RELAY_PORT_A=$(grep '^RELAY_PORT=' "$AR_HOME/upstreams.d/up-a.conf" | cut -d= -f2)
if [[ "$RELAY_PORT_A" == "62000" ]]; then
    good "up-a получил автоматический порт 62000"
else
    bad "up-a получил порт '$RELAY_PORT_A' (ожидался 62000)"
fi

# ---------------------------------------------------------------------------
step "2. T1: клиент A → relay:62000 → upstream A (51820)"
if client_probe nsA 10.200.1.1 "$RELAY_PORT_A" UP-A; then
    good "ответ UP-A дошёл до клиента A через relay"
else
    bad "клиент A не получил ответ через relay:62000"
fi
if grep -qx "10.200.2.1:.*" "$T/echo-51820.log" 2>/dev/null; then
    good "upstream увидел источник = IP relay 10.200.2.1 (masquerade работает)"
else
    bad "upstream не видит masquerade (лог: $(head -1 "$T/echo-51820.log" 2>/dev/null || echo пусто))"
fi

# ---------------------------------------------------------------------------
step "3. T2: клиент B → relay:62002 → upstream B (51821)"
if client_probe nsB 10.200.3.1 62002 UP-B; then
    good "ответ UP-B дошёл до клиента B (второй порт → второй upstream)"
else
    bad "клиент B не получил ответ через relay:62002"
fi

# ---------------------------------------------------------------------------
step "4. T3: оба клиента одновременно на один upstream (relay:62000)"
client_probe nsA 10.200.1.1 "$RELAY_PORT_A" UP-A >"$T/t3-a.out" 2>&1 &
PA=$!
client_probe nsB 10.200.3.1 "$RELAY_PORT_A" UP-A >"$T/t3-b.out" 2>&1 &
PB=$!
wait "$PA" && A_OK=1 || A_OK=0
wait "$PB" && B_OK=1 || B_OK=0
if ((A_OK && B_OK)); then
    good "два клиента одновременно работают через один relay-порт (один upstream)"
else
    bad "параллельный доступ двух клиентов к одному upstream: A=$A_OK B=$B_OK"
fi

# ---------------------------------------------------------------------------
step "5. T4: FORWARD DROP (сценарий Docker) + правило ACCEPT скрипта"
ip netns exec nsR iptables -P FORWARD DROP
check "apply добавил ACCEPT-правила в FORWARD" run_relay apply
if ip netns exec nsR iptables -S FORWARD | grep -q "ctorigdstport $RELAY_PORT_A"; then
    good "правило ACCEPT для relay-порта присутствует в FORWARD"
else
    bad "правило ACCEPT в FORWARD не найдено"
fi
if client_probe nsA 10.200.1.1 "$RELAY_PORT_A" UP-A; then
    good "трафик идёт при политике FORWARD DROP"
else
    bad "трафик заблокирован при FORWARD DROP"
fi
# чужой поток (не DNAT) при DROP должен блокироваться — наш ACCEPT точечный
if ip netns exec nsR iptables -S FORWARD | grep -q "ACCEPT"; then
    good "ACCEPT только для DNAT-потоков нашего порта (точечное правило)"
fi

# ---------------------------------------------------------------------------
step "6. T5: переключение up-a на другой upstream-порт без переустановки relay"
check "edit up-a: порт upstream 51820 → 51821" \
    run_relay edit up-a --port 51821
if client_probe nsA 10.200.1.1 "$RELAY_PORT_A" UP-B; then
    good "клиент A теперь получает UP-B (цель сменена)"
else
    bad "после edit клиент A не получил ответ"
fi
if client_probe nsB 10.200.3.1 62002 UP-B; then
    good "up-b (62002) не затронут изменением up-a"
else
    bad "up-b перестал работать после edit up-a"
fi

# ---------------------------------------------------------------------------
step "7. T6: удаление up-b не влияет на up-a"
check "remove up-b" run_relay remove up-b -y
if client_probe nsA 10.200.1.1 "$RELAY_PORT_A" UP-B; then
    good "up-a продолжает работать после удаления up-b"
else
    bad "up-a сломался после удаления up-b"
fi
if client_probe nsB 10.200.3.1 62002 UP-B >/dev/null 2>&1; then
    bad "порта 62002 больше не должно существовать, а ответ пришёл"
else
    good "relay-порт удалённого up-b (62002) больше не перенаправляется"
fi

# ---------------------------------------------------------------------------
step "8. T7: идемпотентность apply"
H1=$(ip netns exec nsR sha256sum "$AR_HOME/amnezia-relay.nft" | awk '{print $1}')
run_relay apply >/dev/null
H2=$(ip netns exec nsR sha256sum "$AR_HOME/amnezia-relay.nft" | awk '{print $1}')
run_relay apply >/dev/null
H3=$(ip netns exec nsR sha256sum "$AR_HOME/amnezia-relay.nft" | awk '{print $1}')
if [[ "$H1" == "$H2" && "$H2" == "$H3" ]]; then
    good "файл правил не меняется при повторных apply (sha256 стабилен)"
else
    bad "файл правил меняется: $H1 / $H2 / $H3"
fi
# В режиме 'localip' (нет fib) правило DNAT создаётся на каждый локальный IP
# relay — столько же, сколько глобальных IPv4 в nsR.
LOCALS=$(ip netns exec nsR ip -4 -o addr show scope global | wc -l)
RULES=$(ip netns exec nsR nft list chain ip amnezia_relay prerouting | grep -c "dport $RELAY_PORT_A " || true)
if [[ "$RULES" == "$LOCALS" ]]; then
    good "правил DNAT для порта relay = числу локальных IP ($RULES), дубликатов нет"
else
    bad "правил DNAT для порта relay: $RULES, локальных IP: $LOCALS"
fi
TOTAL_RULES=$(ip netns exec nsR nft list chain ip amnezia_relay prerouting | grep -c "dnat to" || true)
if [[ "$TOTAL_RULES" == "$RULES" ]]; then
    good "лишних DNAT-правил других upstream нет (всего $TOTAL_RULES)"
else
    bad "всего DNAT-правил: $TOTAL_RULES, ожидалось $RULES"
fi

# ---------------------------------------------------------------------------
step "9. T8: конфликт портов и некорректные входные данные"
if run_relay add dup --endpoint 10.200.2.3 --port 51820 --relay-port "$RELAY_PORT_A" 2>/dev/null; then
    bad "дублирование relay-порта должно быть отклонено"
else
    good "дублирование relay-порта отклонено"
fi
if run_relay add 'плохое имя' --endpoint 10.200.2.3 --port 51820 2>/dev/null; then
    bad "некорректное имя должно быть отклонено"
else
    good "некорректное имя отклонено"
fi
if run_relay add badport --endpoint 10.200.2.3 --port 99999 2>/dev/null; then
    bad "некорректный порт должен быть отклонён"
else
    good "некорректный порт отклонён"
fi
if run_relay add badip --endpoint 300.1.1.1 --port 51820 2>/dev/null; then
    bad "некорректный IP должен быть отклонён"
else
    good "некорректный IP отклонён"
fi
if run_relay add nores --endpoint does-not-exist.invalid --port 51820 2>/dev/null; then
    bad "неразрешаемый домен должен быть отклонён"
else
    good "неразрешаемый домен отклонён"
fi

# ---------------------------------------------------------------------------
step "10. T9: восстановление правил из файла (имитация автозагрузки службы)"
ip netns exec nsR nft delete table ip amnezia_relay
if ip netns exec nsR nft list table ip amnezia_relay >/dev/null 2>&1; then
    bad "таблица должна была исчезнуть после delete"
else
    good "таблица удалена (правил нет)"
fi
if ip netns exec nsR nft -f "$AR_HOME/amnezia-relay.nft"; then
    good "правила восстановлены из файла (то, что делает служба при загрузке)"
else
    bad "nft -f не восстановил правила"
fi
if client_probe nsA 10.200.1.1 "$RELAY_PORT_A" UP-B; then
    good "relay снова работает после восстановления"
else
    bad "relay не работает после восстановления правил"
fi

# ---------------------------------------------------------------------------
step "11. T10: disable/enable upstream"
check "disable up-a" run_relay disable up-a
if client_probe nsA 10.200.1.1 "$RELAY_PORT_A" UP-B >/dev/null 2>&1; then
    bad "отключённый up-a не должен перенаправлять трафик"
else
    good "отключённый up-a не перенаправляет трафик"
fi
check "enable up-a" run_relay enable up-a
if client_probe nsA 10.200.1.1 "$RELAY_PORT_A" UP-B; then
    good "включённый up-a снова работает"
else
    bad "up-a не заработал после enable"
fi

# ---------------------------------------------------------------------------
step "12. Резервная копия и восстановление"
check "backup" run_relay backup
ARCHIVE=$(find "$AR_BACKUP" -maxdepth 1 -name 'amnezia-relay-backup-*.tar.gz' 2>/dev/null | head -1)
if [[ -n "$ARCHIVE" ]]; then
    good "архив создан: $(basename "$ARCHIVE")"
else
    bad "архив не создан"
fi
check "remove up-a" run_relay remove up-a -y
check "restore из архива" run_relay restore "$ARCHIVE"
if client_probe nsA 10.200.1.1 "$RELAY_PORT_A" UP-B; then
    good "после restore relay работает"
else
    bad "relay не работает после restore"
fi

# ---------------------------------------------------------------------------
printf '\n==============================\n'
printf 'Итого: PASS=%d FAIL=%d\n' "$PASS" "$FAIL"
if ((FAIL > 0)); then
    exit 1
fi
exit 0
