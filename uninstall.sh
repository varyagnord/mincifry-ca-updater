#!/usr/bin/bash

set -Eeuo pipefail
IFS=$'\n\t'
umask 077

readonly CONFIG_FILE='/etc/mincifry-ca-updater.conf'
readonly ROOT_CERT='/etc/pki/ca-trust/source/anchors/russian-trusted-root-ca.crt'
readonly SUB_CERT='/etc/pki/ca-trust/source/anchors/russian-trusted-sub-ca.crt'
readonly FIREFOX_POLICY='/etc/firefox/policies/policies.json'

PURGE_TRUST=0
PURGE_STATE=0
NSS_USERS=()

fail() {
    printf 'mincifry-ca-updater uninstall: ERROR: %s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Использование: sudo ./uninstall.sh [параметры]

  --purge-trust  Дополнительно удалить сертификаты из Fedora и NSS.
  --purge-state  Удалить журнал состояния и резервные копии автообновлятора.
  -h, --help     Показать справку.

По умолчанию удаляется только автоматизация. Уже установленные сертификаты
остаются доверенными, чтобы сайты не перестали открываться неожиданно.
EOF
}

remove_nss_trust() {
    local user uid user_home database nickname

    # shellcheck source=/dev/null
    [[ ! -f "${CONFIG_FILE}" ]] || source "${CONFIG_FILE}"
    for user in "${NSS_USERS[@]}"; do
        uid="$(id -u "${user}" 2>/dev/null || true)"
        [[ -n "${uid}" && "${uid}" -ge 1000 ]] || continue
        user_home="$(getent passwd "${user}" | cut -d: -f6)"
        database="${user_home}/.pki/nssdb"
        [[ -f "${database}/cert9.db" ]] || continue
        for nickname in 'Russian Trusted Root CA' 'Russian Trusted Sub CA'; do
            if runuser -u "${user}" -- certutil -L -d "sql:${database}" -n "${nickname}" >/dev/null 2>&1; then
                runuser -u "${user}" -- certutil -D -d "sql:${database}" -n "${nickname}"
            fi
        done
    done
}

remove_firefox_policy_key() {
    local staged
    [[ -f "${FIREFOX_POLICY}" ]] || return 0
    staged="$(mktemp /etc/firefox/policies/policies.json.new.XXXXXX)"
    jq 'del(.policies.SecurityDevices.Add["System Trust"])' "${FIREFOX_POLICY}" >"${staged}"
    install -o root -g root -m 0644 "${staged}" "${FIREFOX_POLICY}"
    rm -f -- "${staged}"
}

main() {
    while (($#)); do
        case "$1" in
            --purge-trust) PURGE_TRUST=1 ;;
            --purge-state) PURGE_STATE=1 ;;
            -h|--help) usage; exit 0 ;;
            *) usage >&2; fail "Неизвестный параметр: $1" ;;
        esac
        shift
    done

    [[ "${EUID}" -eq 0 ]] || fail 'Запустите деинсталлятор через sudo'

    systemctl disable --now mincifry-ca-update.timer >/dev/null 2>&1 || true
    systemctl stop mincifry-ca-update.service >/dev/null 2>&1 || true

    if ((PURGE_TRUST)); then
        remove_nss_trust
        remove_firefox_policy_key
        rm -f -- "${ROOT_CERT}" "${SUB_CERT}"
        update-ca-trust extract
    fi

    rm -f -- \
        /usr/local/sbin/update-mincifry-ca \
        /etc/mincifry-ca-updater.conf \
        /etc/systemd/system/mincifry-ca-update.service \
        /etc/systemd/system/mincifry-ca-update.timer \
        /etc/systemd/system/mincifry-ca-update.service.d/20-nss-users.conf

    if ((PURGE_STATE)); then
        rm -rf -- /var/lib/mincifry-ca-updater
    fi

    systemctl daemon-reload
    printf '%s\n' 'Автообновлятор удалён.'
    if ((!PURGE_TRUST)); then
        printf '%s\n' 'Установленные сертификаты оставлены без изменений.'
    fi
}

main "$@"
