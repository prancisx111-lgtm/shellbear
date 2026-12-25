#!/bin/bash
# All-in-one Kryptex CPU miner (default: Tari XTM / RandomX) + dashboard terminal.
#
# Pakai (sebagai root):
#   curl -fsSL <URL>/rig1.sh | bash
#   curl -fsSL <URL>/rig1.sh | WORKER_NAME=rig2 bash
#   curl -fsSL <URL>/rig1.sh | COIN=xel bash          # Xelis
#
# Setelah terpasang: ketik `rig` untuk membuka dashboard (otomatis muncul saat login).
#
# Dibungkus fungsi main supaya seluruh script terbaca dulu sebelum dieksekusi (aman untuk curl | bash).

main() {
set -uo pipefail

# ================== KONFIGURASI ==================
COIN="${COIN:-xtm}"                       # xtm = Tari RandomX, xel = Xelis
WALLET="${WALLET:-krxX82WVJ2}"            # username Kryptex atau alamat wallet
WORKER_NAME="${WORKER_NAME:-rig1}"
SRB_VERSION="${SRB_VERSION:-3.9.9}"
THREADS="${THREADS:-}"                    # kosong = semua CPU
API_PORT="${API_PORT:-21550}"
# =================================================

COIN="$(printf '%s' "$COIN" | tr '[:upper:]' '[:lower:]')"
case "$COIN" in
    xtm|tari)  COIN=xtm; ALGO=randomx;     DEF_POOL="xtm-rx-us.kryptex.network:7038" ;;
    xel|xelis) COIN=xel; ALGO=xelishashv3; DEF_POOL="xel-us.kryptex.network:7019" ;;
    *) echo "Error: COIN harus xtm atau xel (dapat: '$COIN')." >&2; return 1 ;;
esac
POOL="${POOL:-$DEF_POOL}"

APP_DIR="/opt/kryptex-miner"
MINER_SCRIPT="$APP_DIR/miner.sh"
RUN_SCRIPT="$APP_DIR/run.sh"
CONFIG_FILE="$APP_DIR/config.env"
LOG_FILE="$APP_DIR/miner.log"
BACKUP_DIR="$APP_DIR/backup"
SERVICE_NAME="kryptex-miner"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
RIG_BIN="/usr/local/bin/rig"
PATTERN='SRBMiner|herominers|non\.sh|xels_|xel-miner|kryptex-miner'

if [ "$(id -u)" -ne 0 ]; then
    echo "Error: harus dijalankan sebagai root." >&2
    return 1
fi
for c in wget tar gzip sha256sum md5sum pgrep; do
    command -v "$c" >/dev/null 2>&1 || { echo "Error: command '$c' tidak ditemukan (install dulu)." >&2; return 1; }
done

# systemd dianggap aktif hanya jika benar-benar jadi init (banyak container/cloud punya systemctl tapi tidak jalan)
HAS_SYSTEMD=0
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    HAS_SYSTEMD=1
fi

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

# RAM check untuk RandomX
if [ "$ALGO" = "randomx" ]; then
    local mem_mb
    mem_mb=$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
    if [ "${mem_mb:-0}" -lt 2800 ]; then
        log "PERINGATAN: RAM ${mem_mb} MB. RandomX (Tari) butuh minimal ~3 GB, hashrate bisa sangat rendah."
    fi
fi

mkdir -p "$APP_DIR" "$BACKUP_DIR"

# Bekukan watchdog instalasi sebelumnya selama proses pasang ulang
touch "$APP_DIR/.stopped"
if [ "$HAS_SYSTEMD" -eq 1 ]; then
    systemctl stop kryptex-watchdog.timer kryptex-watchdog.service 2>/dev/null
fi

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
[ "$HAS_SYSTEMD" -eq 1 ] && systemctl daemon-reload

# --- 2. Kill script wrapper lama (supaya tidak me-restart miner) ---
log "Menghentikan script miner lama..."
local pidfile pid ppid pcomm pcmd pin
for pid in $(pgrep -f '/opt/(xel|kryptex)-miner/(run|wd-loop)\.sh' 2>/dev/null || true); do
    kill_pid "$pid" "supervisor lama"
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
if [ -d /opt/xel-miner ]; then
    rm -rf /opt/xel-miner && REMOVED+=("folder instalasi lama: /opt/xel-miner")
