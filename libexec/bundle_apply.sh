#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C

die(){ echo "ERROR: $*" >&2; exit 1; }
refuse(){ echo "REFUSE: $*" >&2; exit 20; }
[[ $EUID -eq 0 ]] || die "run with sudo"
[[ $# -ge 1 ]] || die "usage: apply.sh BUNDLE_DIR [--yes]"
BUNDLE="$(python3 - "$1" <<'PY'
import os,sys; print(os.path.abspath(sys.argv[1]))
PY
)"; shift
YES=0; [[ "${1:-}" == --yes ]] && YES=1

(cd "$BUNDLE"; sha256sum -c SHA256SUMS >/dev/null)
for f in manifest.json metadata/expected-installed.tsv repo/Packages.gz; do [[ -f "$BUNDLE/$f" ]] || die "missing $f"; done

readarray -t M < <(python3 - "$BUNDLE/manifest.json" <<'PY'
import json,sys
m=json.load(open(sys.argv[1],encoding='utf-8'))
for v in (
    m.get('release_id',''),
    m.get('bundle_type',''),
    m.get('target_point_release',m.get('ubuntu_point_release','')),
    m.get('kernel_track',''),
    m.get('kernel_generation',''),
    m.get('kernel_meta_package',''),
    m.get('kernel_meta_candidate_version',''),
    m.get('baseline_point_release',''),
    m.get('revision',''),
    m.get('from_state_id',''),
    m.get('from_packages_sha256',''),
    m.get('ubuntu_series',''),
    m.get('series',''),
): print(v)
PY
)
RID=${M[0]}; TYPE=${M[1]}; TARGET_POINT=${M[2]}; TRACK=${M[3]}; TARGET_GEN=${M[4]}; META=${M[5]}; CAND=${M[6]}; BASE_POINT=${M[7]}; TARGET_REV=${M[8]}; FROM_ID=${M[9]}; FROM_SHA=${M[10]}; UBUNTU_SERIES=${M[11]}; SERIES=${M[12]}
python3 - "$TARGET_POINT" "$UBUNTU_SERIES" <<'PYPOINT' || die "bundle has unsupported target_point_release: $TARGET_POINT"
import re,sys
point,base=sys.argv[1:]
if not re.fullmatch(re.escape(base)+r'(?:\.\d+)?',point): raise SystemExit(1)
PYPOINT
[[ "$TARGET_REV" =~ ^R[0-9]+$ ]] || die "bundle has invalid revision: $TARGET_REV"

OS_RELEASE_FILE="${HWE_MANAGER_OS_RELEASE:-/etc/os-release}"
LSB_RELEASE_FILE="${HWE_MANAGER_LSB_RELEASE:-/etc/lsb-release}"
ISSUE_FILE="${HWE_MANAGER_ISSUE:-/etc/issue}"
STATE_FILE="${HWE_MANAGER_STATE_FILE:-/var/lib/hwe-generation-manager/current-release.json}"
[[ -r "$OS_RELEASE_FILE" ]] || die "cannot identify target OS"
. "$OS_RELEASE_FILE"
[[ "${ID:-}" == ubuntu && "${VERSION_ID:-}" == "$UBUNTU_SERIES" ]] || refuse "bundle is only for Ubuntu $UBUNTU_SERIES ($SERIES); detected ${ID:-unknown} ${VERSION_ID:-unknown}"

detect_point_release(){
  local TMP; TMP="$(mktemp)"
  cat "$OS_RELEASE_FILE" >> "$TMP" 2>/dev/null || true
  cat "$LSB_RELEASE_FILE" >> "$TMP" 2>/dev/null || true
  head -n 2 "$ISSUE_FILE" >> "$TMP" 2>/dev/null || true
  command -v lsb_release >/dev/null 2>&1 && lsb_release -ds >> "$TMP" 2>/dev/null || true
  [[ -r "$STATE_FILE" ]] && cat "$STATE_FILE" >> "$TMP" || true
  python3 - "$TMP" "$UBUNTU_SERIES" <<'PYPOINTDETECT'
import re,sys
text=open(sys.argv[1],encoding='utf-8',errors='ignore').read(); base=sys.argv[2]
pat=re.compile(r'(?<!\d)'+re.escape(base)+r'(?:\.(\d+))?(?!\d)')
vals=[int(m.group(1) or 0) for m in pat.finditer(text)]
n=max(vals) if vals else 0
print(base if n==0 else f'{base}.{n}')
PYPOINTDETECT
  rm -f "$TMP"
}

point_index(){
  python3 - "$1" "$UBUNTU_SERIES" <<'PYPOINTINDEX'
import re,sys
point,base=sys.argv[1:]
m=re.fullmatch(re.escape(base)+r'(?:\.(\d+))?',point)
if not m: raise SystemExit(2)
print(int(m.group(1) or 0))
PYPOINTINDEX
}

detect_kernel_generation(){
  if [[ -n "${HWE_MANAGER_KERNEL_GENERATION:-}" ]]; then printf '%s\n' "$HWE_MANAGER_KERNEL_GENERATION"; return 0; fi
  local V=""
  local HWE_META="linux-generic-hwe-$UBUNTU_SERIES"
  if dpkg-query -W -f='${Version}\n' "$HWE_META" >/dev/null 2>&1; then
    V="$(dpkg-query -W -f='${Version}\n' "$HWE_META" 2>/dev/null || true)"
  elif dpkg-query -W -f='${Version}\n' linux-generic >/dev/null 2>&1; then
    V="$(dpkg-query -W -f='${Version}\n' linux-generic 2>/dev/null || true)"
  fi
  [[ -n "$V" ]] || V="$(uname -r)"
  sed -E 's/^([0-9]+\.[0-9]+)\..*/\1/' <<<"$V"
}

generation_gt(){
  python3 - "$1" "$2" <<'PY'
import sys
def p(s): return tuple(int(x) for x in s.split('.')[:2])
raise SystemExit(0 if p(sys.argv[1]) > p(sys.argv[2]) else 1)
PY
}

detect_current_revision(){
  local POINT="$1"
  python3 - "$POINT" "$STATE_FILE" <<'PY'
import json,re,sys,os
point,state=sys.argv[1:]
if os.path.isfile(state):
    try:
        m=json.load(open(state,encoding='utf-8'))
        if m.get('target_point_release') == point:
            r=m.get('revision') or ''
            if not r:
                mm=re.search(r'-R(\d+)$',m.get('release_id',''))
                r=('R'+mm.group(1)) if mm else ''
            mm=re.fullmatch(r'R(\d+)',r)
            if mm:
                print(int(mm.group(1))); raise SystemExit
    except Exception:
        pass
# Every official point-release baseline starts at R01.  Additional R02/R03...
# are manager-created maintenance revisions inside that point release.
print(1)
PY
}

TARGET_REV_NUM="$(python3 - "$TARGET_REV" <<'PY'
import re,sys
m=re.fullmatch(r'R(\d+)',sys.argv[1]);
if not m: raise SystemExit(2)
print(int(m.group(1)))
PY
)"
CURRENT_POINT="$(detect_point_release)"
CURRENT_INDEX="$(point_index "$CURRENT_POINT")"
TARGET_INDEX="$(point_index "$TARGET_POINT")"
CURRENT_REV_NUM="$(detect_current_revision "$CURRENT_POINT")"
CURRENT_GEN="$(detect_kernel_generation)"

