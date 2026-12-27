#!/usr/bin/env bash
set -u
export LC_ALL=C

usage() {
  printf '%s\n' "使い方: $0 [--with-apps] [出力ディレクトリ]" "       $0 --why <パッケージ名>" >&2
}

WITH_APPS=0
WHY_PKG=""
OUTDIR_ARG=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --with-apps)
      WITH_APPS=1
      shift
      ;;
    --why)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      [ -z "$WHY_PKG" ] || { usage; exit 2; }
      WHY_PKG=$2
      shift 2
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        [ -z "$OUTDIR_ARG" ] || { usage; exit 2; }
        OUTDIR_ARG=$1
        shift
      done
      ;;
    -*)
      usage
      exit 2
      ;;
    *)
      [ -z "$OUTDIR_ARG" ] || { usage; exit 2; }
      OUTDIR_ARG=$1
      shift
      ;;
  esac
done
if [ -n "$WHY_PKG" ]; then
  [ -z "$OUTDIR_ARG" ] && [ "$WITH_APPS" -eq 0 ] || { usage; exit 2; }
fi
OUTDIR=${OUTDIR_ARG:-./cleanup-report-$(date +%Y%m%d-%H%M)}
JOBS=${JOBS:-8}
case "$JOBS" in
  ''|*[!0-9]*) printf 'JOBSは正の整数で指定してください\n' >&2; exit 2 ;;
esac
[ "$JOBS" -gt 0 ] || { printf 'JOBSは正の整数で指定してください\n' >&2; exit 2; }
for cmd in apt-cache apt-get dpkg-query dpkg apt-mark xargs realpath mktemp; do
  command -v "$cmd" >/dev/null 2>&1 || { printf '%sが見つかりません\n' "$cmd" >&2; exit 1; }
done

TMPDIR_WORK=$(mktemp -d) || exit 1
trap 'rm -rf -- "$TMPDIR_WORK"' EXIT
PKGUTIL="$TMPDIR_WORK/pkgutil.sh"
export PKGUTIL
cat > "$PKGUTIL" <<'EOF'
pkg_keys() {
  local out
  out=$(dpkg-query -W -f='${binary:Package}\n' "$1" 2>/dev/null) || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out" | sort -u
}
pkg_one() {
  local keys count
  keys=$(pkg_keys "$1") || return 1
  count=$(printf '%s\n' "$keys" | wc -l)
  [ "$count" -eq 1 ] || return 1
  printf '%s\n' "$keys"
}
canonical_list() {
  local p key
  while IFS= read -r p; do
    [ -n "$p" ] || return 1
    key=$(pkg_one "$p") || return 1
    printf '%s\n' "$key"
  done
}
simulate_purge() {
  SIM_OUT=$(apt-get -s purge "$1" 2>&1)
  SIM_RC=$?
  SIM_REMOVED=$(printf '%s\n' "$SIM_OUT" | awk '$1=="Purg" || $1=="Remv"{print $2}' | sort -u)
}
dependency_records() {
  local c="$1" out tok keys key
  out=$(apt-cache depends "$c" 2>/dev/null) || return 1
  while IFS= read -r tok; do
    [ -n "$tok" ] || continue
    printf 'R:%s\n' "$tok"
    if keys=$(pkg_keys "$tok" 2>/dev/null); then
      while IFS= read -r key; do
        [ -n "$key" ] && printf 'K:%s\n' "$key"
      done <<< "$keys"
    fi
  done < <(printf '%s\n' "$out" | awk '$1=="Depends:" || $1=="PreDepends:" || $1=="Pre-Depends:" {print $2}' | sed 's/^<//; s/>$//' | sort -u)
}
package_provides() {
  local t="$1" inst show
  inst=$(dpkg-query -W -f='${Version}\n' "$t" 2>/dev/null) || inst=""
  if [ -n "$inst" ] && [ "$(printf '%s\n' "$inst" | wc -l)" -eq 1 ]; then
    show=$(apt-cache show --no-all-versions "$t=$inst" 2>/dev/null) || show=""
  else
    show=$(apt-cache show --no-all-versions "$t" 2>/dev/null) || show=""
  fi
  printf '%s\n' "$show" | sed -n 's/^Provides: //p' | tr ',' '\n' | sed 's/^ *//; s/[ (].*//' | grep -v '^$' | sort -u
}
EOF
. "$PKGUTIL"

manual_out=$(apt-mark showmanual) || { printf 'apt-mark showmanualに失敗しました\n' >&2; exit 1; }
: > "$TMPDIR_WORK/manual-raw"
while IFS= read -r p; do
  [ -n "$p" ] || continue
  printf '%s\n' "$p" >> "$TMPDIR_WORK/manual-raw"
done < <(printf '%s\n' "$manual_out" | sort -u)
: > "$TMPDIR_WORK/manual"
while IFS= read -r p; do
  [ -n "$p" ] || continue
  if keys=$(pkg_keys "$p" 2>/dev/null); then
    printf '%s\n' "$keys" >> "$TMPDIR_WORK/manual"
  else
    printf '%s\n' "$p" >> "$TMPDIR_WORK/manual"
  fi
done < "$TMPDIR_WORK/manual-raw"
sort -u "$TMPDIR_WORK/manual" -o "$TMPDIR_WORK/manual"

