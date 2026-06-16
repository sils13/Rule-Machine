#!/bin/bash
set -euo pipefail

# ============================================================
#  SHOW CONTROL SCRIPT
#  Controls KulpBoards, Falcon controllers, and Sonoff SPM
#  Loaded on Raspberry Pi running FPP
#  Called by FPP Scheduler at show start/end
#
#  Usage:
#    ./show_control.sh start    # Turn on power, wait for boot
#    ./show_control.sh stop     # Shutdown controllers, cut power
# ============================================================

# ------------------------------------------------------------
#  CONFIGURATION — Edit these IPs to match your network
# ------------------------------------------------------------

# KulpBoard IPs (7 total)
KULP_IPS=(
  "10.0.10.14"   # K8 Frosty
  "10.0.10.15"   # K8 GE Flakes
  "10.0.10.11"   # Yard K40
  "10.0.10.16"   # Kulp-32 Train
  "10.0.10.17"   # K8 Singing Faces
  "10.0.10.18"   # K8 Yard Pixel Forest
  "10.0.10.19"   # FPP Moving Heads
)

# Falcon Controller IPs (2 total)
FALCON_IPS=(
  "10.0.10.12"   # Garage Peak F16
  "10.0.10.13"   # Bedroom Peak F16
)

# Sonoff SPM — Main unit IP
SPM_IP="10.0.10.31"

# SPM Channel numbers (1-4) mapped to locations
# NOTE: Verify your Sonoff SPM API uses 0-based outlet indexing
# If your SPM uses 1-based indexing, adjust the outlet_index calculation in spm_channel()
SPM_CHANNEL_ROOF="1"        # Garage Roof    10.0.10.20
SPM_CHANNEL_HOUSE="2"       # Bedroom Roof   10.0.10.21
SPM_CHANNEL_YARD="3"        # Center Yard
SPM_CHANNEL_MEGATREE="4"    # Mega Tree      10.0.10.22

# Timing
BOOT_WAIT=300      # Seconds to wait after power on (5 min)
SHUTDOWN_WAIT=300  # Seconds to wait after controller shutdown (5 min)

# Verification
MAX_OFFLINE_CHECKS=5        # Number of times to check if devices are offline
OFFLINE_CHECK_INTERVAL=10   # Seconds between offline checks

# ------------------------------------------------------------
#  NOTIFICATION SETTINGS
#  Choose one or both — set ENABLE to "yes" to activate
# ------------------------------------------------------------

# --- Pushover (instant phone push notifications) ---
# Sign up free at https://pushover.net
# $5 one-time app purchase on iOS/Android
# After signup you get a User Key; create an App to get an App Token
PUSHOVER_ENABLE="no"
PUSHOVER_USER_KEY="YOUR_PUSHOVER_USER_KEY"
PUSHOVER_APP_TOKEN="YOUR_PUSHOVER_APP_TOKEN"

# --- Gmail (email notifications) ---
# Requires msmtp installed on Pi: sudo apt install msmtp -y
# Use a Gmail App Password (not your regular password)
# Generate one at: https://myaccount.google.com/apppasswords
# Run setup once: see GMAIL SETUP INSTRUCTIONS below
GMAIL_ENABLE="no"
GMAIL_TO="your@email.com"
GMAIL_FROM="your.gmail@gmail.com"

# ------------------------------------------------------------
#  GMAIL SETUP INSTRUCTIONS (run these once on your Pi)
# ------------------------------------------------------------
# sudo apt install msmtp -y
# Create /home/pi/.msmtprc with this content:
#
#   defaults
#   auth           on
#   tls            on
#   tls_trust_file /etc/ssl/certs/ca-certificates.crt
#   logfile        ~/.msmtp.log
#
#   account        gmail
#   host           smtp.gmail.com
#   port           587
#   from           your.gmail@gmail.com
#   user           your.gmail@gmail.com
#   password       YOUR_GMAIL_APP_PASSWORD
#
#   account default : gmail
#
# chmod 600 /home/pi/.msmtprc

# Determine log file location
LOG_DIR="${HOME}/.show_control"
LOG_FILE="$LOG_DIR/show_control.log"

# Create log directory if it doesn't exist
mkdir -p "$LOG_DIR" || {
  echo "ERROR: Cannot create log directory at $LOG_DIR" >&2
  exit 1
}

# Verify log file is writable
touch "$LOG_FILE" || {
  echo "ERROR: Cannot write to log file at $LOG_FILE" >&2
  exit 1
}

