#!/usr/bin/env bash
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TMP=$(mktemp -d)
trap 'if [ "${KEEP_TMP:-0}" = 1 ]; then printf "test tmp: %s\n" "$TMP" >&2; else rm -rf -- "$TMP"; fi' EXIT
MOCK_BIN="$TMP/bin"
mkdir -p "$MOCK_BIN"
failures=0

pass() {
  printf 'ok - %s\n' "$1"
}
fail() {
  printf 'not ok - %s\n' "$1"
  failures=$((failures+1))
}
assert_contains() {
  if grep -qF -- "$2" "$1"; then
    pass "$3"
  else
    fail "$3"
  fi
}
assert_empty() {
  if [ ! -s "$1" ]; then
    pass "$2"
  else
    fail "$2"
  fi
}
run_scan() {
  local scenario=$1
  local label=$scenario
  shift
  if [ "${1:-}" = --why ]; then
    label=${2:-why}
  fi
  MOCK_SCENARIO=$scenario PATH="$MOCK_BIN:$PATH" bash "$ROOT/cleanup-scan.sh" "$@" > "$TMP/$label.stdout" 2> "$TMP/$label.stderr"
}

cat > "$MOCK_BIN/dpkg-query" <<'EOF'
#!/usr/bin/env bash
format=""
packages=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    -W) shift ;;
    -f=*) format=${1#-f=}; shift ;;
    -S) exit 1 ;;
    *) packages+=("$1"); shift ;;
  esac
done
record() {
  case "$1" in
    libfoo|libfoo:amd64) printf 'libfoo:amd64\tlibfoo\tinstalled\toptional\tno\tamd64\tlibs\n' ;;
    libnoop|libnoop:amd64) printf 'libnoop:amd64\tlibnoop\tinstalled\toptional\tno\tamd64\tlibs\n' ;;
    libc6-dbg|libc6-dbg:amd64) printf 'libc6-dbg:amd64\tlibc6-dbg\tinstalled\toptional\tno\tamd64\tlibs\n' ;;
    libbar|libbar:amd64) printf 'libbar:amd64\tlibbar\tinstalled\toptional\tno\tamd64\tlibs\n' ;;
    libbaz|libbaz:amd64) printf 'libbaz:amd64\tlibbaz\tinstalled\toptional\tno\tamd64\tlibs\n' ;;
    rcpkg) printf 'rcpkg\trcpkg\tconfig-files\toptional\tno\tall\tutils\n' ;;
    *) return 1 ;;
  esac
}
key() {
  case "$1" in
    libfoo|libfoo:amd64) printf 'libfoo:amd64\n' ;;
    libnoop|libnoop:amd64) printf 'libnoop:amd64\n' ;;
    libc6-dbg|libc6-dbg:amd64) printf 'libc6-dbg:amd64\n' ;;
    libbar|libbar:amd64) printf 'libbar:amd64\n' ;;
    libbaz|libbaz:amd64) printf 'libbaz:amd64\n' ;;
    rcpkg) printf 'rcpkg\n' ;;
    *) return 1 ;;
  esac
}
if [ "${#packages[@]}" -eq 0 ]; then
  [ "$MOCK_SCENARIO" = empty ] && exit 0
  for p in libfoo libnoop libc6-dbg; do
    record "$p" || exit 1
  done
  exit 0
fi
for p in "${packages[@]}"; do
  [ "$MOCK_SCENARIO" = empty ] && exit 1
  case "$MOCK_SCENARIO" in
    basic|batchfail)
      case "$p" in
        libfoo|libfoo:amd64|libnoop|libnoop:amd64|libc6-dbg|libc6-dbg:amd64) ;;
        *) exit 1 ;;
      esac
      ;;
    why)
      case "$p" in
        libfoo|libfoo:amd64|libbar|libbar:amd64|libbaz|libbaz:amd64|rcpkg) ;;
        *) exit 1 ;;
      esac
      ;;
  esac
  if [[ "$format" == *'${binary:Package}\t${Package}'* ]]; then
    record "$p" || exit 1
  elif [[ "$format" == *'${binary:Package}\t${Architecture}'* ]]; then
    key "$p" | tr -d '\n' || exit 1
    case "$p" in
      rcpkg) printf '\tall\tconfig-files\t1.0\toptional\n' ;;
      *) printf '\tamd64\tinstalled\t1.0\toptional\n' ;;
    esac
  elif [[ "$format" == *'${binary:Package}\n'* ]]; then
    key "$p" || exit 1
  elif [[ "$format" == *'${Version}\n'* ]]; then
    key "$p" >/dev/null || exit 1
    printf '1.0\n'
  elif [[ "$format" == *'${Section}\n'* ]]; then
    key "$p" >/dev/null || exit 1
    case "$p" in
      rcpkg) printf 'utils\n' ;;
      *) printf 'libs\n' ;;
    esac
  elif [[ "$format" == *'${Installed-Size}\n'* ]]; then
    key "$p" >/dev/null || exit 1
    printf '1024\n'
  elif [[ "$format" == *'${db:Status-Status}\t${Version}\t${Architecture}'* ]]; then
    key "$p" >/dev/null || exit 1
    case "$p" in
      rcpkg) printf 'config-files\t1.0\tall\n' ;;
      *) printf 'installed\t1.0\tamd64\n' ;;
    esac
  elif [[ "$format" == *'${db:Status-Status}\n'* ]]; then
    key "$p" >/dev/null || exit 1
    case "$p" in
      rcpkg) printf 'config-files\n' ;;
      *) printf 'installed\n' ;;
    esac
  else
    exit 1
  fi
