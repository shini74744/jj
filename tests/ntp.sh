#!/usr/bin/env bash
# Offline tests. No root, clock changes, network access or running systemd needed.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
export TIME_SYNC_MANAGER_LIB=1 NO_COLOR=1
# shellcheck source=ntp.sh
source ./ntp.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'echo "FAIL at line $LINENO: $BASH_COMMAND" >&2' ERR
NTP_CONFIG=$work/etc/80-time-sync-manager.conf
NTP_RUNTIME_DIR=$work/run
CONFIG_FILE=$work/timezone
TIMESYNCD_CLOCK=$work/timesync-clock
NTP_WAIT_SECONDS=1
calls=$work/calls
: >"$calls"

fail() { echo "FAIL: $*" >&2; exit 1; }
reject() { if "$@" >"$work/rejected" 2>&1; then fail "unexpected success: $*"; fi; }

# A future saved timestamp must not undo a backward correction on restart.
align_saved_clock
[[ ! -e $TIMESYNCD_CLOCK ]]
printf 'state\n' >"$TIMESYNCD_CLOCK"
touch -m -d '@1000' "$TIMESYNCD_CLOCK"
align_saved_clock
[[ $(stat -c %Y "$TIMESYNCD_CLOCK") = 1000 ]]
touch -m -d '+1 hour' "$TIMESYNCD_CLOCK"
align_saved_clock
[[ $(stat -c %Y "$TIMESYNCD_CLOCK") -le $(date +%s) ]]
grep -Fxq state "$TIMESYNCD_CLOCK"
mv "$TIMESYNCD_CLOCK" "$work/saved"
ln -s "$work/saved" "$TIMESYNCD_CLOCK"
reject align_saved_clock
rm "$TIMESYNCD_CLOCK"
echo 'PASS timesyncd timestamp after backstep, missing file, older file and symlink'

install_ntp_config
grep -Fxq 'NTP=ntp.ubuntu.com time.cloudflare.com time.google.com pool.ntp.org' "$NTP_CONFIG"
inode=$(stat -c %i "$NTP_CONFIG")
install_ntp_config
[[ $(stat -c %i "$NTP_CONFIG") = "$inode" ]]
echo '# custom' >"$NTP_CONFIG"
reject install_ntp_config
grep -Fxq '# custom' "$NTP_CONFIG"
rm "$NTP_CONFIG"
ln -s "$work/site.conf" "$NTP_CONFIG"
reject install_ntp_config
[[ -L $NTP_CONFIG && ! -e $work/site.conf ]]
echo 'PASS managed drop-in, idempotency, conflict, symlink'

# Execute the embedded Python probe against a simulated resolver and UDP peer.
# Only valid replies from IPv4, IPv6 and the second address should be selected.
(
    python3() {
        shift
        command python3 -c '
import socket, sys
def resolve(host, *args):
    if host == "dns":
        raise socket.gaierror()
    hosts = ["down", "192.0.2.10"] if host == "pool" else [host]
    return [(socket.AF_INET6 if ":" in h else socket.AF_INET,
             socket.SOCK_DGRAM, 17, "", (h, 123)) for h in hosts]
class Fake:
    def __init__(self, *args): pass
    def __enter__(self): return self
    def __exit__(self, *args): pass
    def settimeout(self, t): assert t <= 2
    def connect(self, addr): self.host = addr[0]
    def send(self, data):
        assert len(data) == 48 and data[0] == 35
        self.nonce = data[40:48]
    def recv(self, size):
        if self.host == "down": raise socket.timeout()
        data = bytearray(48)
        data[:2] = bytes([36, 2])
        data[24:32] = self.nonce
        data[40:48] = bytes([1])*8
        if self.host == "short": return data[:47]
        if self.host == "stratum": data[1] = 16
        if self.host == "kod": data[1] = 0
        if self.host == "leap": data[0] |= 192
        if self.host == "mode": data[0] = 35
        if self.host == "version": data[0] = 12
        if self.host == "nonce": data[24] ^= 1
        if self.host == "zero": data[40:] = bytes(8)
        return data
socket.getaddrinfo, socket.socket = resolve, Fake
exec(sys.stdin.read())
' "$@"
    }
    result=$(probe_ntp_servers dns pool short kod stratum leap mode version nonce zero 2001:db8::1 2001:db8::1)
    [[ $result = '192.0.2.10 2001:db8::1' || $result = '2001:db8::1 192.0.2.10' ]]
)
echo 'PASS DNS, address rotation, IPv4/IPv6, duplicate and invalid replies'