if [[ "$TYPE" == "TRANSITION" ]]; then
  [[ -n "$FROM_SHA" ]] || die "transition bundle is missing from_packages_sha256"
  TS="$(mktemp)"
  dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' | sort > "$TS"
  NOW_SHA="$(sha256sum "$TS" | awk '{print $1}')"
  rm -f "$TS"
  [[ "$NOW_SHA" == "$FROM_SHA" ]] || refuse "STATE_TRANSITION expects $FROM_ID ($FROM_SHA), but current package-state SHA256 is $NOW_SHA"
fi

echo "Bundle compatibility check"
echo "  Current Ubuntu point release : $CURRENT_POINT"
echo "  Current managed revision     : R$(printf '%02d' "$CURRENT_REV_NUM")"
echo "  Current kernel generation    : $CURRENT_GEN"
echo "  Target Ubuntu point release  : $TARGET_POINT"
echo "  Target revision              : $TARGET_REV"
echo "  Target kernel generation     : $TARGET_GEN"
echo "  Bundle                        : $RID ($TYPE)"

# Ordering checks happen before the NO ACTION shortcut.  This catches machines
# such as "24.04.3" whose HWE stack has already advanced to 7.0.
if (( CURRENT_INDEX > TARGET_INDEX )); then
  refuse "installed OS ($CURRENT_POINT) is newer than bundle target ($TARGET_POINT); older ZIPs are not applicable"
