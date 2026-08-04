#!/usr/bin/bash

set -Eeuo pipefail
IFS=$'\n\t'

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
readonly PROJECT_DIR

fail() {
    printf 'smoke: ERROR: %s\n' "$*" >&2
    exit 1
}

for script in \
    "${PROJECT_DIR}/src/update-mincifry-ca" \
    "${PROJECT_DIR}/install.sh" \
    "${PROJECT_DIR}/uninstall.sh" \
    "${PROJECT_DIR}/tests/smoke.sh"; do
    bash -n "${script}"
done

jq -e '.policies.SecurityDevices.Add["System Trust"] | type == "string"' \
    "${PROJECT_DIR}/firefox/policies.json" >/dev/null

grep -q '^OnCalendar=daily$' "${PROJECT_DIR}/systemd/mincifry-ca-update.timer" || fail 'Таймер должен запускаться ежедневно'
grep -q '^Persistent=yes$' "${PROJECT_DIR}/systemd/mincifry-ca-update.timer" || fail 'Таймер должен компенсировать пропущенные запуски'
grep -q '^ProtectSystem=strict$' "${PROJECT_DIR}/systemd/mincifry-ca-update.service" || fail 'ProtectSystem должен быть включён'
grep -q '^NoNewPrivileges=yes$' "${PROJECT_DIR}/systemd/mincifry-ca-update.service" || fail 'NoNewPrivileges должен быть включён'

if grep -RInE --exclude-dir=.git --exclude=smoke.sh \
    '(BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY|Authorization:[[:space:]]*Bearer[[:space:]]+[^$]|GITVERSE_TOKEN=.+|gho_[A-Za-z0-9_]+)' \
    "${PROJECT_DIR}"; then
    fail 'Найден возможный секрет или приватный ключ'
fi

if grep -RInE --exclude=README.md --exclude='*.md' --exclude-dir=.git \
    '/home/[A-Za-z0-9._-]+|NSS_USERS=\([^)]*[A-Za-z][^)]*\)' \
    "${PROJECT_DIR}/src" "${PROJECT_DIR}/systemd" "${PROJECT_DIR}/firefox"; then
    fail 'В исполняемых файлах найдено жёстко заданное имя пользователя'
fi

printf '%s\n' 'smoke: OK'