# ============================================================
#  HELPER FUNCTIONS
# ============================================================

log() {
  local timestamp
  timestamp=$(date '+%Y-%m-%d %H:%M:%S')
  echo "[$timestamp] $1" | tee -a "$LOG_FILE"
}

log_error() {
  local timestamp
  timestamp=$(date '+%Y-%m-%d %H:%M:%S')
  echo "[$timestamp] ERROR: $1" | tee -a "$LOG_FILE" >&2
}

# Check if required commands exist
check_dependencies() {
  local missing=0

  if ! command -v curl &> /dev/null; then
    log_error "curl is not installed. Install with: sudo apt install curl"
    missing=$((missing + 1))
  fi

  if [ "$GMAIL_ENABLE" = "yes" ] && ! command -v msmtp &> /dev/null; then
    log_error "msmtp is not installed but GMAIL_ENABLE=yes. Install with: sudo apt install msmtp"
    missing=$((missing + 1))
  fi

  if [ "$missing" -gt 0 ]; then
    log_error "Missing $missing required dependencies"
    return 1
  fi
  return 0
}

# ============================================================
#  NOTIFICATIONS
# ============================================================

# Send a Pushover push notification
# Usage: pushover_notify "Title" "Message" [priority]
# Priority: -1=quiet, 0=normal, 1=high
pushover_notify() {
  if [ "$PUSHOVER_ENABLE" != "yes" ]; then return 0; fi
  local title="$1"
  local message="$2"
  local priority="${3:-0}"

  if ! curl -s \
    --form-string "token=$PUSHOVER_APP_TOKEN" \
    --form-string "user=$PUSHOVER_USER_KEY" \
    --form-string "title=$title" \
    --form-string "message=$message" \
    --form-string "priority=$priority" \
    https://api.pushover.net/1/messages.json > /dev/null 2>&1; then
    log_error "Failed to send Pushover notification"
    return 1
  fi

  log "Pushover notification sent: $title"
  return 0
}

# Send a Gmail email notification
# Usage: gmail_notify "Subject" "Body"
gmail_notify() {
  if [ "$GMAIL_ENABLE" != "yes" ]; then return 0; fi
  local subject="$1"
  local body="$2"

  if ! echo "$body" | msmtp -s "$subject" "$GMAIL_TO" 2>/dev/null; then
    log_error "Failed to send Gmail notification"
    return 1
  fi

  log "Gmail notification sent: $subject"
  return 0
}

# Send via both channels
notify() {
  local title="$1"
  local message="$2"
  local priority="${3:-0}"
  pushover_notify "$title" "$message" "$priority" || true
  gmail_notify "$title" "$message" || true
}

# ============================================================
#  SPM CONTROL
#  Sonoff SPM DIY HTTP API
# ============================================================

spm_channel() {
  local channel=$1
  local state=$2   # "on" or "off"
  local outlet_index=$((channel - 1))

  log "SPM Channel $channel -> $state"

  if ! curl -s -X POST "http://$SPM_IP:8081/zeroconf/switches" \
    -H "Content-Type: application/json" \
    -d "{\"switches\": [{\"switch\": \"$state\", \"outlet\": $outlet_index}]}" \
    --connect-timeout 5 --max-time 10 > /dev/null 2>&1; then
    log_error "Failed to reach SPM channel $channel"
    return 1
  fi
  return 0
}

spm_all() {
  local state=$1
  log "SPM all channels -> $state"
  spm_channel "$SPM_CHANNEL_ROOF" "$state" || true
  spm_channel "$SPM_CHANNEL_HOUSE" "$state" || true
  spm_channel "$SPM_CHANNEL_YARD" "$state" || true
  spm_channel "$SPM_CHANNEL_MEGATREE" "$state" || true
}

# ============================================================
#  CONTROLLER SHUTDOWN & VERIFICATION
# ============================================================

shutdown_kulps() {
  log "Sending shutdown to all KulpBoards..."
  for ip in "${KULP_IPS[@]}"; do
    log "  Shutting down KulpBoard at $ip"
    if ! curl -s "http://$ip/api/system/shutdown" \
      --connect-timeout 5 --max-time 10 > /dev/null 2>&1; then
      log_error "Could not reach KulpBoard at $ip"
    fi
    sleep 1
  done
}