fi
if generation_gt "$CURRENT_GEN" "$TARGET_GEN"; then
  refuse "installed kernel generation $CURRENT_GEN is newer than target $TARGET_GEN; automatic kernel downgrade is disabled"
fi
if (( CURRENT_INDEX == TARGET_INDEX && CURRENT_REV_NUM > TARGET_REV_NUM )); then
  refuse "installed revision R$(printf '%02d' "$CURRENT_REV_NUM") is newer than bundle revision $TARGET_REV"
fi

# Compare only the cumulative delta carried by this ZIP.  Full-OS package data
# is not stored. Equal packages are skipped; missing/older packages are needed;
# newer packages make the deterministic target unsafe and are refused.
TMP_COMPARE="$(mktemp -d)"; trap 'rm -rf "$TMP_COMPARE"' EXIT
NEEDED="$TMP_COMPARE/needed.tsv"; AHEAD="$TMP_COMPARE/ahead.tsv"; : > "$NEEDED"; : > "$AHEAD"
while IFS=$'\t' read -r pkg target_ver arch; do
  [[ -n "$pkg" ]] || continue
  cur="$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || true)"
  if [[ -z "$cur" ]]; then
    printf '%s\t%s\t%s\tMISSING\n' "$pkg" "$target_ver" "$arch" >> "$NEEDED"
  elif dpkg --compare-versions "$cur" lt "$target_ver"; then
    printf '%s\t%s\t%s\t%s\n' "$pkg" "$target_ver" "$arch" "$cur" >> "$NEEDED"
  elif dpkg --compare-versions "$cur" gt "$target_ver"; then
    printf '%s\t%s\t%s\n' "$pkg" "$cur" "$target_ver" >> "$AHEAD"
  fi
done < "$BUNDLE/metadata/expected-installed.tsv"

if [[ -s "$AHEAD" ]]; then
  echo "Packages newer than this managed target were found:" >&2
  awk -F '\t' 'NR<=20 {printf "  %s  installed=%s  target=%s\n",$1,$2,$3}' "$AHEAD" >&2
  [[ "$(wc -l < "$AHEAD")" -le 20 ]] || echo "  ..." >&2
  refuse "package downgrade/mixed-state would be required; choose a newer Revision ZIP"
fi

NEEDED_COUNT="$(wc -l < "$NEEDED" | tr -d ' ')"
if (( CURRENT_INDEX == TARGET_INDEX && CURRENT_REV_NUM == TARGET_REV_NUM && NEEDED_COUNT == 0 )); then
  echo "NO ACTION REQUIRED: this system already satisfies $TARGET_POINT $TARGET_REV."
  exit 0
fi

if [[ "$TYPE" == "BASELINE_ANCHOR" ]]; then
  if (( CURRENT_INDEX == TARGET_INDEX )); then
    echo "NO ACTION REQUIRED: Ubuntu $UBUNTU_SERIES GA is already the baseline OS."
    exit 0
  fi
  refuse "baseline anchor contains no OS payload; install Ubuntu $UBUNTU_SERIES GA ISO to establish the baseline"
fi

if (( NEEDED_COUNT == 0 )); then
  echo "NO PACKAGE ACTION REQUIRED: all delta packages for $TARGET_POINT $TARGET_REV are already installed."
  echo "The system label/revision marker may be older, but no package downgrade or reinstall is needed."
  exit 0
fi

TMP="$TMP_COMPARE/apt"; mkdir -p "$TMP/lists/partial" "$TMP/sourceparts" "$TMP/preferencesparts"; : > "$TMP/preferences"
printf 'deb [trusted=yes] file:%s/repo ./\n' "$BUNDLE" > "$TMP/local.list"
AO=(-o "Dir::State::lists=$TMP/lists" -o "Dir::Etc::sourcelist=$TMP/local.list" -o "Dir::Etc::sourceparts=$TMP/sourceparts" -o "Dir::Etc::preferences=$TMP/preferences" -o "Dir::Etc::preferencesparts=$TMP/preferencesparts" -o APT::Sandbox::User=root -o Acquire::CompressionTypes::Order::=gz)
apt-get "${AO[@]}" update >/dev/null

