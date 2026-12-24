#!/bin/bash
# All-in-one: bersihkan SRBMiner/HeroMiners lama -> pasang SRBMiner terbaru -> mining XEL di Kryptex (systemd).
#
# Pakai:
#   curl -fsSL <URL>/xel-kryptex.sh | bash
# Override (opsional):
#   curl -fsSL <URL>/xel-kryptex.sh | WORKER_NAME=rig2 bash
#
# Dibungkus fungsi main supaya seluruh script terbaca dulu sebelum dieksekusi (aman untuk curl | bash).

main() {
set -uo pipefail

# ================== KONFIGURASI ==================
WALLET="${WALLET:-krxX82WVJ2}"            # username Kryptex atau alamat wallet XEL
WORKER_NAME="${WORKER_NAME:-rig2}"
POOL="${POOL:-xel-us.kryptex.network:7019}"
SRB_VERSION="${SRB_VERSION:-3.9.9}"
THREADS="${THREADS:-}"                    # kosong = semua CPU
# =================================================

APP_DIR="/opt/xel-miner"
MINER_SCRIPT="$APP_DIR/miner.sh"
SERVICE_NAME="xel-miner"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
BACKUP_DIR="$APP_DIR/backup"
CONFIG_FILE="$APP_DIR/config.env"
RUN_SCRIPT="$APP_DIR/run.sh"
LOG_FILE="$APP_DIR/miner.log"
PATTERN='SRBMiner|herominers|non\.sh|xels_'

if [ "$(id -u)" -ne 0 ]; then
    echo "Error: harus dijalankan sebagai root." >&2
    return 1
fi
# systemd dianggap aktif hanya jika benar-benar jadi init (banyak container/cloud punya systemctl tapi tidak jalan)
HAS_SYSTEMD=0
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    HAS_SYSTEMD=1
fi
for c in wget tar gzip sha256sum md5sum pgrep; do
    command -v "$c" >/dev/null 2>&1 || { echo "Error: command '$c' tidak ditemukan (install dulu)." >&2; return 1; }
done

KILLED=()
REMOVED=()
log() { echo ">> $*"; }

# PID diri sendiri + semua leluhur, supaya tidak ikut ter-kill
SELF_TREE=" "
local p=$$
while [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null; do
    SELF_TREE+="$p "
    p="$(awk '{print $4}' "/proc/$p/stat" 2>/dev/null || true)"
done

kill_pid() {
    local pid="$1" why="$2" cmd comm i=0
    [[ "$SELF_TREE" == *" $pid "* ]] && return 0
    kill -0 "$pid" 2>/dev/null || return 0
    comm="$(cat "/proc/$pid/comm" 2>/dev/null || true)"
    # jangan pernah kill downloader (curl/wget) - bisa jadi sedang menyuplai script ini
    case "$comm" in curl|wget) return 0 ;; esac
    cmd="$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | cut -c1-120)"
    kill -TERM "$pid" 2>/dev/null || true
    while [ "$i" -lt 10 ] && kill -0 "$pid" 2>/dev/null; do sleep 1; i=$((i + 1)); done
    kill -0 "$pid" 2>/dev/null && kill -KILL "$pid" 2>/dev/null
    KILLED+=("$pid [$why] $cmd")
}

mkdir -p "$APP_DIR" "$BACKUP_DIR"

# --- 1. Stop service lama ---
log "Mencari service lama..."
local unit name
for unit in /etc/systemd/system/*.service /lib/systemd/system/*.service /usr/lib/systemd/system/*.service; do
    [ -f "$unit" ] || continue
    grep -qE "$PATTERN" "$unit" 2>/dev/null || continue
    name="$(basename "$unit")"
    [ "$HAS_SYSTEMD" -eq 1 ] && systemctl stop "$name" 2>/dev/null
    [ "$name" = "${SERVICE_NAME}.service" ] && continue
    [ "$HAS_SYSTEMD" -eq 1 ] && systemctl disable "$name" >/dev/null 2>&1
    rm -f "$unit"
    REMOVED+=("service: $unit")
done
if [ "$HAS_SYSTEMD" -eq 1 ]; then
    systemctl stop "$SERVICE_NAME" 2>/dev/null
    systemctl daemon-reload
fi

# --- 2. Kill script wrapper lama (supaya tidak me-restart miner) ---
log "Menghentikan script miner lama..."
local pidfile pid ppid pcomm pcmd pin
# loop mode non-systemd dari instalasi sebelumnya
for pid in $(pgrep -f "$RUN_SCRIPT" 2>/dev/null || true); do
    kill_pid "$pid" "run.sh lama"
done
for pidfile in /root/srbminer/script.pid /home/*/srbminer/script.pid; do
    [ -f "$pidfile" ] || continue
    pid="$(cat "$pidfile" 2>/dev/null || true)"
    [[ "$pid" =~ ^[0-9]+$ ]] && kill_pid "$pid" "script.pid"
done
for pid in $(pgrep -f 'non\.sh|xels_[a-z_]*\.sh' 2>/dev/null || true); do
    pcomm="$(cat "/proc/$pid/comm" 2>/dev/null || true)"
    case "$pcomm" in bash|sh|dash) kill_pid "$pid" "wrapper" ;; esac
