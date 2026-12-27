cat << 'EOF' > "${HOME}/sweep_softplc_rf.sh"
#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

PLC_BIN="${PLC_BIN:-${HOME}/softplc}"
TMP_DIR="${TMPDIR:-/tmp}"
CSV_OUT="${CSV_OUT:-${HOME}/softplc_csv/rf_sweep.csv}"
SCAN_MS="${SCAN_MS:-500}"
RF_TIMEOUT_MS="${RF_TIMEOUT_MS:-1000}"
DBM_ENTER="${DBM_ENTER:--75.0}"
DBM_EXIT="${DBM_EXIT:--82.0}"

if [ ! -x "${PLC_BIN}" ]; then
  echo "Missing executable: ${PLC_BIN}" >&2
  exit 1
fi

mkdir -p "$(dirname "${CSV_OUT}")"
: > "${CSV_OUT}"

declare -A STAGE_ROWS=()
declare -a CSV_HEADER_FIELDS=()
FAILURES=0

run_step() {
  local label="$1"
  shift
  local args=("$@")
  "${PLC_BIN}" \
    --scan-ms "${SCAN_MS}" \
    --rf-timeout-ms "${RF_TIMEOUT_MS}" \
    --dbm-enter "${DBM_ENTER}" \
    --dbm-exit "${DBM_EXIT}" \
    "${args[@]}" \
    --once >/dev/null

  local raw header row
  raw="$("${PLC_BIN}" --scan-ms "${SCAN_MS}" --rf-timeout-ms "${RF_TIMEOUT_MS}" --dbm-enter "${DBM_ENTER}" --dbm-exit "${DBM_EXIT}" --csv-status)"
  header="$(printf '%s\n' "${raw}" | sed -n '1p')"
  row="$(printf '%s\n' "${raw}" | sed -n '2p')"

  if [ ! -s "${CSV_OUT}" ]; then
    printf 'stage,%s\n' "${header}" > "${CSV_OUT}"
    IFS=',' read -r -a CSV_HEADER_FIELDS <<< "${header}"
  fi
  printf '%s,%s\n' "${label}" "${row}" >> "${CSV_OUT}"
  STAGE_ROWS["${label}"]="${row}"

  IFS=',' read -r _ cycle _ _ _ _ _ rf_dbm rf_ok drop_ms drop_dn seal motor alarm fault latch ton_ms ton_dn ctu_cv ctu_dn _ <<< "${row}"
  printf '%-26s cycle=%-3s RF=%-6s RF_OK=%s DROP=%s/%sms(DN=%s) M=%s A=%s F=%s LATCH=%s CTU=%s\n' \
    "${label}" "${cycle}" "${rf_dbm}" "${rf_ok}" "${drop_ms}" "${RF_TIMEOUT_MS}" "${drop_dn}" \
    "${motor}" "${alarm}" "${fault}" "${latch}" "${ctu_cv}"
}

get_field() {
  local stage="$1"
  local field="$2"
  local row="${STAGE_ROWS[${stage}]:-}"
  [ -n "${row}" ] || { printf ''; return 0; }

  local idx=-1 i
  for i in "${!CSV_HEADER_FIELDS[@]}"; do
    if [ "${CSV_HEADER_FIELDS[$i]}" = "${field}" ]; then
      idx="$i"
      break
    fi
  done
  [ "${idx}" -ge 0 ] || { printf ''; return 0; }

  local -a vals=()
  IFS=',' read -r -a vals <<< "${row}"
  printf '%s' "${vals[$idx]:-}"
}

assert_eq() {
  local name="$1"
  local actual="$2"
  local expected="$3"
  if [ "${actual}" = "${expected}" ]; then
    printf '[PASS] %s (%s == %s)\n' "${name}" "${actual}" "${expected}"
  else
    printf '[FAIL] %s (actual=%s, expected=%s)\n' "${name}" "${actual}" "${expected}" >&2
    FAILURES=$((FAILURES + 1))
  fi
}

echo "Resetting state..."
"${PLC_BIN}" --reset >/dev/null

# 1. Below enter threshold (-78.0 < -75.0): RF_OK stays 0, dropout accumulates
run_step "deadband_low"              --set RF_DBM=-78.0 --set I0_START=1 --set I3_SENSOR=1
run_step "timeout_tick_1"            --set RF_DBM=-78.0
run_step "timeout_tick_2"            --set RF_DBM=-78.0

