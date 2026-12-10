# ПРАВИЛА (читать в начале каждого шага, в т.ч. после «продолжи»/«continue»)
1. Источник истины — этот файл `./AGENT_STATE.md`, а не память чата.
2. Начало шага: прочитать этот файл; нет файла — создать по цели; возобновиться с первого пункта не-DONE; план не составлять заново; DONE не повторять без доказательства их неверности.
3. Первая строка ответа: `Resuming from: <id и название>` (или `Starting: <id и название>` — первый ход новой задачи).
4. Обновлять этот файл ПОСЛЕ каждого выполненного шага и ДО следующей реализации, строго в формате ниже.
5. Рабочий цикл: прочитать → TODO→IN_PROGRESS → минимальные изменения → запустить verify из задачи → честная запись в # Log → DONE/BLOCKED → обновить файл. Только одна задача IN_PROGRESS.
6. Проверки: не заявлять о пройденных тестах, если не запускал; проверять только то, на что влияет задача; новое не ломать существующее; если проверка невозможна — IN_PROGRESS с причиной, не DONE.
7. Ответ пользователю кратко: Resuming/Starting → что готово (ID) → проверка (команда → pass/fail) → далее (ID + одно действие). Без эссе.
8. Правила отменяются только лично пользователем в чате.

# Goal
Исследовать схему подключения AmneziaWG через промежуточный Linux-сервер (по официальной инструкции Cascade connection и независимым источникам) и реализовать рабочее решение для использования одного relay-сервера несколькими upstream AmneziaWG/WireGuard-серверами: прозрачный UDP-relay (без завершения туннеля и без приватных ключей), чтобы клиенты переключались между upstream или работали одновременно с разных устройств, включая клиентов, умеющих лишь импортировать/редактировать AWG-конфиг. Требуются: рабочий Bash-скрипт с интерактивным меню, README на русском, исправленный самостоятельный блок команд для ручной настройки, разбор исходной инструкции с источниками, инструкции для клиентов (AmneziaVPN 5.1.1.10, AmneziaWG iOS, Keenetic/Netcraze с AWG⋅MANAGER) и отчёт о фактически выполненных проверках. Основная работа выполнена; сейчас пользователь готовит полный обзор relay bash-кода с возможными дополнениями — их нужно будет внедрить в код.

# Locked decisions
- Прозрачный UDP relay = DNAT + masquerade на nftables, без терминирования WG на relay: не нужны приватные ключи, не зависит от каскадной функции приложения (обосновано в ANALYSIS.ru.md: каскад в коде клиента = подмена hostName/port).
- Схема согласованного маскарада через `ct mark 0x0a11e901` (prerouting ставит, postrouting матчит вместе с ip daddr/upstream-портом): `ct original proto-dst` не парсится в nft 1.0.6 (Debian 12) — проверено `nft --check`.
- Один внешний UDP-порт relay на upstream (мультиплексор L4); несколько клиентов на один порт поддерживает conntrack — отдельные порты на клиента не нужны.
- DNAT-guard: `fib daddr type local`, при отсутствии поддержки в ядре — явный `ip daddr <локальный IP>` (fallback тестируется в песочнице); после смены локальных IP нужен `apply`.
- Изоляция: собственные `table ip amnezia_relay`, `/etc/amnezia-relay/`, `/etc/sysctl.d/99-amnezia-relay.conf`, `amnezia-relay.service` + таймер `amnezia-relay-dns.timer`, `/usr/local/sbin/amnezia-relay`; `flush ruleset` и замена чужого firewall запрещены; удаление только своих файлов и правил из `managed-firewall.rules`.
- Поддерживаемые ОС: Debian 10+, Ubuntu 18.04+ и производные (ID/ID_LIKE); на неподдерживаемой — выход до изменений.
- В клиентском конфиге меняется ТОЛЬКО `Endpoint = <relay-IP>:<relay-порт>`; ключи/Address/AllowedIPs/Jc…H4/I1…I5/HeaderProtectionKey не трогаются (исключение — отдельный peer-конфиг на каждое устройство при двух устройствах с одним конфигом).
- Ручной блок — отдельный файл `relay/manual-relay-block.sh` (таблица `amnezia_cascade`, служба `amnezia-cascade.service`); не запускать одновременно с `amnezia-relay.sh`.
- Файлы deliverables лежат в `relay/` репозитория; работа только в ветке `arena/db6c995f-amnezia-client`.

# Tasks
- [x] T1 Разбор официальной инструкции Cascade + проверка источников (URL, классификация фактов) | status: DONE | verify: test -f relay/ANALYSIS.ru.md && grep -c "docs.amnezia.org" relay/ANALYSIS.ru.md
- [x] T2 Проектирование схемы для нескольких upstream: таблица соответствия, NAT, все вопросы задания 2 | status: DONE | verify: test -f relay/ARCHITECTURE.ru.md
- [x] T3 Реализация relay/amnezia-relay.sh (меню, add/edit/enable/disable/remove/list/table/show/status/doctor/apply/refresh-dns/backup/restore/client-conf/uninstall) | status: DONE | verify: bash -n relay/amnezia-relay.sh && shellcheck -x relay/amnezia-relay.sh
- [x] T4 README на русском с инструкциями для AmneziaVPN/iOS/Keenetic и примером 2×2 | status: DONE | verify: test -f relay/README.ru.md
- [x] T5 Исправленный самостоятельный блок команд relay/manual-relay-block.sh (multi-upstream замена официального) | status: DONE | verify: bash -n relay/manual-relay-block.sh && shellcheck -x relay/manual-relay-block.sh
- [x] T6 Отчёт о фактически выполненных проверках + чек-лист приёмки | status: DONE | verify: test -f relay/TEST-REPORT.ru.md
- [x] T7 Интеграционные тесты NAT в netns (relay/tests/netns-test.sh) | status: DONE | verify: sudo bash relay/tests/netns-test.sh → PASS=38 FAIL=0
- [x] T8 Заполнение AGENT_STATE.md по правилам пользователя | status: DONE | verify: test -f AGENT_STATE.md && grep -c "^# " AGENT_STATE.md
- [ ] T9 Внедрить дополнения из полного обзора пользователя в relay bash-код, не сломав существующее | status: TODO | verify: bash -n relay/amnezia-relay.sh && shellcheck -x relay/amnezia-relay.sh && sudo bash relay/tests/netns-test.sh → PASS=38 FAIL=0

