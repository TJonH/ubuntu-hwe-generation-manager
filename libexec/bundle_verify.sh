#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C
die(){ echo "ERROR: $*" >&2; exit 1; }
[[ $# -ge 1 ]] || die "usage: verify.sh BUNDLE_DIR [--check-state] [--check-running-kernel]"
BUNDLE="$(python3 - "$1" <<'PY'
import os,sys; print(os.path.abspath(sys.argv[1]))
PY
)"; shift
CHECK_STATE=0; CHECK_KERNEL=0
while [[ $# -gt 0 ]]; do case "$1" in --check-state) CHECK_STATE=1;; --check-running-kernel) CHECK_KERNEL=1;; *) die "unknown option $1";; esac; shift; done
for f in manifest.json SHA256SUMS metadata/expected-installed.tsv repo/Packages.gz; do [[ -f "$BUNDLE/$f" ]] || die "missing $f"; done
(cd "$BUNDLE"; sha256sum -c SHA256SUMS >/dev/null)
readarray -t M < <(python3 - "$BUNDLE/manifest.json" <<'PY'
import json,sys
m=json.load(open(sys.argv[1],encoding='utf-8'))
for v in (m.get('release_id',''),m.get('bundle_type',''),m.get('target_point_release',m.get('ubuntu_point_release','')),m.get('revision',''),m.get('kernel_track',''),m.get('kernel_generation',''),m.get('kernel_meta_package',''),m.get('kernel_meta_candidate_version',''),m.get('baseline_point_release',''),m.get('from_state_id',''),m.get('from_packages_sha256',''),m.get('ubuntu_series',''),m.get('series','')): print(v)
PY
)
RID=${M[0]}; TYPE=${M[1]}; POINT=${M[2]}; REV=${M[3]}; TRACK=${M[4]}; GEN=${M[5]}; META=${M[6]}; CAND=${M[7]}; BASE=${M[8]}; FROM_ID=${M[9]}; FROM_SHA=${M[10]}; UBUNTU_SERIES=${M[11]}; SERIES=${M[12]}
python3 - "$POINT" "$UBUNTU_SERIES" <<'PY' || die "unsupported target point release: $POINT"
import re,sys
point,base=sys.argv[1:]
if not re.fullmatch(re.escape(base)+r'(?:\.\d+)?',point): raise SystemExit(1)
PY
[[ "$TYPE" == BASELINE_ANCHOR || "$TYPE" == CUMULATIVE_UPDATE_FROM_GA || "$TYPE" == TRANSITION ]] || die "unsupported bundle type: $TYPE"
if ((CHECK_STATE)); then
  [[ -r /etc/os-release ]] || die "cannot identify target OS"
  . /etc/os-release
  [[ "${ID:-}" == ubuntu && "${VERSION_ID:-}" == "$UBUNTU_SERIES" ]] || die "bundle target is Ubuntu $UBUNTU_SERIES ($SERIES); detected ${ID:-unknown} ${VERSION_ID:-unknown}"
  if [[ "$TYPE" == TRANSITION ]]; then
    [[ -n "$FROM_SHA" ]] || die "transition bundle missing from_packages_sha256"
    T="$(mktemp)"; trap 'rm -f "$T"' EXIT
    dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' | sort > "$T"
    NOW="$(sha256sum "$T" | awk '{print $1}')"
    [[ "$NOW" == "$FROM_SHA" ]] || die "STATE_TRANSITION package-state mismatch: expected $FROM_ID $FROM_SHA, current $NOW"
  else
    echo "State check: Ubuntu $UBUNTU_SERIES family confirmed. Detailed older/equal/newer decision is performed by apply.sh."
  fi
fi
if ((CHECK_KERNEL)); then
  RUN="$(uname -r)"; RGEN="$(sed -E 's/^([0-9]+\.[0-9]+)\..*/\1/' <<<"$RUN")"
  [[ "$RGEN" == "$GEN" ]] || die "running kernel $RUN is not target generation $GEN"
fi
printf 'Bundle OK: %s\nType: %s\nTarget Ubuntu: %s %s\nLTS series: %s (%s)\nBaseline Ubuntu: %s\nKernel: %s %s\nMeta candidate: %s=%s\n' "$RID" "$TYPE" "$POINT" "$REV" "$UBUNTU_SERIES" "$SERIES" "$BASE" "$TRACK" "$GEN" "$META" "$CAND"