# Exercise the actual deadline, including both slow and stuck D-Bus calls.
# Use a test executable so GNU timeout supervises a real child process.
(
    mkdir "$work/bin"
    cat >"$work/bin/timedatectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$POLL_LOG"
case "$POLL_CASE:$3" in
    ready:NTPSynchronized) echo yes ;;
    ready:NTPMessage) echo 'PacketCount=1' ;;
    stalled:NTPSynchronized) exec sleep 10 ;;
    second:NTPSynchronized) sleep 0.6; echo yes ;;
    second:NTPMessage) exec sleep 10 ;;
    slow:NTPSynchronized) sleep 0.5; echo no ;;
    *) exit 1 ;;
esac
STUB
    chmod 0755 "$work/bin/timedatectl"
    export PATH="$work/bin:$PATH" POLL_LOG="$work/polls" POLL_CASE=ready
    NTP_WAIT_SECONDS=1
    wait_for_ntp
    for POLL_CASE in stalled second slow; do
        : >"$POLL_LOG"
        start=$(uptime_cs)
        reject wait_for_ntp
        elapsed=$(( $(uptime_cs) - start ))
        (( elapsed >= 95 && elapsed < 145 )) || fail "$POLL_CASE elapsed ${elapsed}cs"
        grep -q NTPSynchronized "$POLL_LOG"
        if [[ $POLL_CASE == second ]]; then grep -q NTPMessage "$POLL_LOG"; fi
    done
)
echo 'PASS NTP deadline includes status queries, hung clients and sleep'

