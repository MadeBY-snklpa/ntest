#!/bin/bash
# =============================================================================
#  AD PORT LISTENER — SERVER (Linux/Bash version)
#
#  HOW SYNC WORKS:
#    1. Server BINDS each port first via nc, THEN signals client "READY:<port>"
#    2. Client connects, server accepts and sends ACK
#    3. Server sends "DONE:<port>:<status>" -> both move to next port
#    4. Server sends "FINISHED" -> client prints summary and exits
#
#  Requirements: bash, nc (netcat - ncat or openbsd-netcat), ss or netstat
#
#  Usage:
#    chmod +x AD_Port_Listener_SERVER.sh
#    ./AD_Port_Listener_SERVER.sh
#    ./AD_Port_Listener_SERVER.sh --control-port 59999 --timeout 30
# =============================================================================

# ── Defaults ──────────────────────────────────────────────────────────────────
CONTROL_PORT=59999
TIMEOUT=30
LOG_FILE="./AD_Listener_Results.csv"

# ── Parse arguments ───────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        --control-port) CONTROL_PORT="$2"; shift 2 ;;
        --timeout)      TIMEOUT="$2";      shift 2 ;;
        --log)          LOG_FILE="$2";     shift 2 ;;
        *) echo "Unknown argument: $1"; exit 1 ;;
    esac
done

# ── Colour helpers ────────────────────────────────────────────────────────────
GREEN="\033[0;32m"; RED="\033[0;31m"; CYAN="\033[0;36m"
YELLOW="\033[0;33m"; MAGENTA="\033[0;35m"; WHITE="\033[1;37m"; NC="\033[0m"

write_ok()  { echo -e "${GREEN}  [OK]   $1${NC}"; }
write_err() { echo -e "${RED}  [FAIL] $1${NC}"; }
write_inf() { echo -e "${CYAN}  [-->]  $1${NC}"; }
write_hdr() { echo -e "\n${YELLOW}$1${NC}"; }
write_syn() { echo -e "${MAGENTA}  [SYNC] $1${NC}"; }

# ── AD ports to test sequentially ────────────────────────────────────────────
# Format: "port:service_name"
AD_PORTS=(
    "53:DNS"
    "88:Kerberos"
    "135:RPC Endpoint Mapper"
    "139:NetBIOS Session"
    "389:LDAP"
    "443:HTTPS / LDAPS alt"
    "445:SMB / CIFS"
    "464:Kerberos Password Change"
    "636:LDAPS"
    "3268:Global Catalog LDAP"
    "3269:Global Catalog LDAPS"
    "5985:WinRM HTTP"
    "9389:AD Web Services"
    "49152:RPC Dynamic Range"
)

# ── Detect netcat flavour ─────────────────────────────────────────────────────
if command -v ncat &>/dev/null; then
    NC_BIN="ncat"
elif command -v nc &>/dev/null; then
    NC_BIN="nc"
else
    echo -e "${RED}ERROR: netcat (nc/ncat) is not installed.${NC}"
    echo "Install with:  sudo apt install netcat-openbsd   OR   sudo yum install nmap-ncat"
    exit 1
fi

# ── Check if a port is already in use by the OS ──────────────────────────────
port_in_use() {
    local port=$1
    if command -v ss &>/dev/null; then
        ss -tlnp 2>/dev/null | grep -q ":${port} " && return 0
    elif command -v netstat &>/dev/null; then
        netstat -tlnp 2>/dev/null | grep -q ":${port} " && return 0
    fi
    return 1
}

# ── Send a line over the control channel (writes to ctrl FD 3) ───────────────
send_line() {
    echo "$1" >&3
}

# ── Listen on a port, wait for one connection, send ACK ──────────────────────
# Returns 0=connected, 1=timeout/error
wait_for_connection() {
    local port=$1
    local timeout=$2
    local tmpfile
    tmpfile=$(mktemp)

    # ncat: -l listen, -p port, --wait timeout, -k allow one conn then quit
    # We write the ACK and capture remote info
    if [[ "$NC_BIN" == "ncat" ]]; then
        echo "ACK:${port}" | timeout "$timeout" ncat -l -p "$port" --send-only > /dev/null 2>&1
    else
        echo "ACK:${port}" | timeout "$timeout" nc -l -p "$port" -q 1 > /dev/null 2>&1
    fi
    return $?
}

