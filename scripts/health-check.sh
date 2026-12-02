#!/usr/bin/env bash
# health-check.sh - Giam sat tai nguyen, cong va dich vu.
# Tac gia: TV4

set -euo pipefail
umask 077

export LC_ALL=C
export SCRIPT_NAME="health-check"
export LOG_FILE="${LOG_FILE:-/var/log/webapp-tools.log}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

CPU_MAX=85
RAM_MAX=85
DISK_MAX=85

SERVICES=(nginx webapp postgresql)
PORTS=(80 443 8000 5432)
PROBLEMS=()

usage() {
    cat <<USAGE
Dung: $0 [-c cpu%] [-m ram%] [-d disk%]
          [-s "svc1 svc2"] [-p "port1 port2"] [-h]

  -c  Nguong CPU     (mac dinh: $CPU_MAX)
  -m  Nguong RAM     (mac dinh: $RAM_MAX)
  -d  Nguong Disk    (mac dinh: $DISK_MAX)
  -s  Danh sach service: ${SERVICES[*]}
  -p  Danh sach cong: ${PORTS[*]}
  -h, --help  Tro giup
USAGE
}

[[ "${1:-}" == "--help" ]] && {
    usage
    exit 0
}

while getopts ":c:m:d:s:p:h" opt; do
    case "$opt" in
        c) CPU_MAX="$OPTARG" ;;
        m) RAM_MAX="$OPTARG" ;;
        d) DISK_MAX="$OPTARG" ;;
        s) read -r -a SERVICES <<< "$OPTARG" ;;
        p) read -r -a PORTS <<< "$OPTARG" ;;
        h) usage; exit 0 ;;
        *) usage; exit 2 ;;
    esac
done

shift "$((OPTIND - 1))"

[[ "$#" -eq 0 ]] || {
    usage
    exit 2
}

[[ "$EUID" -eq 0 ]] || {
    echo "Health-check phai chay bang sudo hoac root" >&2
    exit 1
}

trap 'on_err "$?" "$LINENO"' ERR
trap 'log INFO "Ket thuc health-check"' EXIT

# Kiem tra nguong hop le
valid_threshold() {
    [[ "$1" =~ ^(0|[1-9][0-9]?|100)$ ]]
}

valid_threshold "$CPU_MAX" || die "Nguong CPU khong hop le"
valid_threshold "$RAM_MAX" || die "Nguong RAM khong hop le"
valid_threshold "$DISK_MAX" || die "Nguong Disk khong hop le"

[[ ${#SERVICES[@]} -gt 0 ]] || die "Danh sach service rong"
[[ ${#PORTS[@]} -gt 0 ]] || die "Danh sach cong rong"

for port in "${PORTS[@]}"; do
    [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] \
        || die "Cong khong hop le: $port"

    (( port <= 65535 )) \
        || die "Cong vuot gioi han: $port"
done

add_problem() {
    PROBLEMS+=("$1")
    log WARN "$1"
}

# Lay mau CPU tu /proc/stat
cpu_sample() {
    awk '/^cpu / {
        total = 0
        for (i = 2; i <= 9; i++) {
            total += $i
        }
        idle = $5 + $6
        printf "%.0f %.0f\n", total, idle
        exit
    }' /proc/stat
}

# Kiem tra dung luong dia
check_disk() {
    local path="$1"
    local used

    used="$(df -P "$path" |
        awk 'NR==2 {gsub("%",""); print $5}')"

    [[ "$used" =~ ^[0-9]+$ ]] \
        || die "Khong doc duoc dung luong dia: $path"

    log INFO "DISK $path: ${used}% (nguong ${DISK_MAX}%)"

    if (( used > DISK_MAX )); then
        add_problem "Disk $path ${used}% > ${DISK_MAX}%"
    fi
}

log INFO "Bat dau health-check tren $(hostname)"

# 1. Kiem tra CPU
sample1="$(cpu_sample)"
read -r total1 idle1 <<< "$sample1"

sleep 1

sample2="$(cpu_sample)"
read -r total2 idle2 <<< "$sample2"

total_delta=$((total2 - total1))
idle_delta=$((idle2 - idle1))

(( total_delta > 0 && idle_delta >= 0 &&
   idle_delta <= total_delta )) \
    || die "Mau CPU khong hop le"

cpu_used=$((100 * (total_delta - idle_delta) / total_delta))

log INFO "CPU=${cpu_used}% (nguong ${CPU_MAX}%)"

if (( cpu_used > CPU_MAX )); then
    add_problem "CPU ${cpu_used}% > ${CPU_MAX}%"
fi

# 2. Kiem tra RAM
ram_used="$(awk '
    /^MemTotal:/     {total=$2}
    /^MemAvailable:/ {available=$2}
    END {
        if (total > 0 && available > 0)
            printf "%d", (total-available)*100/total
        else if (total > 0 && available == 0)
            print 100
        else
            exit 1
    }
' /proc/meminfo)"

log INFO "RAM=${ram_used}% (nguong ${RAM_MAX}%)"

if (( ram_used > RAM_MAX )); then
    add_problem "RAM ${ram_used}% > ${RAM_MAX}%"
fi

# 3. Kiem tra o dia he dieu hanh
check_disk /

# 4. Kiem tra o dia backup
if mountpoint -q "$BACKUP_DIR"; then
    log INFO "Backup disk da mount tai $BACKUP_DIR"
    check_disk "$BACKUP_DIR"
else
    add_problem "Backup disk chua mount: $BACKUP_DIR"
fi

# 5. Kiem tra cac dich vu
for svc in "${SERVICES[@]}"; do
    if systemctl is-active --quiet "$svc"; then
        log INFO "Service $svc: ACTIVE"
    else
        add_problem "Service $svc KHONG chay"
    fi
done

# 6. Kiem tra cac cong TCP
listeners="$(ss -H -ltn)"

for port in "${PORTS[@]}"; do
    if awk -v p="$port" '
        $4 ~ (":" p "$") {found=1}
        END {exit !found}
    ' <<< "$listeners"; then
        log INFO "Port $port: LISTENING"
    else
        add_problem "Cong $port KHONG lang nghe"
    fi
done

# 7. Tong hop ket qua
if (( ${#PROBLEMS[@]} > 0 )); then
    log WARN "Phat hien ${#PROBLEMS[@]} van de"

    printf -v message '%s\n' "${PROBLEMS[@]}"

    send_alert \
        "[ALERT] $(hostname): ${#PROBLEMS[@]} van de" \
        "$message" || true

    exit 1
fi

log INFO "He thong binh thuong"
exit 0
