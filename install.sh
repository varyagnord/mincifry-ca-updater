#!/usr/bin/bash

set -Eeuo pipefail
IFS=$'\n\t'
umask 077

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
readonly PROJECT_DIR
readonly CONFIG_DEST='/etc/mincifry-ca-updater.conf'
readonly SCRIPT_DEST='/usr/local/sbin/update-mincifry-ca'
readonly SERVICE_DEST='/etc/systemd/system/mincifry-ca-update.service'
readonly TIMER_DEST='/etc/systemd/system/mincifry-ca-update.timer'
readonly DROPIN_DIR='/etc/systemd/system/mincifry-ca-update.service.d'
readonly DROPIN_DEST="${DROPIN_DIR}/20-nss-users.conf"
readonly FIREFOX_POLICY='/etc/firefox/policies/policies.json'
readonly STATE_DIR='/var/lib/mincifry-ca-updater'

USERS_EXPLICIT=0
START_UPDATE=1
NSS_USERS=()
TEMP_FILES=()

log() {
    printf 'mincifry-ca-updater install: %s\n' "$*"
}

fail() {
    log "ERROR: $*" >&2
    exit 1
}

cleanup() {
    local file
    for file in "${TEMP_FILES[@]}"; do
        [[ ! -e "${file}" ]] || rm -f -- "${file}"
    done
}

trap cleanup EXIT

usage() {
    cat <<'EOF'
Использование: sudo ./install.sh [параметры]

  --user ИМЯ   Синхронизировать NSS указанного пользователя.
               Параметр можно повторить.
  --no-start   Установить и включить таймер, но не запускать проверку сейчас.
  -h, --help   Показать справку.

Без --user используется SUDO_USER. При повторной установке существующая
конфигурация сохраняется, если --user не указан явно.
EOF
}

validate_user() {
    local user="$1"
    local uid

    [[ "${user}" =~ ^[a-z_][a-z0-9_-]*$ ]] || fail "Недопустимое имя пользователя: ${user}"
    uid="$(id -u "${user}" 2>/dev/null)" || fail "Пользователь не существует: ${user}"
    ((uid >= 1000)) || fail "Системные пользователи не поддерживаются: ${user}"
}

backup_existing_files() {
    local timestamp backup_dir source
    timestamp="$(date --utc '+%Y%m%dT%H%M%SZ')"
    backup_dir="${STATE_DIR}/installer-backups/${timestamp}"

    for source in "${SCRIPT_DEST}" "${CONFIG_DEST}" "${SERVICE_DEST}" "${TIMER_DEST}" "${DROPIN_DEST}" "${FIREFOX_POLICY}"; do
        if [[ -e "${source}" ]]; then
            install -d -o root -g root -m 0700 "${backup_dir}"
            cp -a --parents -- "${source}" "${backup_dir}"
        fi
    done

    [[ ! -d "${backup_dir}" ]] || log "Резервная копия прежней конфигурации: ${backup_dir}"
}

write_user_config() {
    local staged user
    staged="$(mktemp /etc/mincifry-ca-updater.conf.new.XXXXXX)"
    TEMP_FILES+=("${staged}")

    {
        printf '%s\n' '# Пользователи, чьи NSS-хранилища синхронизируются автообновлятором.'
        printf 'NSS_USERS=('
        for user in "${NSS_USERS[@]}"; do
            printf '%q ' "${user}"
        done
        printf ')\n'
    } >"${staged}"

    install -o root -g root -m 0644 "${staged}" "${CONFIG_DEST}"
}