# 1b. Negative interlock: I4_RESET=1 must NOT clear fault while RF_OK is 0
run_step "blocked_reset_rf_down"     --set I4_RESET=1
run_step "blocked_reset_rf_down_off" --set I4_RESET=0

# 2. Cross enter threshold (-74.0 >= -75.0): RF_OK=1, but Q2_FAULT remains latched
run_step "rf_lock_enter"             --set RF_DBM=-74.0
run_step "motor_run_edge1"           --set I3_SENSOR=0
run_step "motor_run_edge2"           --set I3_SENSOR=1

# 2b. Negative interlock: I4_RESET=1 must NOT clear fault while I2_ESTOP is 1
run_step "estop_asserted"            --set I2_ESTOP=1
run_step "blocked_reset_estop"       --set I4_RESET=1
run_step "blocked_reset_estop_off"   --set I4_RESET=0
run_step "estop_cleared"             --set I2_ESTOP=0

# 3. Stay inside hysteresis band (-80.0 between -82.0 and -75.0): RF_OK stays 1
run_step "hysteresis_hold"           --set RF_DBM=-80.0

# 4. Drop below exit threshold (-85.0 < -82.0): RF_OK=0, dropout timer restarts
run_step "rf_drop_exit"              --set RF_DBM=-85.0
run_step "rf_drop_tick_1"            --set RF_DBM=-85.0
run_step "rf_drop_tick_2"            --set RF_DBM=-85.0

# 5. Restore RF_OK=1 and pulse I4_RESET=1 to clear Q2_FAULT / FAULT_LATCH
run_step "rf_recover"                --set RF_DBM=-73.0
run_step "manual_reset_on"           --set I4_RESET=1
run_step "manual_reset_off"          --set I4_RESET=0

echo "--- Assertions ---"
assert_eq "hysteresis_enter_stays_0_at_-78" "$(get_field deadband_low RF_OK)" "0"
assert_eq "rf_drop_dn_latched_after_timeout" "$(get_field timeout_tick_2 RF_DROP_DN)" "1"
assert_eq "fault_latched_on_rf_dropout" "$(get_field timeout_tick_2 Q2_FAULT)" "1"
assert_eq "reset_blocked_while_rf_down_q2" "$(get_field blocked_reset_rf_down Q2_FAULT)" "1"
assert_eq "reset_blocked_while_rf_down_latch" "$(get_field blocked_reset_rf_down FAULT_LATCH)" "1"
assert_eq "rf_ok_locks_high_at_-74" "$(get_field rf_lock_enter RF_OK)" "1"
assert_eq "fault_stays_latched_after_rf_lock" "$(get_field rf_lock_enter FAULT_LATCH)" "1"
assert_eq "estop_forces_motor_off" "$(get_field estop_asserted Q0_MOTOR)" "0"
assert_eq "reset_blocked_while_estop_q2" "$(get_field blocked_reset_estop Q2_FAULT)" "1"
assert_eq "reset_blocked_while_estop_latch" "$(get_field blocked_reset_estop FAULT_LATCH)" "1"
assert_eq "hysteresis_holds_rf_ok_at_-80" "$(get_field hysteresis_hold RF_OK)" "1"
assert_eq "rf_ok_drops_below_-82" "$(get_field rf_drop_exit RF_OK)" "0"
assert_eq "rf_drop_dn_reasserted_after_exit" "$(get_field rf_drop_tick_2 RF_DROP_DN)" "1"
assert_eq "q2_fault_clears_on_i4_reset" "$(get_field manual_reset_on Q2_FAULT)" "0"
assert_eq "fault_latch_stays_0_after_reset" "$(get_field manual_reset_off FAULT_LATCH)" "0"

echo "Saved sweep CSV: ${CSV_OUT}"
if [ "${FAILURES}" -gt 0 ]; then
  echo "Sweep failed with ${FAILURES} assertion error(s)." >&2
  exit 1
fi
echo "All assertions passed."
EOF
chmod +x "${HOME}/sweep_softplc_rf.sh"
"${HOME}/sweep_softplc_rf.sh"