# ── Result tracking ───────────────────────────────────────────────────────────
declare -a RESULT_PORTS
declare -a RESULT_SERVICES
declare -a RESULT_STATUSES

# ── Init log ──────────────────────────────────────────────────────────────────
echo "Timestamp,Port,Service,Status,Detail" > "$LOG_FILE"

# ═════════════════════════════════════════════════════════════════════════════
write_hdr "$(printf '=%.0s' {1..65})"
echo -e "${WHITE}  AD PORT LISTENER  --  SERVER (Linux)${NC}"
echo    "  Control port     : $CONTROL_PORT"
echo    "  Ports to test    : ${#AD_PORTS[@]}"
echo    "  Timeout per port : ${TIMEOUT}s"
echo    "  Netcat binary    : $NC_BIN"
write_hdr "$(printf '=%.0s' {1..65})"

# ── STEP 1: Open control channel, wait for client ────────────────────────────
write_inf "Waiting for client on CONTROL port $CONTROL_PORT ..."

# Open control channel as a persistent bidirectional pipe using a named FIFO
CTRL_FIFO=$(mktemp -u /tmp/ad_ctrl_XXXXXX)
mkfifo "$CTRL_FIFO"
trap "rm -f '$CTRL_FIFO'; kill 0" EXIT INT TERM

# Start nc listening on control port; connect its I/O to FD 3 (write) and FD 4 (read)
if [[ "$NC_BIN" == "ncat" ]]; then
    ncat -l -p "$CONTROL_PORT" --keep-open < "$CTRL_FIFO" &
else
    nc -l -p "$CONTROL_PORT" < "$CTRL_FIFO" &
fi
NC_CTRL_PID=$!

# Open FIFO for writing (FD 3) — this is what we write signals INTO
exec 3>"$CTRL_FIFO"

# Wait until the nc control process has a client (check if process is still running)
WAIT_DEADLINE=$(( $(date +%s) + 120 ))
CLIENT_CONNECTED=false
while [[ $(date +%s) -lt $WAIT_DEADLINE ]]; do
    # Check if nc accepted a connection by seeing if it has open sockets
    if [[ "$NC_BIN" == "ncat" ]]; then
        if ss -tnp 2>/dev/null | grep -q "pid=$NC_CTRL_PID"; then
            CLIENT_CONNECTED=true
            break
        fi
    else
        # For plain nc, just wait a moment and assume connected if process alive
        sleep 0.5
        if kill -0 "$NC_CTRL_PID" 2>/dev/null; then
            CLIENT_CONNECTED=true
            break
        fi
    fi
    sleep 0.3
done

if [[ "$CLIENT_CONNECTED" == "false" ]] && ! kill -0 "$NC_CTRL_PID" 2>/dev/null; then
    write_err "No client connected on control port within 2 minutes. Exiting."
    exit 1
fi

write_ok "Control channel established (client connected on port $CONTROL_PORT)"
echo ""