why_mode() {
  local t="$1" st st_rc statusval policy_out policy_rc cand tt escaped similar
  local target_key r rkey target_removed n hits rc
  t=$1
  printf '== %s の調査\n' "$t"
  st=$(dpkg-query -W -f='${binary:Package}\t${Architecture}\t${db:Status-Status}\t${Version}\t${Priority}\n' "$t" 2>/dev/null)
  st_rc=$?
  statusval=$(printf '%s\n' "$st" | awk -F'\t' '$3!="not-installed"{print $3}' | sort -u)
  if [ "$st_rc" -ne 0 ] || [ -z "$st" ] || [ -z "$statusval" ]; then
    policy_out=$(apt-cache policy "$t" 2>/dev/null)
    policy_rc=$?
    if [ "$policy_rc" -eq 0 ] && { [ -z "$policy_out" ] || printf '%s\n' "$policy_out" | grep -q 'Installed: (none)'; }; then
      cand=$(printf '%s\n' "$policy_out" | sed -n 's/^ *Candidate: //p' | awk 'NR==1{print;exit}')
      if [ -z "$cand" ] || [ "$cand" = "(none)" ]; then
        printf '  インストールされていません。カレントのリポジトリにも存在しません\n'
      else
        printf '  インストールされていません（リポジトリの候補: %s）\n' "$cand"
      fi
      tt=${t%%:*}
      case "$tt" in
        *[!A-Za-z0-9+.:-]*) printf '  類似名: パッケージ名に使用できない文字があります\n' ;;
        *)
          escaped=$(printf '%s' "$tt" | sed 's/[.+]/\\&/g')
          similar=$(apt-cache search --names-only "^${escaped}" 2>/dev/null | awk -v q="$tt" -v full="$t" '$1!=q && $1!=full{print $1}' | awk 'NR<=5{print $1}' | tr '\n' ' ')
          printf '  類似名: %s\n' "$similar"
          ;;
      esac
      return 0
    fi
    printf '  状態またはリポジトリ情報を取得できません\n' >&2
    return 1
  fi
  if printf '%s\n' "$statusval" | grep -qx 'config-files'; then
    printf '%s\n' "$st" | sed 's/^/  状態: /'
    printf '  設定ファイルのみ残存（実体は未インストール）。完全除去: sudo dpkg --purge %s\n' "$t"
    return 0
  fi
  if printf '%s\n' "$statusval" | grep -qx 'installed'; then
    printf '%s\n' "$st" | sed 's/^/  installed: /'
  else
    printf '%s\n' "$st" | sed 's/^/  状態: /'
  fi
  target_key=$(pkg_one "$t") || { printf '  パッケージを一意に特定できません\n' >&2; return 1; }
  if grep -Fxq "$target_key" "$TMPDIR_WORK/manual" || grep -Fxq "$t" "$TMPDIR_WORK/manual" || grep -Fxq "${t%%:*}" "$TMPDIR_WORK/manual"; then
    printf '  apt-mark: manual（明示的にインストールされた扱い）\n'
  else
    printf '  apt-mark: auto（依存関係の解決で導入された扱い）\n'
  fi
  simulate_purge "$t"
  if [ "$SIM_RC" -ne 0 ] || [ -z "$SIM_REMOVED" ]; then
    printf '  シミュレーションに失敗しました（終了コード: %s）\n' "$SIM_RC" >&2
    return 1
  fi
  : > "$TMPDIR_WORK/why-closure"
  target_removed=0
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    rkey=$(pkg_one "$r") || { printf '  削除計画のパッケージを一意に特定できません: %s\n' "$r" >&2; return 1; }
    if [ "$rkey" = "$target_key" ]; then
      target_removed=1
    else
      printf '%s\n' "$rkey" >> "$TMPDIR_WORK/why-closure"
    fi
  done <<< "$SIM_REMOVED"
  if [ "$target_removed" -ne 1 ]; then
    printf '  削除計画に対象自身が含まれていません\n' >&2
    return 1
  fi
  sort -u "$TMPDIR_WORK/why-closure" -o "$TMPDIR_WORK/why-closure"
  n=$(wc -l < "$TMPDIR_WORK/why-closure")
  if [ "$n" -eq 0 ]; then
    printf '  他のインストール済みパッケージから依存関係上必要とされていません（単体で削除可能）\n'
    printf '  注意: NSS・プラグイン・D-Busなどの実行時ロードは依存関係に現れないため、削除前に目視確認してください\n'
    return 0
  fi
  : > "$TMPDIR_WORK/why-patterns"
  printf 'K:%s\n' "$target_key" >> "$TMPDIR_WORK/why-patterns"
  {
    printf '%s\n' "$t" "${t%%:*}"
    package_provides "$t"
  } | sed '/^$/d' | sort -u | while IFS= read -r p; do
    printf 'R:%s\n' "$p" >> "$TMPDIR_WORK/why-patterns"
  done
  sort -u "$TMPDIR_WORK/why-patterns" -o "$TMPDIR_WORK/why-patterns"
  export WHY_PATTERNS="$TMPDIR_WORK/why-patterns"
  : > "$TMPDIR_WORK/why-direct"
  : > "$TMPDIR_WORK/why-direct-errors"
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    records=$(dependency_records "$c") || {
      printf '    %s  <- 依存調査失敗\n' "$c" >> "$TMPDIR_WORK/why-direct-errors"
      continue
    }
    if [ -n "$records" ]; then
      hits=$(printf '%s\n' "$records" | grep -Fxf "$WHY_PATTERNS")
      grep_rc=$?
      if [ "$grep_rc" -eq 0 ]; then
        hits=$(printf '%s\n' "$hits" | sed 's/^[KR]://' | sort -u | tr '\n' ' ')
        printf '    %s  <- 依存: %s\n' "$c" "$hits" >> "$TMPDIR_WORK/why-direct"
      elif [ "$grep_rc" -gt 1 ]; then
        printf '    %s  <- 依存調査失敗\n' "$c" >> "$TMPDIR_WORK/why-direct-errors"
      fi
    fi
  done < "$TMPDIR_WORK/why-closure"
  if [ -s "$TMPDIR_WORK/why-direct-errors" ]; then
    printf '  依存調査に失敗したパッケージがあります。直接・間接の分類は確定できません:\n'
    cat "$TMPDIR_WORK/why-direct-errors"
    printf '  削除計画のパッケージ:\n'
    sed 's/^/    /' "$TMPDIR_WORK/why-closure"
    return 0
  fi
  printf '  このパッケージを削除すると合計 %s 個が巻き添えで削除される:\n' "$n"
  if [ -s "$TMPDIR_WORK/why-direct" ]; then
    printf '  直接の依存者:\n'
    cat "$TMPDIR_WORK/why-direct"
    comm -23 "$TMPDIR_WORK/why-closure" <(awk '{print $1}' "$TMPDIR_WORK/why-direct" | sort -u) > "$TMPDIR_WORK/why-indirect"
    if [ -s "$TMPDIR_WORK/why-indirect" ]; then
      printf '  上記を介した間接的な巻き添え:\n'
      sed 's/^/    /' "$TMPDIR_WORK/why-indirect"
    fi
  else
    printf '  直接の依存者は見つかりませんでしたが、削除計画に他のパッケージがあります:\n'
    sed 's/^/    /' "$TMPDIR_WORK/why-closure"
  fi
}