# Log
- 1 (2026-12-10): получен полный текст задачи; fetch официальной инструкции docs.amnezia.org совпал с предоставленной; найден cascade в коде клиента | check: grep -rn cascade client/ | result: pass — connectionController.cpp:293-299 подменяет hostName/port, каскад ≠ отдельный протокол
- 2 (2026-12-10): проверка nft-синтаксиса: официальный блок падает на ct original proto-dst; fib без модуля в песочнице | check: sudo nft --check -f /tmp/off.nft | result: fail для официального блока → принята схема ct mark ( Locked decision )
- 3 (2026-12-10): создан relay/amnezia-relay.sh v1.0.0 | check: bash -n + shellcheck 0.11.0 | result: pass — 0 замечаний
- 4 (2026-12-10): функциональный прогон выявил баги: потеря --relay-port (load_upstream затирал UP_*), ((errors++)) под set -e, awk $4 вместо $3 для -P FORWARD, re-exec sudo терял команду, лог без root, двойной hdr | check: повторные прогоны add/edit/doctor | result: pass — исправлено
- 5 (2026-12-10): написан relay/tests/netns-test.sh; первый прогон PASS=27/FAIL=9 (не добавлялся ACCEPT в FORWARD DROP) | check: sudo bash relay/tests/netns-test.sh | result: pass после фикса awk $3 — итог PASS=38 FAIL=0
- 6 (2026-12-10): client-conf, backup/restore, меню (pty), полный цикл корневого ns, doctor=0 | check: diff client.conf client.relay-a.conf; systemctl restart amnezia-relay.service | result: pass — меняется ровно строка Endpoint, права 600, правила живут после перезапуска службы
- 7 (2026-12-10): manual-relay-block.sh: валидации (пусто/мismatch/IP/домен), успех с 2 upstream, идемпотентный повтор, занятый порт → exit 1 | check: sudo bash /tmp/mb-ok.sh + ss-конфликт | result: pass
- 8 (2026-12-10): созданы ANALYSIS.ru.md, ARCHITECTURE.ru.md, README.ru.md, TEST-REPORT.ru.md; uninstall оставил систему чистой, /etc/hosts очищен | check: nft list tables; git status | result: pass — только relay/ в git
- 9 (2026-12-10): коммит и пуш в ветку сессии | check: git push origin arena/db6c995f-amnezia-client | result: pass — 71ced81, новая ветка на origin
- 10 (2026-12-10T~17:00Z): пользователь подтвердил предварительно: relay работает для одного upstream; запрошен файл состояния и правила | check: test -f AGENT_STATE.md && grep -c "^# " | result: pass — файл создан (7 секций), T8 DONE
- 11 (2026-12-10T~17:05Z): push отклонён (non-fast-forward): локальная ветка была разделена с origin (relay/ — untracked, 71ced81 только на origin) | check: git rebase origin/arena/db6c995f-amnezia-client && git push | result: pass — история 7b73625→71ced81→311b725, relay/ идентичен origin, exe-биты 755 сохранены

# Next
T9 — ждать от пользователя полный обзор relay bash-кода с дополнениями; по получении: сверить со списком задач, внести минимальные изменения в relay/amnezia-relay.sh, прогнать verify T9 (bash -n, shellcheck, netns-тест), обновить этот файл.

# Do not repeat
- `sudo apt-get update` / установка пакетов через apt — сеть до deb.debian.org заблокирована в песочнице; использовать уже установленные инструменты
- загрузка shellcheck с GitHub releases (release-assets.githubusercontent.com) — соединение обрывается; рабочий способ: pypi `shellcheck-py` в venv (/tmp/scvenv/bin/shellcheck, v0.11.0)
- одноразовый (one-liner) синтаксис nft `table x { chain c { … } }` — ошибка парсера; только многострочный формат блоков
- `ct original proto-dst` / `ct proto-dst` на nft 1.0.6 — «Can't parse symbolic invalid expressions»; использовать ct mark
- `fib daddr type local` в песочнице — ENOENT (нет nft_fib_ipv4); в рендере нужен fallback `ip daddr`
- `((var++))` при var=0 внутри set -e — немедленно завершает скрипт; писать `var=$((var + 1))`
- `awk '{print $4}'` для строки `-P FORWARD DROP` — DROP это поле $3
- grep по выводу `iptables -S` в поиске `--ctproto udp` — iptables печатает `--ctproto 17`
- присваивать значения UP_* до/после циклов с load_upstream без полного восстановления — load_upstream затирает все глобальные поля (включая RELAY_PORT)
- повторный запуск bash-команды после timeout без изменения условий — тот же результат
