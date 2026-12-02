#!/usr/bin/env bash
# menu.sh - Menu quan tri he thong Webapp.
# Tac gia: TV4

set -euo pipefail
umask 077

export SCRIPT_NAME="menu"
export LOG_FILE="${LOG_FILE:-/var/log/webapp-tools.log}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
    cat <<USAGE
Dung: $0 [-h|--help]

Menu quan tri he thong Webapp:
  1. Deploy (co rollback)
  2. Backup
  3. Restore
  4. Health-check
  5. Log-rotate
  0. Thoat

Chay bang: sudo $0
USAGE
}

case "${1:-}" in
    -h|--help)
        usage
        exit 0
        ;;
    "")
        ;;
    *)
        usage
        exit 2
        ;;
esac

# Kiem tra quyen thuc thi
[[ "$EUID" -eq 0 ]] || {
    echo "Menu phai chay bang sudo hoac root" >&2
    exit 1
}

trap 'on_err "$?" "$LINENO"' ERR
trap 'log INFO "Thoat menu"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Chay script con va xu ly ma thoat
run_tool() {
    local tool="$1"
    shift
    local rc

    if [[ ! -f "$SCRIPT_DIR/$tool" ]]; then
        log WARN "Khong tim thay script: $tool"
        return 0
    fi

    if [[ ! -x "$SCRIPT_DIR/$tool" ]]; then
        log WARN "Script chua co quyen thuc thi: $tool"
        return 0
    fi

    log INFO "Bat dau chay $tool"

    if "$SCRIPT_DIR/$tool" "$@"; then
        log INFO "$tool ket thuc voi exit code 0"
    else
        rc=$?
        log WARN "$tool ket thuc voi exit code $rc"
        echo "Kiem tra thong tin ben tren va file log."
    fi

    return 0
}

show_menu() {
    cat <<'MENU'

==========================================
       QUAN TRI HE THONG WEBAPP
==========================================
  1) Deploy (co rollback)
  2) Backup
  3) Restore
  4) Health-check
  5) Xoay vong log (Log-rotate)
  0) Thoat
==========================================
MENU
}

log INFO "Khoi dong menu tren $(hostname)"

while true; do
    show_menu

    if ! read -r -p "Chon [0-5]: " choice; then
        break
    fi

    case "$choice" in
        1)
            echo "CANH BAO: Deploy co the thay doi ung dung va Nginx."
            read -r -p "Deploy? [y/N], h = tro giup: " confirm || break

            case "$confirm" in
                y|Y)
                    run_tool deploy.sh
                    ;;
                h|H)
                    run_tool deploy.sh --help
                    ;;
                *)
                    log INFO "Da huy deploy"
                    ;;
            esac
            ;;

        2)
            run_tool backup.sh
            ;;

        3)
            echo "Restore se yeu cau xac nhan truoc khi ghi de."
            run_tool restore.sh
            ;;

        4)
            run_tool health-check.sh
            ;;

        5)
            read -r -p "Duong dan file log: " logfile || break
            read -r -p "So the he giu lai [5]: " keep || break

            keep="${keep:-5}"

            if [[ -z "$logfile" ]]; then
                log WARN "Duong dan file log khong duoc de trong"
                continue
            fi

            if [[ ! "$keep" =~ ^[1-9][0-9]{0,2}$ ]]; then
                log WARN "So the he phai tu 1 den 999"
                continue
            fi

            if [[ ! -f "$logfile" || -L "$logfile" ]]; then
                log WARN "File log khong ton tai hoac la symlink"
                continue
            fi

            resolved="$(realpath -e -- "$logfile")" || continue

            if [[ "$resolved" != /var/log/*.log ]]; then
                log WARN "Chi cho phep xoay file .log trong /var/log/"
                continue
            fi

            run_tool log-rotate.sh -f "$resolved" -n "$keep"
            ;;

        0)
            echo "Tam biet!"
            exit 0
            ;;

        *)
            log WARN "Lua chon khong hop le"
            echo "Vui long nhap so tu 0 den 5."
            ;;
    esac

    echo
    read -r -p "Nhan Enter de quay lai menu..." _ || break
done

exit 0