if [ -n "$WHY_PKG" ]; then
  why_mode "$WHY_PKG"
  exit $?
fi

mkdir -p "$OUTDIR" || exit 1
OUTDIR=$(realpath "$OUTDIR") || exit 1
CAND="$OUTDIR/00-candidates.txt"
CANDIDATE_LIBS="$OUTDIR/01-dependency-candidates.txt"
CANDIDATE_OTHERS="$OUTDIR/02-dependency-candidates-others.txt"
MANUAL_EXCLUDED="$OUTDIR/03-manual-excluded.txt"
STALE="$OUTDIR/04-stale-manual.txt"
COLLATERAL="$OUTDIR/10-collateral.txt"
ERRORS="$OUTDIR/11-simulation-errors.txt"
SUSPECT="$OUTDIR/20-runtime-suspect.txt"
RC="$OUTDIR/30-rc-configfiles.txt"
SUMMARY="$OUTDIR/summary.txt"

if ! dpkg-query -W -f='${binary:Package}\t${Package}\t${db:Status-Status}\t${Priority}\t${Essential}\t${Architecture}\t${Section}\n' > "$TMPDIR_WORK/all-packages"; then
  printf 'dpkgのパッケージ情報を取得できません\n' >&2
  exit 1
fi
awk -F'\t' '$3=="installed"{print $1}' "$TMPDIR_WORK/all-packages" | sort -u > "$TMPDIR_WORK/installed"
awk -F'\t' '$3=="installed"{print $1"\t"$2"\t"$4"\t"$5"\t"$6"\t"$7}' "$TMPDIR_WORK/all-packages" | sort -u > "$TMPDIR_WORK/installed-meta"
awk -F'\t' '$3=="config-files"{print $1}' "$TMPDIR_WORK/all-packages" | sort -u > "$RC"

is_library_package() {
  local p="$1" section files
  section=$(dpkg-query -W -f='${Section}\n' "$p" 2>/dev/null) || return 1
  case "$section" in
    libs|devel|oldlibs) ;;
    *) return 1 ;;
  esac
  files=$(dpkg -L "$p" 2>/dev/null) || return 1
  if printf '%s\n' "$files" | grep -Eq '^/(usr/)?(bin|sbin)/'; then
    return 1
  fi
  printf '%s\n' "$files" | grep -Eq '^/(lib|usr/lib|usr/libexec|usr/local/lib)/.*\.so([.].*)?$'
}

if [ "$WITH_APPS" -eq 1 ]; then
  cp "$TMPDIR_WORK/installed" "$TMPDIR_WORK/filter"
  printf '   モード: アプリ含む\n' >&2
else
  : > "$TMPDIR_WORK/filter"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    if is_library_package "$p"; then
      printf '%s\n' "$p" >> "$TMPDIR_WORK/filter"
    fi
  done < "$TMPDIR_WORK/installed"
  printf '   モード: 共有ライブラリを含むパッケージのみ\n' >&2
fi
total=$(wc -l < "$TMPDIR_WORK/filter")
printf '   対象 %s 個（並列 %s）\n' "$total" "$JOBS" >&2

cat > "$TMPDIR_WORK/prefilt.sh" <<'EOF'
#!/usr/bin/env bash
export LC_ALL=C
p=${1:-}
[ -n "$p" ] || exit 1
out=$(apt-cache rdepends --installed "$p" 2>/dev/null) || exit 1
rd=$(printf '%s\n' "$out" | awk -v p="$p" 'NR>2 {line=$0; sub(/^[:| ]+/, "", line); if (line != "" && line != p) {print line; exit}}')
[ -z "$rd" ] && printf '%s\n' "$p"
exit 0
EOF
cat > "$TMPDIR_WORK/simpkg.sh" <<'EOF'
#!/usr/bin/env bash
export LC_ALL=C
. "$PKGUTIL"
p=${1:-}
if [ -z "$p" ]; then
  printf 'invalid\tERROR\t引数なし\n'
  exit 0