logger() { :; }
query_before() { shift; timedatectl "$@"; }
timedatectl() {
    case "$*" in
        "show -p NTPSynchronized --value") echo "$mock_synced" ;;
        "show-timesync -p ServerAddress --value") cat "$work/active" ;;
        "show-timesync -p NTPMessage --value") echo "{ PacketCount=$packets, Ignored=no }" ;;
        "set-ntp "*) echo "$*" >>"$calls" ;;
        *) return 1 ;;
    esac
}
systemctl() {
    echo "$*" >>"$calls"
    case "$1" in
        is-enabled) [[ $scenario != disabled ]] ;;
        is-active) [[ $scenario != date-failed ]] ;;
        enable) [[ $scenario != disabled ]] ;;
        restart)
            if [[ -n $mock_reply ]]; then
                grep -Fxq "NTP=$mock_reply" "$NTP_RUNTIME_DIR"/*.conf || return 1
                [[ $scenario != restart-failed ]] || return 1
                echo "$mock_reply" >"$work/active"
            fi
            [[ $scenario != restart-failed ]] ;;
        *) return 1 ;;
    esac
}
probe_ntp_servers() {
    [[ "$*" = "${NTP_SERVERS[*]} $(cat "$work/active")" ]] || return 1
    echo "$mock_reply"
}
mock_ip=192.0.2.1 mock_synced=yes packets=1 scenario=normal
echo "$mock_ip" >"$work/active"
mock_reply="192.0.2.2 $mock_ip"
try_ntp
if grep -q restart "$calls"; then fail 'restarted a healthy daemon'; fi
mock_reply=192.0.2.2
try_ntp
grep -q restart "$calls"
[[ -z $(ls -A "$NTP_RUNTIME_DIR") ]]
[[ $(cat "$work/active") = "$mock_reply" ]]
packets=0
reject try_ntp
packets=1
scenario=restart-failed
mock_reply=192.0.2.3
reject try_ntp
[[ -z $(ls -A "$NTP_RUNTIME_DIR") ]]
scenario=disabled
reject try_ntp
scenario=normal
mock_reply=''
reject try_ntp
echo 'PASS healthy daemon, failover, stale sync flag, restart failure, no NTP'

(
    # Never trust a Date header left behind by a failed TLS/HTTP request.
    curl() {
        printf 'HTTP/1.1 200 OK\r\nDATE: Thu, 01 Jan 1970 00:16:41 GMT\r\n\r\n'
        return "$curl_rc"
    }
    date() {
        if [[ $1 = +%s%3N ]]; then echo 1000000; else command date "$@"; fi
    }
    curl_rc=0
    [[ $(http_date_offset https://example.invalid) == 1 ]]
    curl_rc=60
    reject http_date_offset https://example.invalid
)
echo 'PASS HTTPS header parsing and failed transfers'

# The three peers have the same clock as the client. A shared delay of
# six seconds must never translate to a three-second clock step.
(
    curl() {
        [[ $2 = --max-time && $3 = 2 ]] || return 1
        printf 'HTTP/1.1 200 OK\r\nDate: Thu, 01 Jan 1970 00:16:46 GMT\r\n\r\n'
        if [[ $transfer = timeout ]]; then return 28; fi
    }
    date() {
        case "$1" in
            +%s%3N) read -r instant <"$work/clock"; echo "$instant"
                    echo "$((instant + delay))" >"$work/clock" ;;
            +%s%N) echo 1000000000000 ;;
            -u) if [[ $2 = -d ]]; then command date "$@"; else echo step >>"$calls"; return 1; fi ;;
            *) return 1 ;;
        esac
    }
    # Called indirectly by https_sync if the slow-sample check regresses.
    # shellcheck disable=SC2317
    manual_coarse_time() { echo prompt >>"$calls"; return 1; }
    transfer=ok
    delay=1999
    echo 1000000 >"$work/clock"
    [[ $(http_date_offset https://example.invalid) = 6 ]]
    for delay in 2000 6000 -1; do
        echo 1000000 >"$work/clock"
        : >"$calls"
        reject https_sync
        [[ ! -s $calls ]]
        grep -q '合格样本不足' "$work/rejected"
    done
    delay=10
    transfer=timeout
    reject https_sync
    [[ ! -s $calls ]]
    grep -q '合格样本不足' "$work/rejected"
)
echo 'PASS HTTPS latency cutoff, time reversal and timeout without clock writes'

http_date_offset() {
    case "$1" in
        *cloudflare*) value=$cf ;;
        *google*) value=$google ;;
        *microsoft*) value=$ms ;;
        *) return 1 ;;
    esac
    [[ $value != missing ]] || return 1
    echo "$value"
}
date() {
    case "$*" in
        "+%s") echo "$mock_epoch" ;;
        "-u -s "*)
            echo "$*" >>"$calls"
            [[ $scenario != date-failed ]] || return 1
            if [[ $scenario != undone ]]; then mock_epoch=${3#@}; fi ;;
        *) return 1 ;;
    esac
}
mock_epoch=1000
: >"$calls"
cf=0 google=missing ms=missing
reject https_sync false
cf=0 google=1 ms=6
reject https_sync false
cf=-1 google=missing ms=1
https_sync false
[[ ! -s $calls ]]
cf=5 google=2 ms=0
https_sync false
grep -Fxq -- '-u -s @1002' "$calls"
mock_epoch=1000
cf=-4 google=-2 ms=-3
https_sync false
grep -Fxq -- '-u -s @997' "$calls"
: >"$calls"
scenario=undone
reject https_sync false
grep -q '恢复 NTP 后时钟变化与预期不符' "$work/rejected"
: >"$calls"
scenario=date-failed
reject https_sync false
grep -Fxq 'set-ntp true' "$calls"
grep -Fxq 'restart systemd-timesyncd' "$calls"
echo 'PASS HTTPS quorum, spread, tolerance, offsets and NTP restoration'