done
# parent bash dari SRBMiner (hasil curl|bash / nohup / screen)
for pid in $(pgrep -x SRBMiner-MULTI 2>/dev/null || true); do
    ppid="$(awk '{print $4}' "/proc/$pid/stat" 2>/dev/null || true)"
    [ -n "$ppid" ] && [ "$ppid" -gt 1 ] 2>/dev/null || continue
    pcomm="$(cat "/proc/$ppid/comm" 2>/dev/null || true)"
    case "$pcomm" in bash|sh|dash) ;; *) continue ;; esac
    pcmd="$(tr '\0' ' ' < "/proc/$ppid/cmdline" 2>/dev/null || true)"
    pin="$(readlink "/proc/$ppid/fd/0" 2>/dev/null || true)"
    if [[ "$pcmd" == *.sh* ]] || [[ "$pin" == pipe:* ]] || [ "$pin" = /dev/null ]; then
        kill_pid "$ppid" "parent-script"
    fi
done

# --- 3. Kill semua SRBMiner-MULTI yang tersisa ---
log "Menghentikan semua proses SRBMiner-MULTI..."
for pid in $(pgrep -f 'SRBMiner-MULTI' 2>/dev/null || true); do
    kill_pid "$pid" "SRBMiner"
done
sleep 1
pgrep -x SRBMiner-MULTI >/dev/null 2>&1 && pkill -KILL -x SRBMiner-MULTI 2>/dev/null
command -v screen >/dev/null 2>&1 && screen -wipe >/dev/null 2>&1

# --- 4. Bersihkan crontab & autostart lama ---
log "Membersihkan crontab / autostart lama..."
local cur f
if command -v crontab >/dev/null 2>&1 && crontab -l >/dev/null 2>&1; then
    cur="$(crontab -l 2>/dev/null)"
    if grep -qE "$PATTERN" <<< "$cur"; then
        printf '%s\n' "$cur" > "$BACKUP_DIR/crontab.bak"
        grep -vE "$PATTERN" <<< "$cur" | crontab -
        REMOVED+=("crontab root: baris lama (backup: $BACKUP_DIR/crontab.bak)")
    fi