fi

# --- 6. Tulis script miner ---
log "Menulis $MINER_SCRIPT ..."
cat > "$MINER_SCRIPT" <<'MINER_EOF'
#!/bin/bash
# Dijalankan oleh systemd (kryptex-miner.service) atau run.sh. Konfigurasi di /opt/kryptex-miner/config.env
set -euo pipefail

if [ -f /opt/kryptex-miner/config.env ]; then
    set -a; . /opt/kryptex-miner/config.env; set +a
fi
export HOME="${HOME:-/root}"

LOGF=/opt/kryptex-miner/miner.log
# batasi log maks ~50 MB
if [ -f "$LOGF" ] && [ "$(stat -c %s "$LOGF" 2>/dev/null || echo 0)" -gt 52428800 ]; then
    : > "$LOGF"
fi
say() { echo "[$(date '+%F %T')] >> $*" >> "$LOGF"; }

WALLET="${WALLET:?WALLET belum diisi}"
WORKER_NAME="${WORKER_NAME:-rig1}"
WORKER_NAME="$(printf '%s' "$WORKER_NAME" | tr -cs 'A-Za-z0-9_-' '_')"
WORKER_NAME="${WORKER_NAME#_}"; WORKER_NAME="${WORKER_NAME%_}"
[ -n "$WORKER_NAME" ] || WORKER_NAME="rig1"
ALGO="${ALGO:-randomx}"
POOL="${POOL:-xtm-rx-us.kryptex.network:7038}"
PASSWORD="${PASSWORD:-x}"
SRB_VERSION="${SRB_VERSION:-3.9.9}"
API_PORT="${API_PORT:-21550}"
if [ -z "${EXPECTED_SHA256:-}" ] && [ "$SRB_VERSION" = "3.9.9" ]; then
    EXPECTED_SHA256="556c3dda1d901d454683521e2a6e2ae4df4f221bf274b15e7ed5dc402cda1ede"
fi
EXPECTED_SHA256="${EXPECTED_SHA256:-}"
USE_TLS="${USE_TLS:-false}"               # Kryptex port 70xx = TCP
KEEPALIVE="${KEEPALIVE:-true}"
RETRY_TIME="${RETRY_TIME:-5}"
GIVE_UP_LIMIT="${GIVE_UP_LIMIT:-3}"
MAIN_POOL_RECONNECT="${MAIN_POOL_RECONNECT:-600}"
JOB_TIMEOUT="${JOB_TIMEOUT:-180}"
MAX_NO_SUBMIT_RESP="${MAX_NO_SUBMIT_RESP:-5}"
# reconnect kalau tidak ada share terkirim N detik (RandomX vardiff Kryptex ~1 share/menit)
if [ -z "${MAX_NO_SHARE_SENT:-}" ]; then
    if [ "$ALGO" = "randomx" ]; then MAX_NO_SHARE_SENT=600; else MAX_NO_SHARE_SENT=0; fi
fi
EXTRA_ARGS=()
[ "$MAX_NO_SHARE_SENT" -gt 0 ] 2>/dev/null && EXTRA_ARGS+=(--max-no-share-sent "$MAX_NO_SHARE_SENT")

CORES="$(nproc)"
THREADS="${THREADS:-}"
[[ "$THREADS" =~ ^[0-9]+$ ]] && [ "$THREADS" -ge 1 ] || THREADS="$CORES"

# Huge pages: RandomX butuh dataset ~2080 MB + cache 256 MB + 2 MB/thread
if [ -z "${HUGE_PAGES:-}" ]; then
    if [ "$ALGO" = "randomx" ]; then HUGE_PAGES=$((1168 + THREADS)); else HUGE_PAGES=128; fi
fi
if [ "$HUGE_PAGES" -gt 0 ] && [ -w /proc/sys/vm/nr_hugepages ]; then
    [ "$(cat /proc/sys/vm/nr_hugepages)" -ge "$HUGE_PAGES" ] || echo "$HUGE_PAGES" > /proc/sys/vm/nr_hugepages || true