done
EOF

cat > "$MOCK_BIN/dpkg" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = -L ] || exit 1
p=${2:-}
case "$MOCK_SCENARIO:$p" in
  basic:libfoo*|basic:libnoop*|basic:libc6-dbg*|batchfail:libfoo*|batchfail:libnoop*|batchfail:libc6-dbg*|why:libfoo*|why:libbar*|why:libbaz*)
    printf '/usr/lib/%s.so.1\n' "${p%%:*}"
    ;;
  *) exit 1 ;;
esac
EOF

cat > "$MOCK_BIN/apt-cache" <<'EOF'
#!/usr/bin/env bash
cmd=${1:-}
[ "$#" -gt 0 ] && shift
case "$cmd" in
  rdepends)
    p=${!#}
    printf '%s\nReverse Depends:\n' "$p"
    ;;
  depends)
    c=${1:-}
    if [ "$MOCK_SCENARIO" = why ]; then
      case "${c%%:*}" in
        libbar) printf 'libbar\n  Depends: libfoo\n' ;;
        libbaz) printf 'libbaz\n  Depends: libbar\n' ;;
      esac
    fi
    ;;
  show)
    printf 'Package: mock\nVersion: 1.0\n'
    ;;
  policy)
    printf 'mock:\n  Installed: (none)\n  Candidate: (none)\n'
    ;;
  search)
    exit 0
    ;;
  madison)
    printf 'mock | 1.0 | mock\n'
    ;;
esac
exit 0
EOF

cat > "$MOCK_BIN/apt-get" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = indextargets ]; then
  exit 0
fi
while [ "$#" -gt 0 ]; do
  if [ "$1" = purge ]; then
    shift
    break
  fi
  shift
done
packages=("$@")
if [ "$MOCK_SCENARIO" = why ] && { [ "${packages[0]:-}" = libfoo ] || [ "${packages[0]:-}" = libfoo:amd64 ]; }; then
  printf 'Purg libfoo [1.0]\nPurg libbar [1.0]\nPurg libbaz [1.0]\n'
  exit 0
fi
if [ "$MOCK_SCENARIO" = batchfail ] && [ "${#packages[@]}" -gt 1 ]; then
  exit 1
fi
for p in "${packages[@]}"; do
  if [ "$MOCK_SCENARIO" = basic ] && [ "${p%%:*}" = libnoop ]; then
    printf '0 upgraded, 0 newly installed, 0 to remove and 0 not upgraded.\n'
    exit 0
  fi
  printf 'Purg %s [1.0]\n' "${p%%:*}"
done
exit 0
EOF

cat > "$MOCK_BIN/apt-mark" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = showmanual ] || exit 1
exit 0
EOF
chmod +x "$MOCK_BIN"/*

run_scan empty "$TMP/out-empty"
assert_empty "$TMP/out-empty/11-simulation-errors.txt" 'empty input produces no simulation errors'
assert_contains "$TMP/out-empty/summary.txt" 'cleanup-scan結果' 'empty input writes a summary'

run_scan basic "$TMP/out-basic"
assert_contains "$TMP/out-basic/01-dependency-candidates.txt" 'libfoo:amd64' 'single-package purge is a candidate'
assert_contains "$TMP/out-basic/11-simulation-errors.txt" 'libnoop:amd64' 'no-op purge is an error'
assert_contains "$TMP/out-basic/20-runtime-suspect.txt" 'libc6-dbg:amd64' 'architecture-qualified debug package is protected'
assert_empty "$TMP/out-basic/10-collateral.txt" 'single-package purge has no collateral'

run_scan batchfail "$TMP/out-batchfail"
assert_contains "$TMP/out-batchfail/summary.txt" '一括purgeシミュレーションに失敗' 'batch failure is reported'

run_scan why --why libfoo
assert_contains "$TMP/libfoo.stdout" '直接の依存者:' 'why reports direct dependents'
assert_contains "$TMP/libfoo.stdout" 'libbar:amd64' 'why reports the direct dependent package'
assert_contains "$TMP/libfoo.stdout" '上記を介した間接的な巻き添え:' 'why reports indirect packages'
assert_contains "$TMP/libfoo.stdout" 'libbaz:amd64' 'why reports the indirect package'

run_scan why --why rcpkg
assert_contains "$TMP/rcpkg.stdout" '状態:' 'rc package uses a status label'
if grep -qF 'installed:' "$TMP/rcpkg.stdout"; then
  fail 'rc package is not labelled installed'
else
  pass 'rc package is not labelled installed'
fi

if [ "$failures" -eq 0 ]; then
  printf 'all tests passed\n'
  exit 0
fi
printf '%s test(s) failed\n' "$failures"
exit 1