# ── STEP 2: Sequential port-by-port handshake ────────────────────────────────
TOTAL=${#AD_PORTS[@]}
SEQ=1

for entry in "${AD_PORTS[@]}"; do
    PORT="${entry%%:*}"
    SERVICE="${entry#*:}"
    TS=$(date "+%Y-%m-%d %H:%M:%S")

    write_hdr "[$SEQ / $TOTAL]  Port $PORT  --  $SERVICE"

    # -- Check if port is already owned by a real service
    IN_USE=false
    if port_in_use "$PORT"; then
        IN_USE=true
        write_ok "Port $PORT is held by a real OS service -- port IS open"
    fi

    if [[ "$IN_USE" == "false" ]]; then
        # -- Bind the port FIRST before signalling client
        write_inf "Binding port $PORT ..."

        # Start listener in background; capture its PID
        if [[ "$NC_BIN" == "ncat" ]]; then
            ( echo "ACK:${PORT}" | ncat -l -p "$PORT" --send-only 2>/dev/null ) &
        else
            ( echo "ACK:${PORT}" | nc -l -p "$PORT" -q 1 2>/dev/null ) &
        fi
        LISTENER_PID=$!

        # Give nc a moment to actually bind
        sleep 0.4

        if ! kill -0 "$LISTENER_PID" 2>/dev/null; then
            write_err "Failed to bind port $PORT (process exited immediately)"
            BIND_OK=false
        else
            BIND_OK=true
            write_inf "Port $PORT bound (PID=$LISTENER_PID) -- signalling client"
        fi
    fi

    # -- Signal client to connect NOW (port is ready)
    write_syn "Signalling client --> READY:${PORT}"
    send_line "READY:${PORT}"

    # -- Determine outcome
    if [[ "$IN_USE" == "true" ]]; then
        sleep 1.5   # let client connect to real service
        STATUS="IN_USE_BY_SERVICE"
        DETAIL="Real OS service owns port -- port is OPEN"
        write_ok "Port $PORT : $DETAIL"

    elif [[ "$BIND_OK" == "false" ]]; then
        STATUS="BIND_ERROR"
        DETAIL="Server could not bind port $PORT"
        write_err "$DETAIL"

    else
        # Wait for the background nc listener to finish (client connected = it exits)
        WAIT_END=$(( $(date +%s) + TIMEOUT ))
        CONNECTED=false
        while [[ $(date +%s) -lt $WAIT_END ]]; do
            if ! kill -0 "$LISTENER_PID" 2>/dev/null; then
                CONNECTED=true
                break
            fi
            sleep 0.2
        done

        if [[ "$CONNECTED" == "true" ]]; then
            STATUS="CONNECTED"
            DETAIL="Client connected to port $PORT"
            write_ok "Client connected --> port $PORT OPEN"
        else
            kill "$LISTENER_PID" 2>/dev/null
            wait "$LISTENER_PID" 2>/dev/null
            STATUS="TIMEOUT"
            DETAIL="No client within ${TIMEOUT}s -- port likely BLOCKED"
            write_err "Port $PORT -- no connection within ${TIMEOUT}s"
        fi
    fi

    # -- Tell client this port is done
    send_line "DONE:${PORT}:${STATUS}"
    write_syn "Sent DONE:${PORT} (status=$STATUS) -- moving to next"
    echo ""

    # Store result
    RESULT_PORTS+=("$PORT")
    RESULT_SERVICES+=("$SERVICE")
    RESULT_STATUSES+=("$STATUS")

    # Append to CSV
    echo "$TS,$PORT,$SERVICE,$STATUS,\"$DETAIL\"" >> "$LOG_FILE"

    (( SEQ++ ))
    sleep 0.3
done

# ── STEP 3: Signal completion ─────────────────────────────────────────────────
send_line "FINISHED"
sleep 0.8
exec 3>&-   # close control write FD
kill "$NC_CTRL_PID" 2>/dev/null
wait "$NC_CTRL_PID" 2>/dev/null

# ── Summary ───────────────────────────────────────────────────────────────────
write_hdr "$(printf '=%.0s' {1..65})"
echo -e "${WHITE}  SERVER RESULT SUMMARY${NC}"
write_hdr "$(printf '=%.0s' {1..65})"

PASS=0; FAIL=0
printf "  %-8s %-30s %s\n" "PORT" "SERVICE" "STATUS"
printf "  %-8s %-30s %s\n" "--------" "------------------------------" "----------"

for i in "${!RESULT_PORTS[@]}"; do
    P="${RESULT_PORTS[$i]}"
    SV="${RESULT_SERVICES[$i]}"
    ST="${RESULT_STATUSES[$i]}"
    if [[ "$ST" =~ CONNECTED|IN_USE ]]; then
        printf "${GREEN}  %-8s %-30s %s${NC}\n" "$P" "$SV" "$ST"
        (( PASS++ ))
    else
        printf "${RED}  %-8s %-30s %s${NC}\n" "$P" "$SV" "$ST"
        (( FAIL++ ))
    fi
done

echo ""
echo -e "${GREEN}  Passed : $PASS${NC}"
if [[ $FAIL -gt 0 ]]; then
    echo -e "${RED}  Failed : $FAIL${NC}"
else
    echo -e "${GREEN}  Failed : $FAIL${NC}"
fi
echo    "  Log    : $LOG_FILE"
echo ""