shutdown_falcons() {
  log "Sending shutdown to all Falcon controllers..."
  for ip in "${FALCON_IPS[@]}"; do
    log "  Shutting down Falcon at $ip"
    if ! curl -s "http://$ip/api/system/shutdown" \
      --connect-timeout 5 --max-time 10 > /dev/null 2>&1; then
      log_error "Could not reach Falcon at $ip"
    fi
    sleep 1
  done
}

# Check if a controller is offline
is_controller_offline() {
  local ip=$1
  local response
  response=$(curl -s "http://$ip/api/system/status" \
    --connect-timeout 3 --max-time 5 -o /dev/null -w "%{http_code}" 2>&1) || true
  [ "$response" != "200" ]
}

# Wait for all controllers to be offline
verify_all_offline() {
  log "Verifying all controllers are offline..."
  local check=0

  while [ $check -lt $MAX_OFFLINE_CHECKS ]; do
    local all_offline=true

    for ip in "${KULP_IPS[@]}" "${FALCON_IPS[@]}"; do
      if ! is_controller_offline "$ip"; then
        all_offline=false
        log "  Waiting for controller at $ip to go offline..."
      fi
    done

    if [ "$all_offline" = true ]; then
      log "All controllers are confirmed offline."
      return 0
    fi

    check=$((check + 1))
    if [ $check -lt $MAX_OFFLINE_CHECKS ]; then
      log "Check $check/$MAX_OFFLINE_CHECKS failed. Waiting ${OFFLINE_CHECK_INTERVAL}s before retry..."
      sleep "$OFFLINE_CHECK_INTERVAL"
    fi
  done

  log_error "Could not verify all controllers offline after $MAX_OFFLINE_CHECKS checks"
  return 1
}

# ============================================================
#  START SEQUENCE
#  1. Turn on all SPM channels
#  2. Wait for controllers to boot
# ============================================================

start_show() {
  log "========================================"
  log "SHOW START SEQUENCE BEGINNING"
  log "========================================"

  log "Turning on power to all locations..."
  spm_all "on"

  log "Waiting $BOOT_WAIT seconds for controllers to boot..."
  sleep "$BOOT_WAIT"

  log "Controllers should be ready. FPP will begin show playback."
  log "========================================"
  log "SHOW START SEQUENCE COMPLETE"
  log "========================================"
  notify "🎄 Show Started" "All locations powered on and controllers booted. Show is running."
}

# ============================================================
#  STOP SEQUENCE
#  1. Shutdown all KulpBoards
#  2. Shutdown all Falcons
#  3. Verify all are offline
#  4. Cut power to all locations via SPM
# ============================================================

stop_show() {
  log "========================================"
  log "SHOW STOP SEQUENCE BEGINNING"
  log "========================================"

  # Stop FPP playback first
  log "Stopping FPP playback..."
  if ! curl -s "http://localhost/api/playlists/stop" \
    --connect-timeout 5 --max-time 10 > /dev/null 2>&1; then
    log_error "Could not reach FPP to stop playback (may be already stopped)"
  fi

  # Shutdown all controllers
  shutdown_kulps
  shutdown_falcons

  log "Waiting $SHUTDOWN_WAIT seconds for clean controller shutdown..."
  sleep "$SHUTDOWN_WAIT"

  # Verify controllers are offline before cutting power
  if ! verify_all_offline; then
    log_error "Some controllers may still be online. Proceeding with power cut anyway."
    notify "⚠️ Show Warning" "Power cut in progress but some controllers may not have shut down cleanly."
  fi

  # Cut power independently per location
  log "Cutting power to all locations..."
  spm_channel "$SPM_CHANNEL_ROOF" "off" || true
  sleep 2
  spm_channel "$SPM_CHANNEL_HOUSE" "off" || true
  sleep 2
  spm_channel "$SPM_CHANNEL_YARD" "off" || true
  sleep 2
  spm_channel "$SPM_CHANNEL_MEGATREE" "off" || true

  log "All power cut. Show stopped."
  log "========================================"
  log "SHOW STOP SEQUENCE COMPLETE"
  log "========================================"
  notify "🎄 Show Stopped" "All controllers shut down and power cut. Good night!"
}

# ============================================================
#  EMERGENCY STOP — cuts power immediately, no graceful shutdown
#  Use only if controllers are unresponsive
# ============================================================

emergency_stop() {
  log "!!!  EMERGENCY STOP — CUTTING ALL POWER IMMEDIATELY  !!!"
  spm_all "off"
  log "All power cut."
  notify "⚠️ EMERGENCY STOP" "All power cut immediately — controllers may not have shut down cleanly." 1
}