fi
target_key=$(pkg_one "$p") || { printf '%s\tERROR\tパッケージを一意に特定できません\n' "$p"; exit 0; }
simulate_purge "$p"
if [ "$SIM_RC" -ne 0 ]; then
  printf '%s\tERROR\tシミュレーション失敗（終了コード: %s）\n' "$p" "$SIM_RC"
  exit 0
fi
if [ -z "$SIM_REMOVED" ]; then
  printf '%s\tERROR\t削除計画を解析できません\n' "$p"
  exit 0
fi
target_removed=0
extra=""
while IFS= read -r r; do
  [ -n "$r" ] || continue
  rkey=$(pkg_one "$r") || { printf '%s\tERROR\t削除計画のパッケージを一意に特定できません: %s\n' "$p" "$r"; exit 0; }
  if [ "$rkey" = "$target_key" ]; then
    target_removed=1
  else
    extra="${extra:+$extra }$rkey"
  fi
done <<< "$SIM_REMOVED"
if [ "$target_removed" -ne 1 ]; then
  printf '%s\tERROR\t削除計画に対象自身が含まれていません\n' "$p"
elif printf '%s\n' "$SIM_OUT" | grep -qi 'ESSENTIAL'; then
  printf '%s\tCOLLATERAL\tessential削除対象として提示された\n' "$p"
elif [ -n "$extra" ]; then
  printf '%s\tCOLLATERAL\t%s\n' "$p" "$extra"
else
  printf '%s\tOK\n' "$p"
fi
exit 0
EOF
cat > "$TMPDIR_WORK/stalepkg.sh" <<'EOF'
#!/usr/bin/env bash
export LC_ALL=C
. "$PKGUTIL"
p=${1:-}
[ -n "$p" ] || exit 1
inst=$(dpkg-query -W -f='${Version}\n' "$p" 2>/dev/null) || exit 0
[ -n "$inst" ] || exit 0
if [ "$(printf '%s\n' "$inst" | wc -l)" -ne 1 ]; then
  printf '%s\t複数\t複数アーキテクチャの版があるため手動確認\n' "$p"
  exit 0
fi
mad=$(apt-cache madison "$p" 2>/dev/null) || exit 1
if [ -z "$mad" ]; then
  printf '%s\t%s\tカレントのリポジトリにパッケージ自体が存在しない\n' "$p" "$inst"
elif ! printf '%s\n' "$mad" | awk -F'|' '{gsub(/ /,"",$2); print $2}' | grep -qxF "$inst"; then
  printf '%s\t%s\tインストール版がどのリポジトリにも存在しない。PPAや手動導入も確認\n' "$p" "$inst"
fi
exit 0
EOF
cat > "$TMPDIR_WORK/extscan.sh" <<'EOF'
#!/usr/bin/env bash
export LC_ALL=C
. "$PKGUTIL"
c=${1:-}
[ -n "$c" ] || exit 1
records=$(dependency_records "$c") || exit 1
[ -n "$records" ] || exit 0
printf '%s\n' "$records" | grep -Fxf "$TOKENS" | while IFS= read -r rec; do
  [ -n "$rec" ] && printf '%s\t%s\n' "$rec" "$c"