fi
ulimit -l unlimited 2>/dev/null || true

# API statistik (dipakai dashboard `rig`) - blokir akses dari luar mesin
for fw in iptables ip6tables; do
    command -v "$fw" >/dev/null 2>&1 || continue
    "$fw" -C INPUT -p tcp --dport "$API_PORT" ! -i lo -j DROP 2>/dev/null \
        || "$fw" -I INPUT -p tcp --dport "$API_PORT" ! -i lo -j DROP 2>/dev/null || true
done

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
[ "${#CLEAN_POOLS[@]}" -gt 0 ] || { say "Error: POOL kosong."; exit 1; }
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
    say "Mengunduh SRBMiner-MULTI v${SRB_VERSION}..."
    wget -q --timeout=30 --tries=3 "$BASE/$TARBALL" -O "$TMP_DIR/$TARBALL"
    if [ -n "$EXPECTED_SHA256" ]; then
        printf '%s  %s\n' "$EXPECTED_SHA256" "$TMP_DIR/$TARBALL" | sha256sum -c - >/dev/null
    else
        wget -q --timeout=30 --tries=3 "$BASE/SRBMiner-Multi-${SRB_TAG}-Linux.tar.md5" -O "$TMP_DIR/raw.md5"
        tr -d '\r' < "$TMP_DIR/raw.md5" > "$TMP_DIR/checksum.md5"
        ( cd "$TMP_DIR" && md5sum -c checksum.md5 >/dev/null )
    fi
    tar -xzf "$TMP_DIR/$TARBALL" -C "$TMP_DIR"
    [ -x "$TMP_DIR/SRBMiner-Multi-${SRB_TAG}/SRBMiner-MULTI" ] || { say "Error: binary tidak ditemukan."; exit 1; }
    rm -rf "$INSTALL_DIR"
    mv "$TMP_DIR/SRBMiner-Multi-${SRB_TAG}" "$INSTALL_DIR"
    rm -rf "$TMP_DIR"
    trap - EXIT
    say "SRBMiner v${SRB_VERSION} terpasang (checksum OK)."
fi

# Sisakan hanya versi aktif
for old in "$DIR"/SRBMiner-Multi-*; do
    [ -d "$old" ] && [ "$old" != "$INSTALL_DIR" ] && { say "Hapus versi lama: $old"; rm -rf "$old"; }
done

say "Mining ${ALGO} v${SRB_VERSION}: login=${WALLET_ENTRIES[0]} pool=$POOL_LIST threads=$THREADS/$CORES hugepages=$HUGE_PAGES"
# exec: restart diurus systemd / run.sh. Log ditulis SRBMiner sendiri (stdout-nya kosong jika bukan TTY).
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
    --max-no-submit-responses "$MAX_NO_SUBMIT_RESP" \
    --api-enable --api-port "$API_PORT" --api-rig-name "$WORKER_NAME" \
    --log-file "$LOGF" --log-file-mode 1 \
    ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}
MINER_EOF
chmod 755 "$MINER_SCRIPT"

# --- 7. Dashboard terminal: /usr/local/bin/rig ---
log "Memasang dashboard terminal ($RIG_BIN)..."
cat > "$RIG_BIN" <<'RIG_EOF'
#!/bin/bash
# rig - dashboard terminal Kryptex miner
#   rig            dashboard + menu
#   rig status     tampilkan sekali
#   rig log        log live
#   rig start|stop|restart
#   rig coin xtm|xel
APP_DIR=/opt/kryptex-miner
CONFIG_FILE=$APP_DIR/config.env
LOG_FILE=$APP_DIR/miner.log
RUN_SCRIPT=$APP_DIR/run.sh
SERVICE_NAME=kryptex-miner
STOP_FLAG=$APP_DIR/.stopped
WATCHDOG=$APP_DIR/watchdog.sh

load_config() {
    COIN=xtm; ALGO=randomx; WALLET=-; WORKER_NAME=-; POOL=-; SRB_VERSION=-; API_PORT=21550; THREADS=
    [ -f "$CONFIG_FILE" ] && { set -a; . "$CONFIG_FILE"; set +a; }
}

