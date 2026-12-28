cat > bitlocker_cli.sh << 'EOF'
#!/usr/bin/env bash
CONF="${XDG_CONFIG_HOME:-$HOME/.config}/bitlocker.conf"
declare -A CFG=([SCAN_MS]=1000 [CYCLES]=0 [CORE]=3)
declare -A NEW=() CLI=()
SYNTHETIC=0 STRICT_ENV=0 OUT_DIR=""

die() { echo "error: $*" >&2; exit 1; }
usage() { cat <<USAGE
Uso: $0 [--once] [--scan-ms N] [--cycles N] [--set KEY=VAL ...] [--reset]
        [--synthetic] [--out-dir DIR] [--strict-env]
USAGE
}

while (($#)); do
  case $1 in
    --once)       CLI[CYCLES]=1; shift ;;
    --scan-ms)    CLI[SCAN_MS]=${2:?falta N}; shift 2 ;;
    --cycles)     CLI[CYCLES]=${2:?falta N}; shift 2 ;;
    --synthetic)  SYNTHETIC=1; shift ;;
    --out-dir)    OUT_DIR=${2:?falta DIR}; shift 2 ;;
    --strict-env) STRICT_ENV=1; shift ;;
    --set)
      shift
      [[ $1 == *=* ]] || die "--set requiere KEY=VAL"
      while [[ $1 == *=* ]]; do
        [[ ${1%%=*} =~ ^[A-Z_][A-Z0-9_]*$ ]] || die "clave inválida: ${1%%=*}"
        NEW[${1%%=*}]=${1#*=}; shift
      done ;;
    --reset)      rm -f "$CONF"; shift ;;
    -h|--help)    usage; exit 0 ;;
    *)            usage >&2; exit 2 ;;
  esac
done

[[ -f $CONF ]] && while IFS='=' read -r k v; do [[ $k ]] && CFG[$k]=$v; done < "$CONF"
for k in "${!NEW[@]}"; do CFG[$k]=${NEW[$k]}; done
if ((${#NEW[@]})); then
  mkdir -p "${CONF%/*}"
  for k in "${!CFG[@]}"; do echo "$k=${CFG[$k]}"; done > "$CONF"
fi
for k in "${!CLI[@]}"; do CFG[$k]=${CLI[$k]}; done
for k in SCAN_MS CYCLES CORE; do
  [[ ${CFG[$k]} =~ ^(0|[1-9][0-9]*)$ ]] || die "$k debe ser un entero"
done
CORE=${CFG[CORE]}

# --- verificación de entorno limpio -----------------------------------
check_env() {
  local -a problems=()

  # 1) núcleo aislado
  local isolated; isolated=$(cat /sys/devices/system/cpu/isolated 2>/dev/null)
  [[ $isolated == *"$CORE"* ]] || problems+=("núcleo $CORE no está en isolcpus (isolated='$isolated')")

  # 2) gobernador performance
  local gov_file="/sys/devices/system/cpu/cpu$CORE/cpufreq/scaling_governor"
  if [[ -r $gov_file ]]; then
    local gov; gov=$(<"$gov_file")
    [[ $gov == performance ]] || problems+=("gobernador de cpu$CORE es '$gov', no 'performance'")
  else
    problems+=("no se pudo leer scaling_governor de cpu$CORE (¿cpufreq ausente?)")
  fi

  # 3) procesos corriendo en ese núcleo ahora mismo (excluye kernel threads y este script)
  local busy
  busy=$(ps -eo pid,psr,comm --no-headers 2>/dev/null \
    | awk -v c="$CORE" -v me="$$" '$2==c && $1!=me {print $1" "$3}')
  [[ -z $busy ]] || problems+=("procesos activos en núcleo $CORE: $(echo "$busy" | tr '\n' ';')")

  # 4) IRQs enrutadas al núcleo
  local irq_hits=()
  for f in /proc/irq/*/smp_affinity_list; do
    [[ -r $f ]] || continue
    grep -q "\b$CORE\b" "$f" 2>/dev/null && irq_hits+=("${f%/smp_affinity_list}")
  done
  ((${#irq_hits[@]}==0)) || problems+=("IRQs enrutadas al núcleo $CORE: ${irq_hits[*]##*irq/}")

  # 5) carga de scheduling reciente (runqueue > 0 además de nosotros)
  if [[ -r /proc/loadavg ]]; then
    local load1; load1=$(cut -d' ' -f1 /proc/loadavg)
    awk -v l="$load1" 'BEGIN{exit !(l>0.50)}' && problems+=("load average alto: $load1")
  fi

  printf '%s\n' "${problems[@]}"
}

scan() { echo "ciclo $1"; }   # TODO: lógica real de captura

run_synthetic() {
  [[ -n $OUT_DIR ]] || die "--synthetic requiere --out-dir DIR"
  mkdir -p "$OUT_DIR" || die "no se pudo crear $OUT_DIR"

  local ts report="$OUT_DIR/synthetic_report_$(date +%Y%m%dT%H%M%S).json"
  local -a env_problems=()
  mapfile -t env_problems < <(check_env)

  local env_status="ok"
  if ((${#env_problems[@]})); then
    env_status="dirty"
    if ((STRICT_ENV)); then
      {
        echo "entorno NO limpio (--strict-env activo), abortando prueba sintética:"
        printf '  - %s\n' "${env_problems[@]}"
      } >&2
    fi
  fi

  # datos simulados: N muestras sintéticas con ruido gaussiano aproximado
  local n=256 samples=()
  for ((i=0; i<n; i++)); do
    samples+=( "$(awk -v seed="$RANDOM$i" 'BEGIN{srand(seed); printf "%.6f", 100 + (rand()-0.5)*4}')" )
  done

  {
    printf '{\n'
    printf '  "mode": "synthetic",\n'
    printf '  "timestamp": "%s",\n' "$(date -Iseconds)"
    printf '  "core": %d,\n' "$CORE"
    printf '  "env_status": "%s",\n' "$env_status"
    printf '  "env_problems": [%s],\n' "$(printf '"%s",' "${env_problems[@]}" | sed 's/,$//')"
    printf '  "samples": [%s]\n' "$(IFS=,; echo "${samples[*]}")"
    printf '}\n'
  } > "$report"

  echo "reporte escrito en: $report"
  echo "estado de entorno: $env_status"
  ((${#env_problems[@]})) && printf '  - %s\n' "${env_problems[@]}"

  if ((STRICT_ENV)) && [[ $env_status == dirty ]]; then
    return 1
  fi
  return 0
}

if ((SYNTHETIC)); then
  run_synthetic
  exit $?
fi

trap 'exit 130' INT TERM
printf -v delay '%d.%03d' $((CFG[SCAN_MS]/1000)) $((CFG[SCAN_MS]%1000))
for ((i=1; CFG[CYCLES]==0 || i<=CFG[CYCLES]; i++)); do
  scan "$i"
  ((i == CFG[CYCLES])) || sleep "$delay"
done
EOF
chmod +x bitlocker_cli.sh
./bitlocker_cli.sh --synthetic --out-dir report_out --strict-env --set CORE=3