fi
for f in /etc/cron.d/* /etc/rc.local; do
    [ -f "$f" ] || continue
    grep -qE "$PATTERN" "$f" 2>/dev/null || continue
    cp -a "$f" "$BACKUP_DIR/$(basename "$f").bak"
    sed -i -E "/$PATTERN/d" "$f"
    REMOVED+=("baris di $f (backup: $BACKUP_DIR/$(basename "$f").bak)")
done

# --- 5. Hapus file/folder SRBMiner lama ---
log "Menghapus file SRBMiner lama..."
local bin d sd
while IFS= read -r bin; do
    d="$(dirname "$bin")"
    case "$d" in /|/root|/home|/opt|/usr/local|/tmp|/var/tmp|"$APP_DIR") continue ;; esac
    if [[ "$(basename "$d")" == [Ss][Rr][Bb][Mm]iner* ]]; then
        rm -rf "$d" && REMOVED+=("folder: $d")
    else
        rm -f "$bin" && REMOVED+=("binary: $bin")
    fi
done < <(find /root /home /opt /usr/local /tmp /var/tmp -xdev -maxdepth 5 -type f -name 'SRBMiner-MULTI' 2>/dev/null)
while IFS= read -r f; do
    rm -f "$f" && REMOVED+=("arsip: $f")
done < <(find /root /home /opt /usr/local /tmp /var/tmp -xdev -maxdepth 4 -type f \
    \( -name 'SRBMiner-Multi-*-Linux.tar.gz' -o -name 'SRBMiner-Multi-*-Linux.tar.md5' \) 2>/dev/null)
for sd in /root/srbminer /home/*/srbminer; do
    [ -d "$sd" ] || continue
    rm -rf "$sd"/.tmp-install.* "$sd"/*.pid "$sd"/*.lock "$sd"/*.log 2>/dev/null
    REMOVED+=("sisa pid/lock/log di $sd")
done

# --- 6. Tulis script miner ---
log "Menulis $MINER_SCRIPT ..."
cat > "$MINER_SCRIPT" <<'MINER_EOF'
#!/bin/bash
# Dijalankan oleh systemd (xel-miner.service) atau run.sh. Konfigurasi di /opt/xel-miner/config.env
set -euo pipefail

if [ -f /opt/xel-miner/config.env ]; then
    set -a; . /opt/xel-miner/config.env; set +a
fi
export HOME="${HOME:-/root}"

# batasi log maks ~50 MB
LOGF=/opt/xel-miner/miner.log
if [ -f "$LOGF" ] && [ "$(stat -c %s "$LOGF" 2>/dev/null || echo 0)" -gt 52428800 ]; then
    : > "$LOGF"
fi

WALLET="${WALLET:?WALLET belum diisi}"
WORKER_NAME="${WORKER_NAME:-rig1}"
WORKER_NAME="$(printf '%s' "$WORKER_NAME" | tr -cs 'A-Za-z0-9_-' '_')"
WORKER_NAME="${WORKER_NAME#_}"; WORKER_NAME="${WORKER_NAME%_}"
[ -n "$WORKER_NAME" ] || WORKER_NAME="rig1"
POOL="${POOL:-xel-us.kryptex.network:7019}"
PASSWORD="${PASSWORD:-x}"
ALGO="${ALGO:-xelishashv3}"
SRB_VERSION="${SRB_VERSION:-3.9.9}"
if [ -z "${EXPECTED_SHA256:-}" ] && [ "$SRB_VERSION" = "3.9.9" ]; then
    EXPECTED_SHA256="556c3dda1d901d454683521e2a6e2ae4df4f221bf274b15e7ed5dc402cda1ede"
fi
EXPECTED_SHA256="${EXPECTED_SHA256:-}"
USE_TLS="${USE_TLS:-false}"               # Kryptex 7019 = TCP
KEEPALIVE="${KEEPALIVE:-true}"
RETRY_TIME="${RETRY_TIME:-5}"
GIVE_UP_LIMIT="${GIVE_UP_LIMIT:-3}"
MAIN_POOL_RECONNECT="${MAIN_POOL_RECONNECT:-600}"
JOB_TIMEOUT="${JOB_TIMEOUT:-180}"
MAX_NO_SUBMIT_RESP="${MAX_NO_SUBMIT_RESP:-5}"
HUGE_PAGES="${HUGE_PAGES:-128}"

CORES="$(nproc)"
THREADS="${THREADS:-}"
[[ "$THREADS" =~ ^[0-9]+$ ]] && [ "$THREADS" -ge 1 ] || THREADS="$CORES"

if [ "$HUGE_PAGES" -gt 0 ] && [ -w /proc/sys/vm/nr_hugepages ]; then
    [ "$(cat /proc/sys/vm/nr_hugepages)" -ge "$HUGE_PAGES" ] || echo "$HUGE_PAGES" > /proc/sys/vm/nr_hugepages || true
fi
ulimit -l unlimited 2>/dev/null || true

repeat_join() {
    local item="$1" count="$2" sep="$3" out="$1" i=1
    while [ "$i" -lt "$count" ]; do out="${out}${sep}${item}"; i=$((i + 1)); done
    printf '%s' "$out"
}

IFS=',' read -r -a RAW_POOLS <<< "$POOL"
CLEAN_POOLS=()
for p in "${RAW_POOLS[@]}"; do
    p="$(printf '%s' "$p" | tr -d '[:space:]')"
    [ -n "$p" ] && CLEAN_POOLS+=("$p")
done
[ "${#CLEAN_POOLS[@]}" -gt 0 ] || { echo "Error: POOL kosong." >&2; exit 1; }
POOL_COUNT="${#CLEAN_POOLS[@]}"
POOL_LIST="$(IFS=','; printf '%s' "${CLEAN_POOLS[*]}")"

# Kryptex: WALLET/WORKER ; pool lain: WALLET.WORKER
WALLET_ENTRIES=()
for p in "${CLEAN_POOLS[@]}"; do
    host="${p#*://}"; host="${host%%:*}"; host="${host,,}"
    if [[ "$host" == *kryptex.network ]]; then
        WALLET_ENTRIES+=("${WALLET}/${WORKER_NAME}")
    else
        WALLET_ENTRIES+=("${WALLET}.${WORKER_NAME}")
    fi
done
WALLET_LIST="$(IFS=','; printf '%s' "${WALLET_ENTRIES[*]}")"

SRB_TAG="${SRB_VERSION//./-}"
DIR="$HOME/srbminer"
INSTALL_DIR="$DIR/SRBMiner-Multi-${SRB_TAG}"
MINER="$INSTALL_DIR/SRBMiner-MULTI"
BASE="https://github.com/doktor83/SRBMiner-Multi/releases/download/${SRB_VERSION}"
TARBALL="SRBMiner-Multi-${SRB_TAG}-Linux.tar.gz"
mkdir -p "$DIR"
cd "$DIR"

if [ ! -x "$MINER" ]; then
    TMP_DIR="$(mktemp -d "$DIR/.tmp-install.XXXXXX")"
    trap 'rm -rf "$TMP_DIR"' EXIT
    echo ">> Mengunduh SRBMiner-MULTI v${SRB_VERSION}..."
    wget -q --timeout=30 --tries=3 "$BASE/$TARBALL" -O "$TMP_DIR/$TARBALL"
    if [ -n "$EXPECTED_SHA256" ]; then
        printf '%s  %s\n' "$EXPECTED_SHA256" "$TMP_DIR/$TARBALL" | sha256sum -c -
    else
        wget -q --timeout=30 --tries=3 "$BASE/SRBMiner-Multi-${SRB_TAG}-Linux.tar.md5" -O "$TMP_DIR/raw.md5"
        tr -d '\r' < "$TMP_DIR/raw.md5" > "$TMP_DIR/checksum.md5"
        ( cd "$TMP_DIR" && md5sum -c checksum.md5 )
    fi
    tar -xzf "$TMP_DIR/$TARBALL" -C "$TMP_DIR"
    [ -x "$TMP_DIR/SRBMiner-Multi-${SRB_TAG}/SRBMiner-MULTI" ] || { echo "Error: binary tidak ditemukan." >&2; exit 1; }
    rm -rf "$INSTALL_DIR"
    mv "$TMP_DIR/SRBMiner-Multi-${SRB_TAG}" "$INSTALL_DIR"
    rm -rf "$TMP_DIR"
    trap - EXIT
fi

# Sisakan hanya versi aktif
for old in "$DIR"/SRBMiner-Multi-*; do
    [ -d "$old" ] && [ "$old" != "$INSTALL_DIR" ] && { echo ">> Hapus versi lama: $old"; rm -rf "$old"; }
done

echo ">> Mining v${SRB_VERSION}: login=${WALLET_ENTRIES[0]} pools=$POOL_LIST threads=$THREADS/$CORES tls=$USE_TLS"
# exec: systemd yang mengurus restart (Restart=always)
exec nice -n 19 "$MINER" \
    --disable-gpu \
    --algorithm "$ALGO" \
    --cpu-threads "$THREADS" \
    --pool "$POOL_LIST" \
    --wallet "$WALLET_LIST" \
    --password "$(repeat_join "$PASSWORD" "$POOL_COUNT" '!')" \
    --tls "$(repeat_join "$USE_TLS" "$POOL_COUNT" ',')" \
    --keepalive "$(repeat_join "$KEEPALIVE" "$POOL_COUNT" ',')" \
    --retry-time "$RETRY_TIME" \
    --give-up-limit "$GIVE_UP_LIMIT" \
    --main-pool-reconnect "$MAIN_POOL_RECONNECT" \
    --job-timeout "$(repeat_join "$JOB_TIMEOUT" "$POOL_COUNT" ',')" \
    --max-no-submit-responses "$MAX_NO_SUBMIT_RESP"
MINER_EOF
chmod 755 "$MINER_SCRIPT"

# --- 7. Config + jalankan (systemd jika aktif, kalau tidak pakai loop background) ---
cat > "$CONFIG_FILE" <<CONFIG_EOF
HOME=/root
WALLET=${WALLET}
WORKER_NAME=${WORKER_NAME}
POOL=${POOL}
SRB_VERSION=${SRB_VERSION}
THREADS=${THREADS}
CONFIG_EOF

cat > "$RUN_SCRIPT" <<'RUN_EOF'
#!/bin/bash
# Mode tanpa systemd: jalankan miner terus-menerus, restart otomatis kalau mati.
ulimit -l unlimited 2>/dev/null
echo $$ > /opt/xel-miner/run.pid
while true; do
    echo ">> $(date '+%F %T') start miner" >> /opt/xel-miner/miner.log
    /bin/bash /opt/xel-miner/miner.sh >> /opt/xel-miner/miner.log 2>&1
    echo ">> $(date '+%F %T') miner keluar (exit=$?), restart 10 detik lagi" >> /opt/xel-miner/miner.log
    sleep 10
done
RUN_EOF
chmod 755 "$RUN_SCRIPT"
: > "$LOG_FILE"

local MODE
if [ "$HAS_SYSTEMD" -eq 1 ]; then
    MODE="systemd"
    log "systemd aktif -> memasang service ${SERVICE_NAME}..."
    cat > "$SERVICE_FILE" <<SERVICE_EOF
[Unit]
Description=XELIS CPU miner (Kryptex)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
EnvironmentFile=${CONFIG_FILE}
ExecStart=/bin/bash ${MINER_SCRIPT}
StandardOutput=append:${LOG_FILE}
StandardError=append:${LOG_FILE}
Restart=always
RestartSec=10
LimitMEMLOCK=infinity
KillMode=control-group
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
SERVICE_EOF
    systemctl daemon-reload
    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
    systemctl restart "$SERVICE_NAME"
else
    MODE="background (tanpa systemd)"
    log "systemd tidak aktif -> jalan di background via $RUN_SCRIPT"
    rm -f "$SERVICE_FILE"
    nohup setsid /bin/bash "$RUN_SCRIPT" >/dev/null 2>&1 < /dev/null &
    # autostart saat reboot (jika cron tersedia)
    if command -v crontab >/dev/null 2>&1; then
        { crontab -l 2>/dev/null | grep -v "$RUN_SCRIPT"; echo "@reboot nohup setsid /bin/bash $RUN_SCRIPT >/dev/null 2>&1 &"; } | crontab - 2>/dev/null \
            && log "Autostart @reboot ditambahkan ke crontab." \
            || log "Peringatan: gagal menambah crontab; setelah reboot jalankan ulang: nohup setsid bash $RUN_SCRIPT &"
    else
        log "Peringatan: cron tidak ada; setelah reboot jalankan ulang: nohup setsid bash $RUN_SCRIPT >/dev/null 2>&1 &"
    fi
fi

# --- 8. Ringkasan ---
local k r
echo
echo "================ RINGKASAN ================"
echo "Proses dihentikan: ${#KILLED[@]}"
if [ "${#KILLED[@]}" -gt 0 ]; then for k in "${KILLED[@]}"; do echo "  - $k"; done; fi
echo "Dihapus/dibersihkan: ${#REMOVED[@]}"
if [ "${#REMOVED[@]}" -gt 0 ]; then for r in "${REMOVED[@]}"; do echo "  - $r"; done; fi
echo "-------------------------------------------"
echo "Login   : ${WALLET}/${WORKER_NAME}"
echo "Pool    : ${POOL}"
echo "SRBMiner: v${SRB_VERSION} (diunduh otomatis saat start)"
echo "Mode    : ${MODE}"
echo "Log     : tail -f ${LOG_FILE}"
if [ "$HAS_SYSTEMD" -eq 1 ]; then
    echo "Status  : $(systemctl is-active "$SERVICE_NAME")"
    echo "Stop    : systemctl stop ${SERVICE_NAME}"
else
    echo "Stop    : pkill -f ${RUN_SCRIPT}; pkill -x SRBMiner-MULTI"
fi

# Tampilkan log miner langsung (Ctrl+C hanya menutup tampilan, miner tetap jalan)
echo "==========================================="
echo ">> Log miner (Ctrl+C untuk keluar, miner TETAP jalan):"
echo
tail -n +1 -F "$LOG_FILE"
echo "==========================================="
}

main "$@" ] && [ "$old" != "$INSTALL_DIR" ] && { echo ">> Hapus versi lama: $old"; rm -rf "$old"; }
done

echo ">> Mining v${SRB_VERSION}: login=${WALLET_ENTRIES[0]} pools=$POOL_LIST threads=$THREADS/$CORES tls=$USE_TLS"
# exec: systemd yang mengurus restart (Restart=always)
exec nice -n 19 "$MINER" \
    --disable-gpu \
    --algorithm "$ALGO" \
    --cpu-threads "$THREADS" \
    --pool "$POOL_LIST" \
    --wallet "$WALLET_LIST" \
    --password "$(repeat_join "$PASSWORD" "$POOL_COUNT" '!')" \
    --tls "$(repeat_join "$USE_TLS" "$POOL_COUNT" ',')" \
    --keepalive "$(repeat_join "$KEEPALIVE" "$POOL_COUNT" ',')" \
    --retry-time "$RETRY_TIME" \
    --give-up-limit "$GIVE_UP_LIMIT" \
    --main-pool-reconnect "$MAIN_POOL_RECONNECT" \
    --job-timeout "$(repeat_join "$JOB_TIMEOUT" "$POOL_COUNT" ',')" \
    --max-no-submit-responses "$MAX_NO_SUBMIT_RESP"
MINER_EOF
chmod 755 "$MINER_SCRIPT"

# --- 7. Tulis & aktifkan service ---
log "Memasang service ${SERVICE_NAME}..."
cat > "$SERVICE_FILE" <<SERVICE_EOF
[Unit]
Description=XELIS CPU miner (Kryptex)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Environment=HOME=/root
Environment="WALLET=${WALLET}"
Environment="WORKER_NAME=${WORKER_NAME}"
Environment="POOL=${POOL}"
Environment="SRB_VERSION=${SRB_VERSION}"
Environment="THREADS=${THREADS}"
ExecStart=/bin/bash ${MINER_SCRIPT}
Restart=always
RestartSec=10
LimitMEMLOCK=infinity
KillMode=control-group
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
SERVICE_EOF
systemctl daemon-reload
systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
systemctl restart "$SERVICE_NAME"

# --- 8. Ringkasan ---
local k r
echo
echo "================ RINGKASAN ================"
echo "Proses dihentikan: ${#KILLED[@]}"
if [ "${#KILLED[@]}" -gt 0 ]; then for k in "${KILLED[@]}"; do echo "  - $k"; done; fi
echo "Dihapus/dibersihkan: ${#REMOVED[@]}"
if [ "${#REMOVED[@]}" -gt 0 ]; then for r in "${REMOVED[@]}"; do echo "  - $r"; done; fi
echo "-------------------------------------------"
echo "Login   : ${WALLET}/${WORKER_NAME}"
echo "Pool    : ${POOL}"
echo "SRBMiner: v${SRB_VERSION} (diunduh otomatis oleh service)"
echo "Status  : $(systemctl is-active "$SERVICE_NAME")"
echo "Log     : journalctl -u ${SERVICE_NAME} -f"
echo "Stop    : systemctl stop ${SERVICE_NAME}"
echo "==========================================="
}

main "$@"