# ---------- tampilan ----------
if [ "${RIG_ASCII:-0}" = 1 ]; then
    G_H='-'; G_V='|'; G_TL='+'; G_TR='+'; G_BL='+'; G_BR='+'; G_LT='+'; G_RT='+'
    G_FULL='#'; G_EMPTY='.'; G_DOT='*'
else
    G_H=$'\342\224\200'; G_V=$'\342\224\202'; G_TL=$'\342\225\255'; G_TR=$'\342\225\256'
    G_BL=$'\342\225\260'; G_BR=$'\342\225\257'; G_LT=$'\342\224\234'; G_RT=$'\342\224\244'
    G_FULL=$'\342\226\210'; G_EMPTY=$'\342\226\221'; G_DOT=$'\342\227\217'
fi
ESC=$'\033'
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C0="${ESC}[0m"; CB="${ESC}[1m"; CD="${ESC}[2m"; CR="${ESC}[31m"; CG="${ESC}[32m"
    CY="${ESC}[33m"; CBL="${ESC}[34m"; CM="${ESC}[35m"; CC="${ESC}[36m"; CW="${ESC}[97m"
else
    C0=; CB=; CD=; CR=; CG=; CY=; CBL=; CM=; CC=; CW=
fi

set_width() {
    local cols
    cols=$(tput cols 2>/dev/null || echo 80)
    [[ "$cols" =~ ^[0-9]+$ ]] || cols=80
    W=$((cols - 1)); [ "$W" -gt 76 ] && W=76; [ "$W" -lt 50 ] && W=50
}
rep() { local i out=""; for ((i = 0; i < $2; i++)); do out+="$1"; done; printf '%s' "$out"; }
vlen() { printf '%s' "$1" | sed "s/${ESC}\[[0-9;]*m//g" | LC_ALL=C tr -d '\200-\277' | wc -c; }
fit() {  # potong teks polos agar muat
    local s="$1" max="$2"
    [ "${#s}" -gt "$max" ] && s="${s:0:$((max - 2))}.."
    printf '%s' "$s"
}
top()    { printf '%s%s%s%s%s\n' "$CC" "$G_TL" "$(rep "$G_H" $((W - 2)))" "$G_TR" "$C0"; }
bottom() { printf '%s%s%s%s%s\n' "$CC" "$G_BL" "$(rep "$G_H" $((W - 2)))" "$G_BR" "$C0"; }
section() {
    local t=" $1 "
    printf '%s%s%s%s%s%s%s%s%s\n' "$CC" "$G_LT" "$G_H" "$C0$CB$CW" "$t" "$C0$CC" \
        "$(rep "$G_H" $((W - 3 - ${#t})))" "$G_RT" "$C0"
}
row() {
    local content="$1" pad
    pad=$((W - 4 - $(vlen "$content")))
    [ "$pad" -lt 0 ] && pad=0
    printf '%s%s%s %s%*s %s%s%s\n' "$CC" "$G_V" "$C0" "$content" "$pad" "" "$CC" "$G_V" "$C0"
}
kv() { row "$(printf '%s%-9s%s %s' "$CD" "$1" "$C0" "$2")"; }
kv2() {  # dua kolom
    local left half
    half=$(((W - 6) / 2))
    left="$(printf '%s%-9s%s %s' "$CD" "$1" "$C0" "$2")"
    local pad=$((half - $(vlen "$left"))); [ "$pad" -lt 1 ] && pad=1
    row "$left$(printf '%*s' "$pad" "")$(printf '%s%-8s%s %s' "$CD" "$3" "$C0" "$4")"
}
bar() {  # bar persen lebar
    local pct="$1" width="$2" fill col
    [ "$pct" -gt 100 ] && pct=100; [ "$pct" -lt 0 ] && pct=0
    fill=$((pct * width / 100))
    if [ "$pct" -ge 90 ]; then col="$CR"; elif [ "$pct" -ge 70 ]; then col="$CY"; else col="$CG"; fi
    printf '%s%s%s%s%s' "$col" "$(rep "$G_FULL" "$fill")" "$CD" "$(rep "$G_EMPTY" $((width - fill)))" "$C0"
}
fmt_dur() {
    local s="${1:-0}" d h m
    d=$((s / 86400)); h=$((s % 86400 / 3600)); m=$((s % 3600 / 60))
    if [ "$d" -gt 0 ]; then printf '%dd %dh %dm' "$d" "$h" "$m"
    elif [ "$h" -gt 0 ]; then printf '%dh %dm' "$h" "$m"
    else printf '%dm %ds' "$m" $((s % 60)); fi
}
fmt_hr() {
    awk -v h="${1:-0}" 'BEGIN{ if (h>=1e6) printf "%.2f MH/s", h/1e6; else if (h>=1e3) printf "%.2f kH/s", h/1e3; else printf "%.1f H/s", h }'
}