write_nss_sandbox_dropin() {
    local staged user user_home
    local -a configured_users=()

    # Конфигурация принадлежит root и создаётся этим установщиком.
    # shellcheck source=/dev/null
    source "${CONFIG_DEST}"
    configured_users=("${NSS_USERS[@]}")

    install -d -o root -g root -m 0755 "${DROPIN_DIR}"
    staged="$(mktemp "${DROPIN_DIR}/20-nss-users.conf.new.XXXXXX")"
    TEMP_FILES+=("${staged}")

    printf '%s\n' '[Service]' '# Разрешения добавлены установщиком для настроенных NSS-пользователей.' >"${staged}"
    for user in "${configured_users[@]}"; do
        validate_user "${user}"
        user_home="$(getent passwd "${user}" | cut -d: -f6)"
        [[ "${user_home}" == /* ]] || fail "Не удалось определить домашний каталог: ${user}"
        printf 'ReadWritePaths=-%s/.pki/nssdb\n' "${user_home}" >>"${staged}"
    done

    install -o root -g root -m 0644 "${staged}" "${DROPIN_DEST}"
}

merge_firefox_policy() {
    local staged module_path
    module_path='/usr/lib64/pkcs11/p11-kit-trust.so'
    [[ -f "${module_path}" ]] || fail "Не найден модуль системного доверия Firefox: ${module_path}"

    install -d -o root -g root -m 0755 "$(dirname -- "${FIREFOX_POLICY}")"
    staged="$(mktemp /etc/firefox/policies/policies.json.new.XXXXXX)"
    TEMP_FILES+=("${staged}")

    if [[ -f "${FIREFOX_POLICY}" ]]; then
        jq --arg module "${module_path}" '
            .policies = (.policies // {}) |
            .policies.SecurityDevices = (.policies.SecurityDevices // {}) |
            .policies.SecurityDevices.Add = (.policies.SecurityDevices.Add // {}) |
            .policies.SecurityDevices.Add["System Trust"] = $module
        ' "${FIREFOX_POLICY}" >"${staged}" || fail 'Существующая политика Firefox содержит некорректный JSON'
    else
        jq --arg module "${module_path}" \
            '.policies.SecurityDevices.Add["System Trust"] = $module' \
            "${PROJECT_DIR}/firefox/policies.json" >"${staged}"
    fi

    jq -e . "${staged}" >/dev/null
    install -o root -g root -m 0644 "${staged}" "${FIREFOX_POLICY}"
}

main() {
    local argument command_name default_user

    while (($#)); do
        argument="$1"
        case "${argument}" in
            --user)
                (($# >= 2)) || fail 'После --user требуется имя'
                validate_user "$2"
                NSS_USERS+=("$2")
                USERS_EXPLICIT=1
                shift 2
                ;;
            --no-start)
                START_UPDATE=0
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                usage >&2
                fail "Неизвестный параметр: ${argument}"
                ;;
        esac
    done

    [[ "${EUID}" -eq 0 ]] || fail 'Запустите установщик через sudo'
    for command_name in bash curl openssl certutil jq runuser getent flock update-ca-trust restorecon systemctl; do
        command -v "${command_name}" >/dev/null 2>&1 || fail "Не найдена команда ${command_name}. Установите зависимости из README"
    done
    [[ -f "${PROJECT_DIR}/src/update-mincifry-ca" ]] || fail 'Неполная копия репозитория: отсутствует src/update-mincifry-ca'

    install -d -o root -g root -m 0700 "${STATE_DIR}"
    backup_existing_files

    install -o root -g root -m 0755 "${PROJECT_DIR}/src/update-mincifry-ca" "${SCRIPT_DEST}"
    install -o root -g root -m 0644 "${PROJECT_DIR}/systemd/mincifry-ca-update.service" "${SERVICE_DEST}"
    install -o root -g root -m 0644 "${PROJECT_DIR}/systemd/mincifry-ca-update.timer" "${TIMER_DEST}"

    if ((USERS_EXPLICIT)); then
        write_user_config
    elif [[ ! -f "${CONFIG_DEST}" ]]; then
        default_user="${SUDO_USER:-}"
        if [[ -n "${default_user}" && "${default_user}" != root ]]; then
            validate_user "${default_user}"
            NSS_USERS=("${default_user}")
        fi
        write_user_config
    fi

    write_nss_sandbox_dropin
    merge_firefox_policy
    restorecon "${SCRIPT_DEST}" "${CONFIG_DEST}" "${SERVICE_DEST}" "${TIMER_DEST}" "${DROPIN_DEST}" "${FIREFOX_POLICY}" >/dev/null 2>&1 || true

    systemctl daemon-reload
    systemctl enable --now mincifry-ca-update.timer
    if ((START_UPDATE)); then
        log 'Запускаю первичную проверку и синхронизацию'
        systemctl start mincifry-ca-update.service
    fi

    log 'Установка завершена'
    systemctl list-timers mincifry-ca-update.timer --no-pager
}

main "$@"