done
exit 0
EOF
chmod +x "$TMPDIR_WORK"/*.sh

: > "$TMPDIR_WORK/cand-raw"
if ! xargs -r -a "$TMPDIR_WORK/filter" -P "$JOBS" -n1 "$TMPDIR_WORK/prefilt.sh" >> "$TMPDIR_WORK/cand-raw"; then
  printf '逆引き予備フィルタに失敗しました\n' >&2
  exit 1
fi
sort -u "$TMPDIR_WORK/cand-raw" > "$CAND"

: > "$MANUAL_EXCLUDED"
: > "$STALE"
comm -12 "$CAND" "$TMPDIR_WORK/manual" > "$MANUAL_EXCLUDED"
comm -23 "$CAND" "$TMPDIR_WORK/manual" > "$TMPDIR_WORK/pipeline-cand"
N_MANUAL_EXCLUDED=$(wc -l < "$MANUAL_EXCLUDED")
if [ "$WITH_APPS" -eq 1 ] && [ "$N_MANUAL_EXCLUDED" -gt 0 ]; then
  if ! xargs -r -a "$MANUAL_EXCLUDED" -P "$JOBS" -n1 "$TMPDIR_WORK/stalepkg.sh" > "$TMPDIR_WORK/stale-raw"; then
    printf 'manualパッケージの版調査に失敗しました\n' >&2
    exit 1
  fi
  sort -u "$TMPDIR_WORK/stale-raw" > "$STALE"
fi
printf '   manualパッケージ %s 個を除外\n' "$N_MANUAL_EXCLUDED" >&2

PROTECT_RE='^(linux-|grub|efibootmgr|initramfs-tools|plymouth|firmware-|linux-firmware$|language-pack|locales$|tzdata$|console-setup|keyboard-configuration|fonts-|ibus-|fcitx|task-|ubuntu-|snapd$|sudo$|systemd|systemd-|udev$|apt$|apt-utils|dpkg$|dpkg-dev$|netplan|ifupdown|wpasupplicant|network-manager|networkd-dispatcher|resolvconf|modemmanager|dbus|dbus-|cron|crontab|anacron|rsyslog|apache2|nginx|openssh-server)'
PLUGIN_RE='/security/|/modules/|/plugins/|/dri/|/loaders/|/gio/modules|/gstreamer-|/sane/|/vulkan/|/pkcs11/|/cups/|/dlopen/|libnss_|/usr/share/(perl5|ruby|python3?|php|nodejs)/|/usr/lib/.*/(gconv|locale)/'
APACHE_SO=""
if [ -d /etc/apache2/mods-enabled ]; then
  APACHE_SO=$(grep -ho '/[^ ]*\.so' /etc/apache2/mods-enabled/*.load 2>/dev/null | xargs -r -n1 basename | sort -u)
fi

: > "$SUSPECT"
: > "$TMPDIR_WORK/to-sim"
total=$(wc -l < "$TMPDIR_WORK/pipeline-cand")
i=0
while IFS= read -r p; do
  [ -n "$p" ] || continue
  i=$((i+1))
  [ $((i % 200)) -eq 0 ] && printf '   ... %s/%s\n' "$i" "$total" >&2
  reason=""
  name=${p%%:*}
  meta=$(awk -F'\t' -v p="$p" '$1==p{print $3"\t"$4; exit}' "$TMPDIR_WORK/installed-meta")
  if [ -z "$meta" ]; then
    reason="インストール済みメタデータを取得できません"
  else
    prio=${meta%%$'\t'*}
    essential=${meta#*$'\t'}
    case "$prio" in
      required) reason="Priority: required" ;;
      important) reason="Priority: important（手動確認が必要）" ;;
    esac
    [ "$essential" = "yes" ] && reason="Essential: yes"
  fi
  [ -z "$reason" ] && printf '%s\n' "$name" | grep -qE "$PROTECT_RE" && reason="保護カテゴリ（boot/メタ/ネットワーク/サービス等）"
  [ -z "$reason" ] && case "$name" in
    *-dev) reason="開発パッケージ（手動確認が必要）" ;;
    *-dbg|*dbgsym) reason="デバッグシンボル（手動確認が必要）" ;;
    *-plugin*|*-l10n-*) reason="プラグイン/言語パック（手動確認が必要）" ;;
  esac
  if [ -z "$reason" ]; then
    if ! files=$(dpkg -L "$p" 2>/dev/null); then
      reason="ファイル一覧を取得できません"
    else
      if printf '%s\n' "$files" | grep -qE 'libnss_[a-z0-9]+\.so'; then
        for m in $(printf '%s\n' "$files" | sed -n 's|.*/libnss_\([a-z0-9]*\)\.so.*|\1|p' | sort -u); do
          if grep -q "$m" /etc/nsswitch.conf 2>/dev/null; then
            reason="NSSモジュール $m が /etc/nsswitch.conf で使用中"
            break
          fi
        done
        [ -z "$reason" ] && reason="NSSモジュール（手動確認が必要）"
      fi
      if [ -z "$reason" ] && [ -n "$APACHE_SO" ]; then
        for so in $APACHE_SO; do
          if printf '%s\n' "$files" | grep -qF "/$so"; then
            reason="apache2のmods-enabledで読み込まれているモジュールを含む"
            break
          fi
        done
      fi
      [ -z "$reason" ] && printf '%s\n' "$files" | grep -qE "$PLUGIN_RE" && reason="プラグイン/モジュール/言語ランタイム用ディレクトリを含む"
      [ -z "$reason" ] && printf '%s\n' "$files" | grep -qE '/usr/share/dbus-1/|/etc/dbus-1/system\.d/' && reason="D-Busサービスを含む"
      if [ -z "$reason" ]; then
        unit=$(printf '%s\n' "$files" | sed -n -E 's#.*/systemd/(system|user)/([^/]+\.(service|socket|timer|path|target))$#\2#p' | awk 'NR==1{print;exit}')
        [ -z "$unit" ] || reason="systemdユニット $unit を含む"
      fi
      [ -z "$reason" ] && printf '%s\n' "$files" | grep -qE '/etc/crontab|/etc/anacrontab|/etc/cron[.-]|/etc/init\.d/|/var/spool/cron' && reason="cron/initスクリプトを含む"
      [ -z "$reason" ] && printf '%s\n' "$files" | grep -qE '/lib/udev/|/etc/udev/' && reason="udevルールを含む"
    fi
  fi
  if [ -n "$reason" ]; then
    printf '%s\t%s\n' "$p" "$reason" >> "$SUSPECT"
  else
    printf '%s\n' "$p" >> "$TMPDIR_WORK/to-sim"
  fi
done < "$TMPDIR_WORK/pipeline-cand"

printf '== 個々のpurgeをシミュレート\n' >&2
: > "$TMPDIR_WORK/sim-result"
if ! xargs -r -a "$TMPDIR_WORK/to-sim" -P "$JOBS" -n1 "$TMPDIR_WORK/simpkg.sh" >> "$TMPDIR_WORK/sim-result"; then
  printf '個々のpurgeシミュレーションに失敗しました\n' >&2
  exit 1
fi
awk -F'\t' 'NF<2 || $1=="" || ($2!="OK" && $2!="COLLATERAL" && $2!="ERROR") || (($2=="COLLATERAL" || $2=="ERROR") && NF<3){bad=1} END{exit bad?1:0}' "$TMPDIR_WORK/sim-result" || {
  printf 'シミュレーション結果の形式が不正です\n' >&2
  exit 1
}
awk -F'\t' '$2=="OK"{print $1}' "$TMPDIR_WORK/sim-result" | sort -u > "$TMPDIR_WORK/clean"
awk -F'\t' '$2=="COLLATERAL"{printf "%s\t%s\n",$1,$3}' "$TMPDIR_WORK/sim-result" | sort -u > "$COLLATERAL"
awk -F'\t' '$2=="ERROR"{printf "%s\t%s\n",$1,$3}' "$TMPDIR_WORK/sim-result" | sort -u > "$ERRORS"
: > "$CANDIDATE_LIBS"
: > "$CANDIDATE_OTHERS"
while IFS= read -r p; do
  [ -n "$p" ] || { printf '空のパッケージ名が生成されました\n' >&2; exit 1; }
  if is_library_package "$p"; then
    printf '%s\n' "$p" >> "$CANDIDATE_LIBS"
  else
    printf '%s\n' "$p" >> "$CANDIDATE_OTHERS"
  fi
done < "$TMPDIR_WORK/clean"

BATCH_WARN=""
if [ -s "$TMPDIR_WORK/clean" ]; then
  mapfile -t batch_pkgs < "$TMPDIR_WORK/clean"
  batch_out=$(apt-get -s purge "${batch_pkgs[@]}" 2>&1)
  batch_rc=$?
  if [ "$batch_rc" -ne 0 ]; then
    BATCH_WARN="一括purgeシミュレーションに失敗しました（終了コード: $batch_rc）"
  else
    : > "$TMPDIR_WORK/batch-rem"
    while IFS= read -r r; do
      [ -n "$r" ] || continue
      if ! rkey=$(pkg_one "$r"); then
        BATCH_WARN="一括削除計画のパッケージを一意に特定できません: $r"
        break
      fi
      printf '%s\n' "$rkey" >> "$TMPDIR_WORK/batch-rem"
    done < <(printf '%s\n' "$batch_out" | awk '$1=="Purg" || $1=="Remv"{print $2}' | sort -u)
    if [ -z "$BATCH_WARN" ]; then
      sort -u "$TMPDIR_WORK/batch-rem" -o "$TMPDIR_WORK/batch-rem"
      extra=$(comm -23 "$TMPDIR_WORK/batch-rem" "$TMPDIR_WORK/clean")
      missing=$(comm -13 "$TMPDIR_WORK/batch-rem" "$TMPDIR_WORK/clean")
      [ -z "$extra" ] || BATCH_WARN="一括指定で個々の検証にない追加削除があります: $(printf '%s ' $extra)"
      [ -z "$missing" ] || BATCH_WARN="${BATCH_WARN:+$BATCH_WARN }一括指定で予定どおり削除されないパッケージがあります: $(printf '%s ' $missing)"
    fi
  fi
fi

EXTRA_CHECKS=(
  "libgtk2:libgtk2.0-0t64 libgtk2.0-0|libgtk-x11-2.0.so.0 libgdk-x11-2.0.so.0"
)
EXTRA_SUMMARY=""
if [ "${#EXTRA_CHECKS[@]}" -gt 0 ]; then
  printf '== 特定ライブラリの使用状況チェック\n' >&2
  : > "$TMPDIR_WORK/targetmap"
  : > "$TMPDIR_WORK/patterns"
  for spec in "${EXTRA_CHECKS[@]}"; do
    label=${spec%%:*}
    rest=${spec#*:}
    pkgs=${rest%%|*}
    sonames=${rest#*|}
    for t in $pkgs; do
      for raw in "$t" "${t%%:*}"; do
        printf 'R:%s\t%s\t%s\n' "$raw" "$t" "$label" >> "$TMPDIR_WORK/targetmap"
        printf 'R:%s\n' "$raw" >> "$TMPDIR_WORK/patterns"
      done
      if keys=$(pkg_keys "$t" 2>/dev/null); then
        while IFS= read -r key; do
          [ -n "$key" ] || continue
          printf 'K:%s\t%s\t%s\n' "$key" "$t" "$label" >> "$TMPDIR_WORK/targetmap"
          printf 'K:%s\n' "$key" >> "$TMPDIR_WORK/patterns"
        done <<< "$keys"
      fi
      provides=$(package_provides "$t")
      while IFS= read -r pv; do
        [ -n "$pv" ] || continue
        printf 'R:%s\t%s\t%s\n' "$pv" "$t" "$label" >> "$TMPDIR_WORK/targetmap"
        printf 'R:%s\n' "$pv" >> "$TMPDIR_WORK/patterns"
        if keys=$(pkg_keys "$pv" 2>/dev/null); then
          while IFS= read -r key; do
            [ -n "$key" ] || continue
            printf 'K:%s\t%s\t%s\n' "$key" "$t" "$label" >> "$TMPDIR_WORK/targetmap"
            printf 'K:%s\n' "$key" >> "$TMPDIR_WORK/patterns"
          done <<< "$keys"
        fi
      done <<< "$provides"
    done
  done
  sort -u "$TMPDIR_WORK/targetmap" -o "$TMPDIR_WORK/targetmap"
  sort -u "$TMPDIR_WORK/patterns" -o "$TMPDIR_WORK/patterns"
  export TOKENS="$TMPDIR_WORK/patterns"
  : > "$TMPDIR_WORK/exthits"
  if ! xargs -r -a "$TMPDIR_WORK/installed" -P "$JOBS" -n1 "$TMPDIR_WORK/extscan.sh" >> "$TMPDIR_WORK/exthits"; then
    printf '宣言依存の全件スキャンに失敗しました\n' >&2
    exit 1
  fi
  sort -u "$TMPDIR_WORK/exthits" -o "$TMPDIR_WORK/exthits"
  for spec in "${EXTRA_CHECKS[@]}"; do
    label=${spec%%:*}
    rest=${spec#*:}
    pkgs=${rest%%|*}
    sonames=${rest#*|}
    OUT40="$OUTDIR/40-$label.txt"
    : > "$TMPDIR_WORK/target-files"
    for t in $pkgs; do
      dpkg -L "$t" >> "$TMPDIR_WORK/target-files" 2>/dev/null || true
    done
    sed '/^$/d' "$TMPDIR_WORK/target-files" | sort -u > "$TMPDIR_WORK/target-files.sorted"
    mv "$TMPDIR_WORK/target-files.sorted" "$TMPDIR_WORK/target-files"
    : > "$TMPDIR_WORK/so-hits"
    : > "$TMPDIR_WORK/so-output-raw"
    so_incomplete=0
    if [ -n "$sonames" ] && [ "$sonames" != "$rest" ]; then
      read -r -a so_list <<< "$sonames"
      if [ "${#so_list[@]}" -gt 0 ]; then
        printf '%s\n' "${so_list[@]}" > "$TMPDIR_WORK/so.pat"
        scan_dirs=()
        for d in /usr/bin /usr/sbin /usr/libexec /usr/lib /usr/local/bin /usr/local/lib /opt; do
          [ -d "$d" ] && scan_dirs+=("$d")
        done
        for d in "${scan_dirs[@]}"; do
          so_output=$(grep -rlFf "$TMPDIR_WORK/so.pat" "$d" 2>/dev/null)
          so_rc=$?
          printf '%s\n' "$so_output" | sed '/^$/d' >> "$TMPDIR_WORK/so-output-raw"
          [ "$so_rc" -le 1 ] || so_incomplete=1
        done
        if [ -s "$TMPDIR_WORK/target-files" ]; then
          grep -vxFf "$TMPDIR_WORK/target-files" "$TMPDIR_WORK/so-output-raw" | sort -u > "$TMPDIR_WORK/so-hits"
        else
          sort -u "$TMPDIR_WORK/so-output-raw" > "$TMPDIR_WORK/so-hits"
        fi
      fi
    fi
    {
      printf '# [%s] 使用状況チェック (%s)\n' "$label" "$(date -Iseconds)"
      printf '# 判定基準:\n'
      printf '#   1) dpkg宣言依存の全件スキャン\n'
      printf '#   2) SONAME文字列を含むファイルの走査\n'
      printf '# 注意: dlopenだけ行う実行時ロードは検出できないことがあります\n'
      if [ "$so_incomplete" -eq 1 ]; then
        printf '# 警告: 一部ディレクトリを読み取れないため、SONAME走査は不完全です\n'
      fi
      : > "$TMPDIR_WORK/dep-all"
      any_installed=0
      for t in $pkgs; do
        printf '\n== %s\n' "$t"
        st=$(dpkg-query -W -f='${db:Status-Status}\t${Version}\t${Architecture}\n' "$t" 2>/dev/null | awk -F'\t' '$1=="installed"{print;exit}')
        if [ -n "$st" ]; then
          printf '  インストール済み: %s\n' "$st"
          any_installed=1
        elif dpkg-query -W -f='${db:Status-Status}\n' "$t" 2>/dev/null | grep -q '^config-files'; then
          printf '  設定ファイルのみ残存\n'
        else
          printf '  インストールされていません\n'
        fi
        tokpat="$TMPDIR_WORK/tok.$label.$t"
        awk -F'\t' -v t="$t" '$2==t{print $1}' "$TMPDIR_WORK/targetmap" > "$tokpat"
        : > "$TMPDIR_WORK/dep.raw"
        while IFS= read -r tok; do
          [ -n "$tok" ] || continue
          awk -F'\t' -v tok="$tok" '$1==tok{print $2"\t"$1}' "$TMPDIR_WORK/exthits" >> "$TMPDIR_WORK/dep.raw"
        done < "$tokpat"
        sort -u "$TMPDIR_WORK/dep.raw" -o "$TMPDIR_WORK/dep.raw"
        nd=$(cut -f1 "$TMPDIR_WORK/dep.raw" | sort -u | wc -l)
        printf '  dpkg宣言上の直接の依存者: %s 個\n' "$nd"
        while IFS=$'\t' read -r c rec; do
          [ -n "$c" ] || continue
          printf '  %s  (経由: %s)\n' "$c" "${rec#?:}"
        done < "$TMPDIR_WORK/dep.raw"
        cut -f1 "$TMPDIR_WORK/dep.raw" >> "$TMPDIR_WORK/dep-all"
      done
      total_dep=$(sort -u "$TMPDIR_WORK/dep-all" | wc -l)
      total_bin=0
      printf '\n== SONAME文字列を含むファイル\n'
      if [ -s "$TMPDIR_WORK/so-hits" ]; then
        : > "$TMPDIR_WORK/so-owners"
        while IFS= read -r f; do
          [ -n "$f" ] || continue
          own=$(dpkg-query -S "$f" 2>/dev/null | awk -F': ' 'NR==1{print $1}')
          printf '%s\t%s\n' "${own:-dpkg外（手動・サードパーティ導入）}" "$f" >> "$TMPDIR_WORK/so-owners"
        done < "$TMPDIR_WORK/so-hits"
        total_bin=$(cut -f1 "$TMPDIR_WORK/so-owners" | sort -u | wc -l)
        printf '  -- 内訳 --\n'
        sort "$TMPDIR_WORK/so-owners" | awk -F'\t' '{printf "  %s: %s\n",$1,$2}'
      else
        printf '  なし\n'
      fi
      printf '\n== まとめ\n'
      if [ "$any_installed" -eq 1 ]; then
        installed_text="あり"
      else
        installed_text="なし"
      fi
      printf '  インストール対象: %s / 宣言依存: %s 個 / リンク文字列の所有パッケージ: %s 個\n' "$installed_text" "$total_dep" "$total_bin"
      if [ "$any_installed" -eq 0 ]; then
        if [ "$so_incomplete" -eq 1 ]; then
          printf '  SONAME走査が不完全なため、対象パッケージが未インストールでも使用の有無を断定できません\n'
        elif [ "$total_bin" -gt 0 ] || [ "$total_dep" -gt 0 ]; then
          printf '  対象パッケージは未インストールですが、依存やリンク文字列の痕跡があります。手動確認が必要です\n'
        else
          printf '  対象パッケージは未インストールで、検出された痕跡もありません\n'
        fi
      elif [ "$so_incomplete" -eq 1 ]; then
        printf '  SONAME走査が不完全なため、使用の有無を断定できません。手動確認してください\n'
      elif [ "$total_dep" -eq 0 ] && [ "$total_bin" -eq 0 ]; then
        printf '  依存関係とSONAME文字列からは使用を検出できませんでした\n'
        printf '  dlopen等は検出できないため、削除前に実行時利用を目視確認してください\n'
      else
        printf '  使用中のものが残っている可能性があるため、上記リストを確認してください\n'
      fi
    } > "$OUT40"
    EXTRA_SUMMARY="$EXTRA_SUMMARY
  [$label] -> 40-$label.txt"
  done
fi

size_of() {
  tr '\n' '\0' < "$1" | xargs -0 -r dpkg-query -W -f='${Installed-Size}\n' 2>/dev/null | awk '{s+=$1} END{printf "%.0f",s/1024}'
}
SIZE_LIBS=$(size_of "$CANDIDATE_LIBS")
SIZE_OTHERS=$(size_of "$CANDIDATE_OTHERS")
os_release=$(. /etc/os-release && printf '%s\t%s' "${VERSION_CODENAME:-}" "${PRETTY_NAME:-}")
CODENAME=${os_release%%$'\t'*}
PRETTY_NAME=${os_release#*$'\t'}
index_out=$(apt-get indextargets --format '$(SITE) $(RELEASE)' 2>/dev/null)
index_rc=$?
if [ "$index_rc" -eq 0 ] && [ -n "$CODENAME" ]; then
  STALE_SOURCES=$(printf '%s\n' "$index_out" | awk -v c="$CODENAME" '$2==c || index($2,c"-")==1 || $2=="stable" || $2=="testing" || $2=="unstable"{next} {print}' | sort -u)
elif [ "$index_rc" -ne 0 ]; then
  STALE_SOURCES="apt-get indextargetsに失敗しました"
else
  STALE_SOURCES="現リリースのcodenameを取得できません"
fi
cdrom_sources=$(grep -Rhn 'cdrom:' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null | sort -u)
STALE_SOURCES=$(printf '%s\n%s\n' "$STALE_SOURCES" "$cdrom_sources" | sed '/^$/d' | sort -u)

{
  printf 'cleanup-scan結果 (%s) / %s\n' "$(date -Iseconds)" "$PRETTY_NAME"
  if [ "$WITH_APPS" -eq 1 ]; then
    printf 'モード: アプリ含む\n'
  else
    printf 'モード: 共有ライブラリを含むパッケージのみ\n'
  fi
  printf '\n'
  printf 'インストール済み            : %s\n' "$(wc -l < "$TMPDIR_WORK/installed")"
  printf '候補(予備フィルタ通過)      : %s\n' "$(wc -l < "$CAND")"
  printf '依存関係上の候補ライブラリ  : %s 個 / 約 %s MB  -> %s\n' "$(wc -l < "$CANDIDATE_LIBS")" "$SIZE_LIBS" "$(basename "$CANDIDATE_LIBS")"
  if [ "$WITH_APPS" -eq 1 ]; then
    printf '依存関係上の候補その他      : %s 個 / 約 %s MB  -> %s\n' "$(wc -l < "$CANDIDATE_OTHERS")" "$SIZE_OTHERS" "$(basename "$CANDIDATE_OTHERS")"
    printf 'manualにより除外          : %s 個 -> %s\n' "$N_MANUAL_EXCLUDED" "$(basename "$MANUAL_EXCLUDED")"
    printf 'manualの版残骸候補        : %s 個 -> %s\n' "$(wc -l < "$STALE")" "$(basename "$STALE")"
  fi
  printf '巻き添え発生              : %s 個 -> %s\n' "$(wc -l < "$COLLATERAL")" "$(basename "$COLLATERAL")"
  printf 'シミュレーション失敗      : %s 個 -> %s\n' "$(wc -l < "$ERRORS")" "$(basename "$ERRORS")"
  printf '手動確認(保護/実行時利用) : %s 個 -> %s\n' "$(wc -l < "$SUSPECT")" "$(basename "$SUSPECT")"
  printf '設定ファイル残骸(rc)      : %s 個 -> %s\n' "$(wc -l < "$RC")" "$(basename "$RC")"
  if [ -n "$EXTRA_SUMMARY" ]; then
    printf '使用状況チェック          :%s\n' "$EXTRA_SUMMARY"
  fi
  printf '\n'
  printf '注意: 候補リストは依存関係のシミュレーション結果です。実行時ロードを完全には検出できないため、削除前に必ず目視確認してください。\n'
  [ -z "$BATCH_WARN" ] || printf '警告: %s\n' "$BATCH_WARN"
  if [ -n "$STALE_SOURCES" ]; then
    printf '\n警告: 現リリース(%s)以外を指すaptソースまたはインデックスがあります。アップグレード前に確認を推奨:\n' "${CODENAME:-不明}"
    printf '  %s\n' "$STALE_SOURCES"
  fi
  printf '\n適用するにはREADME.mdの手順に従ってください。\n'
} > "$SUMMARY"
cat "$SUMMARY" >&2
printf '出力先: %s\n' "$OUTDIR" >&2