# ---------- data ----------
is_systemd() { [ -d /run/systemd/system ] && [ -f "/etc/systemd/system/${SERVICE_NAME}.service" ]; }
miner_pid() { pgrep -x SRBMiner-MULTI 2>/dev/null | head -n1; }

cpu_pct() {
    local a b c d e f g h i1 t1 i2 t2
    read -r _ a b c d e f g h _ < /proc/stat; i1=$((d + e)); t1=$((a + b + c + d + e + f + g + h))
    sleep 0.4
    read -r _ a b c d e f g h _ < /proc/stat; i2=$((d + e)); t2=$((a + b + c + d + e + f + g + h))
    [ $((t2 - t1)) -gt 0 ] && echo $((100 * ((t2 - t1) - (i2 - i1)) / (t2 - t1))) || echo 0
}

API_JSON=""
api_fetch() {
    API_JSON=""
    if command -v curl >/dev/null 2>&1; then
        API_JSON="$(curl -s -m 2 "http://127.0.0.1:${API_PORT}" 2>/dev/null)"
    elif command -v wget >/dev/null 2>&1; then
        API_JSON="$(wget -qO- -T 2 "http://127.0.0.1:${API_PORT}" 2>/dev/null)"
    fi
}
jget() { printf '%s\n' "$API_JSON" | grep -m1 "\"$1\": " | sed 's/^[^:]*: *//; s/[",]//g; s/ *$//'; }

coin_label() {
    case "$COIN" in
        xtm) echo "Tari (XTM) - RandomX" ;;
        xel) echo "Xelis (XEL) - XelisHash v3" ;;
        *)   echo "$COIN - $ALGO" ;;
    esac
}
coin_url() { [ "$COIN" = xel ] && echo "https://pool.kryptex.com/xel" || echo "https://pool.kryptex.com/xtm-rx"; }

# ---------- render ----------
render() {
    load_config; set_width
    local host os cpu_model nthr cpu mem_t mem_a mem_u mem_pct up load hp_t hp_f temp
    host="$(hostname 2>/dev/null || cat /etc/hostname)"
    os="$( . /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-Linux}")"
    cpu_model="$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | sed 's/^ *//; s/([^)]*)//g; s/  */ /g')"
    [ -n "$cpu_model" ] || cpu_model="$(uname -m)"
    nthr="$(nproc)"
    cpu="$(cpu_pct)"
    mem_t=$(awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo)
    mem_a=$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo)
    mem_u=$((mem_t - mem_a)); mem_pct=$((mem_t > 0 ? 100 * mem_u / mem_t : 0))
    up=$(awk '{print int($1)}' /proc/uptime)
    load="$(cut -d' ' -f1-3 /proc/loadavg)"
    hp_t=$(awk '/^HugePages_Total:/ {print $2}' /proc/meminfo)
    hp_f=$(awk '/^HugePages_Free:/ {print $2}' /proc/meminfo)
    temp="$(cat /sys/class/thermal/thermal_zone*/temp 2>/dev/null | sort -n | tail -n1)"
    [ -n "$temp" ] && temp="$((temp / 1000))C" || temp="n/a"

    local pid etimes mode status hr1 hr15 acc rej diff lat pconn 