# ============================================================
#  STATUS CHECK
#  Pings all controllers and SPM, reports online/offline
# ============================================================

check_status() {
  echo ""
  echo "========================================"
  echo " SHOW NETWORK STATUS CHECK"
  echo " $(date '+%Y-%m-%d %H:%M:%S')"
  echo "========================================"

  local ONLINE=0
  local OFFLINE=0
  local OFFLINE_LIST=""

  # Check KulpBoards
  echo ""
  echo "--- KulpBoards ---"
  local KULP_NAMES=("K8 Frosty" "K8 GE Flakes" "Yard K40" "Kulp-32 Train" "K8 Singing Faces" "K8 Yard Pixel Forest" "FPP Moving Heads")
  for i in "${!KULP_IPS[@]}"; do
    local ip="${KULP_IPS[$i]}"
    local name="${KULP_NAMES[$i]}"
    local response
    response=$(curl -s "http://$ip/api/system/status" \
      --connect-timeout 3 --max-time 5 -o /dev/null -w "%{http_code}" 2>&1) || response="0"
    if [ "$response" = "200" ]; then
      echo "  [  ONLINE  ]  $name ($ip)"
      ((ONLINE++)) || true
    else
      echo "  [ OFFLINE  ]  $name ($ip)"
      ((OFFLINE++)) || true
      OFFLINE_LIST+="$name ($ip)"$'\n'
    fi
  done

  # Check Falcons
  echo ""
  echo "--- Falcon Controllers ---"
  local FALCON_NAMES=("Garage Peak F16" "Bedroom Peak F16")
  for i in "${!FALCON_IPS[@]}"; do
    local ip="${FALCON_IPS[$i]}"
    local name="${FALCON_NAMES[$i]}"
    local response
    response=$(curl -s "http://$ip/api/system/status" \
      --connect-timeout 3 --max-time 5 -o /dev/null -w "%{http_code}" 2>&1) || response="0"
    if [ "$response" = "200" ]; then
      echo "  [  ONLINE  ]  $name ($ip)"
      ((ONLINE++)) || true
    else
      echo "  [ OFFLINE  ]  $name ($ip)"
      ((OFFLINE++)) || true
      OFFLINE_LIST+="$name ($ip)"$'\n'
    fi
  done

  # Check SPM
  echo ""
  echo "--- Sonoff SPM ---"
  local response
  response=$(curl -s "http://$SPM_IP:8081/zeroconf/info" \
    --connect-timeout 3 --max-time 5 -o /dev/null -w "%{http_code}" 2>&1) || response="0"
  if [ "$response" = "200" ]; then
    echo "  [  ONLINE  ]  SPM Main Unit ($SPM_IP)"
    ((ONLINE++)) || true
  else
    echo "  [ OFFLINE  ]  SPM Main Unit ($SPM_IP)"
    ((OFFLINE++)) || true
    OFFLINE_LIST+="SPM Main Unit ($SPM_IP)"$'\n'
  fi

  # Summary
  local TOTAL=$((ONLINE + OFFLINE))
  echo ""
  echo "========================================"
  echo " RESULT: $ONLINE/$TOTAL devices online"
  if [ "$OFFLINE" -gt 0 ]; then
    echo " WARNING: $OFFLINE device(s) not responding"
  else
    echo " All devices ready for show."
  fi
  echo "========================================"
  echo ""

  # Log the result
  log "Status check: $ONLINE/$TOTAL devices online, $OFFLINE offline"

  # Send notification
  if [ "$OFFLINE" -gt 0 ]; then
    local message="Status check: $ONLINE/$TOTAL devices online.

Offline devices:
$OFFLINE_LIST
Check your controllers."
    notify "⚠️ Show Warning: $OFFLINE Device(s) Offline" "$message" 1
  else
    notify "✅ Show Status: All Clear" "Status check: All $TOTAL devices online and ready for show."
  fi
}

# ============================================================
#  MAIN
# ============================================================

check_dependencies || exit 1

case "${1:-}" in
  start)
    start_show
    ;;
  stop)
    stop_show
    ;;
  emergency)
    emergency_stop
    ;;
  status)
    check_status
    ;;
  *)
    echo "Usage: $0 {start|stop|emergency|status}"
    echo ""
    echo "  start      - Power on all locations, wait for boot"
    echo "  stop       - Graceful shutdown of all controllers, then cut power"
    echo "  emergency  - Cut all power immediately (no graceful shutdown)"
    echo "  status     - Check which controllers are online/offline"
    exit 1
    ;;
esac