SPECS=()
while IFS=$'\t' read -r pkg ver arch current; do
  [[ -n "$pkg" ]] || continue
  if [[ "$arch" == "all" || -z "$arch" ]]; then SPECS+=("$pkg=$ver"); else SPECS+=("$pkg:$arch=$ver"); fi
done < "$NEEDED"
((${#SPECS[@]})) || die "internal error: needed package list is empty"

apt-get "${AO[@]}" --simulate --ignore-hold --allow-change-held-packages --no-remove install "${SPECS[@]}" | tee "$TMP_COMPARE/install-plan.txt"
if grep -q '^Remv ' "$TMP_COMPARE/install-plan.txt"; then refuse "simulation contains package removals; this manager never removes packages automatically"; fi

echo
echo "Decision: APPLY $CURRENT_POINT R$(printf '%02d' "$CURRENT_REV_NUM") -> $TARGET_POINT $TARGET_REV"
echo "Packages required now: $NEEDED_COUNT / $(wc -l < "$BUNDLE/metadata/expected-installed.tsv" | tr -d ' ') stored cumulative-delta packages"
echo "The ZIP is independent of intermediate ZIPs: any earlier point release in Ubuntu $UBUNTU_SERIES can jump directly to this target."
if (( ! YES )); then
  echo "SIMULATION ONLY: no packages were changed. Re-run with --yes after review."
  exit 0
fi

shopt -s nullglob; DEBS=("$BUNDLE"/repo/*.deb); shopt -u nullglob
((${#DEBS[@]})) || die "bundle repository contains no .deb files"
cp "${DEBS[@]}" /var/cache/apt/archives/
apt-get "${AO[@]}" -y --no-download --ignore-hold --allow-change-held-packages --no-remove install "${SPECS[@]}"

# Verify the packages that this invocation actually needed.
dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' | sort > "$TMP_COMPARE/after.tsv"
python3 - "$NEEDED" "$TMP_COMPARE/after.tsv" <<'PY'
import sys
need={}; cur={}
for line in open(sys.argv[1],encoding='utf-8'):
    if line.strip():
        p,v,a,_=line.rstrip('\n').split('\t'); need[(p,a)]=v
for line in open(sys.argv[2],encoding='utf-8'):
    if line.strip():
        p,v,a=line.rstrip('\n').split('\t'); cur[(p,a)]=v
bad=[]
for k,v in need.items():
    c=cur.get(k)
    if c is None:
        same=[vv for (pp,aa),vv in cur.items() if pp==k[0]]
        c=same[0] if same else None
    if c != v: bad.append((k,v,c))
if bad:
    for (p,a),e,c in bad[:50]: print(f'MISMATCH {p}:{a} expected={e} current={c}',file=sys.stderr)
    raise SystemExit(1)
PY

holds=(); for p in "linux-generic-hwe-$UBUNTU_SERIES" "linux-image-generic-hwe-$UBUNTU_SERIES" "linux-headers-generic-hwe-$UBUNTU_SERIES"; do dpkg-query -W "$p" >/dev/null 2>&1 && holds+=("$p"); done
((${#holds[@]})) && apt-mark hold "${holds[@]}" >/dev/null
mkdir -p "$(dirname "$STATE_FILE")"
python3 - "$STATE_FILE" "$RID" "$TARGET_POINT" "$TARGET_REV" "$TRACK" "$TARGET_GEN" "$CAND" "$TYPE" "$CURRENT_POINT" "$UBUNTU_SERIES" "$SERIES" <<'PY'
import datetime,json,sys
out,rid,target,revision,track,gen,cand,btype,previous,ubuntu_series,series=sys.argv[1:]
m={'release_id':rid,'ubuntu_series':ubuntu_series,'series':series,'target_point_release':target,'revision':revision,'previous_point_release':previous,'bundle_type':btype,'kernel_track':track,'kernel_generation':gen,'kernel_meta_candidate_version':cand,'status':'APPLIED_PENDING_REBOOT_AND_VALIDATION','applied_utc':datetime.datetime.now(datetime.timezone.utc).isoformat()}
with open(out,'w',encoding='utf-8') as f: json.dump(m,f,indent=2); f.write('\n')
PY

echo "Applied $RID ($CURRENT_POINT -> $TARGET_POINT $TARGET_REV). Reboot, verify uname -r, then run acceptance tests."
