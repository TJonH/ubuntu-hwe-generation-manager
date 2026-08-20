#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C

die(){ echo "ERROR: $*" >&2; exit 1; }
need(){ command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }
abs(){ python3 - "$1" <<'PYABS'
import os,sys
print(os.path.abspath(sys.argv[1]))
PYABS
}

# Build an APT Packages index without dpkg-scanpackages/dpkg-dev.
# Ubuntu's minimal WSL images do not necessarily include dpkg-dev, while
# dpkg-deb is part of the base dpkg installation.  Reading each .deb control
# paragraph through dpkg-deb keeps create self-contained and avoids modifying
# the builder just to create the archive.
make_packages_index(){
  local REPO="$1"
  need python3; need dpkg-deb
  python3 - "$REPO" <<'PYINDEX'
import hashlib
import os
import pathlib
import subprocess
import sys

repo = pathlib.Path(sys.argv[1]).resolve()
debs = sorted(repo.glob("*.deb"), key=lambda p: p.name)
paragraphs = []
for deb in debs:
    proc = subprocess.run(
        ["dpkg-deb", "--field", str(deb)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    if proc.returncode != 0:
        sys.stderr.write(proc.stderr)
        raise SystemExit(f"ERROR: dpkg-deb failed for {deb.name}")
    control = proc.stdout.rstrip("\n")
    data = deb.read_bytes()
    extra = [
        f"Filename: ./{deb.name}",
        f"Size: {len(data)}",
        f"MD5sum: {hashlib.md5(data).hexdigest()}",
        f"SHA1: {hashlib.sha1(data).hexdigest()}",
        f"SHA256: {hashlib.sha256(data).hexdigest()}",
    ]
    paragraphs.append(control + "\n" + "\n".join(extra))

(repo / "Packages").write_text("\n\n".join(paragraphs) + "\n", encoding="utf-8")
PYINDEX
  gzip -9c "$REPO/Packages" > "$REPO/Packages.gz"
}

probe_current(){
  need apt-get; need apt-cache; need python3
  local SERIES_CODENAME="noble" UBUNTU_SERIES="24.04" PACKAGE="linux-generic-hwe-24.04"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --series-codename) SERIES_CODENAME="${2:-}"; shift 2;;
      --ubuntu-series) UBUNTU_SERIES="${2:-}"; shift 2;;
      --package) PACKAGE="${2:-}"; shift 2;;
      *) die "probe-current: unknown option $1";;
    esac
  done
  [[ "$SERIES_CODENAME" =~ ^[a-z]+$ ]] || die "invalid series codename"
  [[ "$UBUNTU_SERIES" =~ ^[0-9]+\.[0-9]+$ ]] || die "invalid ubuntu series"
  local WORK APTROOT USERNAME cand gen
  WORK="$(mktemp -d)"; trap '[[ -z "${WORK:-}" ]] || rm -rf -- "$WORK"' EXIT
  APTROOT="$WORK/apt"
  mkdir -p "$APTROOT/state/lists/partial" "$APTROOT/cache/archives/partial" "$APTROOT/sourceparts" "$APTROOT/preferencesparts"
  chmod -R u+rwX "$APTROOT"; : > "$APTROOT/preferences"
  cat > "$APTROOT/ubuntu.sources" <<SOURCES
Types: deb
URIs: http://archive.ubuntu.com/ubuntu
Suites: $SERIES_CODENAME ${SERIES_CODENAME}-updates
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

Types: deb
URIs: http://security.ubuntu.com/ubuntu
Suites: ${SERIES_CODENAME}-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
SOURCES
  USERNAME="$(id -un)"
  local -a AO=(
    -o "Dir::State=$APTROOT/state" -o "Dir::State::status=/var/lib/dpkg/status"
    -o "Dir::Cache=$APTROOT/cache" -o "Dir::Etc::sourcelist=$APTROOT/ubuntu.sources"
    -o "Dir::Etc::sourceparts=$APTROOT/sourceparts" -o "Dir::Etc::preferences=$APTROOT/preferences"
    -o "Dir::Etc::preferencesparts=$APTROOT/preferencesparts" -o Debug::NoLocking=1
    -o "APT::Sandbox::User=$USERNAME"
  )
  if ! apt-get "${AO[@]}" update >/dev/null; then
    die "APT repository probe failed for Ubuntu $UBUNTU_SERIES ($SERIES_CODENAME). Check networking/DNS and Ubuntu archive access."
  fi
  local POLICY
  POLICY="$(apt-cache "${AO[@]}" policy "$PACKAGE")"
  cand="$(awk '/Candidate:/ {candidate=$2} END {if (candidate != "") print candidate}' <<<"$POLICY")"
  [[ -n "$cand" && "$cand" != "(none)" ]] || die "$PACKAGE has no candidate for $SERIES_CODENAME"
  gen="$(sed -E 's/^([0-9]+\.[0-9]+)\..*/\1/' <<<"$cand")"
  python3 - "$PACKAGE" "$cand" "$gen" "$SERIES_CODENAME" "$UBUNTU_SERIES" <<'PYPROBE'
import json,sys
print(json.dumps({"package":sys.argv[1],"candidate":sys.argv[2],"generation":sys.argv[3],"series":sys.argv[4],"ubuntu_series":sys.argv[5]}, ensure_ascii=False))
PYPROBE
  trap - EXIT; rm -rf "$WORK"
}

capture_state(){
  need dpkg-query; need dpkg; need sha256sum; need python3; need tar
  local STATE_ID="" OUT="" ISO_SHA="unknown"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --state-id) STATE_ID="${2:-}"; shift 2;;
      --state-out) OUT="${2:-}"; shift 2;;
      --iso-sha256) ISO_SHA="${2:-}"; shift 2;;
      *) die "capture: unknown option $1";;
    esac
  done
  [[ -n "$STATE_ID" && -n "$OUT" ]] || die "capture requires --state-id and --state-out"
  [[ "$STATE_ID" != *[!A-Za-z0-9._-]* ]] || die "unsupported state ID"
  OUT="$(abs "$OUT")"; mkdir -p "$OUT"
  local DEST="$OUT/$STATE_ID"; rm -rf "$DEST"; mkdir -p "$DEST"
  dpkg-query -W -f='${Package}\t${Version}\t${Architecture}\n' | sort > "$DEST/packages.tsv"
  dpkg --get-selections | sort > "$DEST/selections.tsv"
  apt-mark showhold 2>/dev/null | sort > "$DEST/holds.txt" || true
  uname -a > "$DEST/uname.txt"; uname -r > "$DEST/kernel-release.txt"
  dpkg --print-architecture > "$DEST/architecture.txt"
  cp /etc/os-release "$DEST/os-release.txt"
  cp /var/lib/dpkg/status "$DEST/dpkg-status"
  [[ -f /var/lib/apt/extended_states ]] && cp /var/lib/apt/extended_states "$DEST/extended_states" || true
  mkdir -p "$DEST/apt-sources"
  shopt -s nullglob
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [[ -f "$f" ]] && cp -a "$f" "$DEST/apt-sources/"
  done
  shopt -u nullglob
  local PKG_SHA STATUS_SHA CREATED KERNEL ARCH TRACK GEN UBUNTU_SERIES SERIES_CODENAME HWE_META
  PKG_SHA="$(sha256sum "$DEST/packages.tsv" | awk '{print $1}')"
  STATUS_SHA="$(sha256sum "$DEST/dpkg-status" | awk '{print $1}')"
  CREATED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; KERNEL="$(cat "$DEST/kernel-release.txt")"; ARCH="$(cat "$DEST/architecture.txt")"
  GEN="$(sed -E 's/^([0-9]+\.[0-9]+)\..*/\1/' <<<"$KERNEL")"
  UBUNTU_SERIES="$(. /etc/os-release; printf '%s' "${VERSION_ID:-unknown}")"
  SERIES_CODENAME="$(. /etc/os-release; printf '%s' "${VERSION_CODENAME:-unknown}")"
  HWE_META="linux-generic-hwe-$UBUNTU_SERIES"
  if dpkg-query -W "$HWE_META" >/dev/null 2>&1; then TRACK=HWE; else TRACK=GA; fi
  python3 - "$DEST/manifest.json" "$STATE_ID" "$CREATED" "$ARCH" "$KERNEL" "$TRACK" "$GEN" "$PKG_SHA" "$STATUS_SHA" "$ISO_SHA" "$SERIES_CODENAME" "$UBUNTU_SERIES" <<'PYSTATE'
import json,sys
out,state,created,arch,kernel,track,gen,pkg,status,iso,series,ubuntu_series=sys.argv[1:]
m={"schema":3,"state_id":state,"created_utc":created,"series":series,"ubuntu_series":ubuntu_series,"architecture":arch,
   "kernel_release":kernel,"kernel_track":track,"kernel_generation":gen,"packages_sha256":pkg,"dpkg_status_sha256":status,"base_iso_sha256":iso}
with open(out,"w",encoding="utf-8") as f: json.dump(m,f,indent=2,ensure_ascii=False); f.write("\n")
PYSTATE
  (cd "$DEST"; find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
  tar -C "$OUT" -czf "$OUT/${STATE_ID}-state.tar.gz" "$STATE_ID"
  sha256sum "$OUT/${STATE_ID}-state.tar.gz" > "$OUT/${STATE_ID}-state.tar.gz.sha256"
  echo "State captured: $OUT/${STATE_ID}-state.tar.gz"
}

load_state(){
  local FROM_STATE="$1" WORK="$2" STATE_ROOT="$WORK/state"
  mkdir -p "$STATE_ROOT"
  if [[ -d "$FROM_STATE" ]]; then
    cp -a "$FROM_STATE/." "$STATE_ROOT/"
  elif [[ "$FROM_STATE" == *.tar.gz || "$FROM_STATE" == *.tgz ]]; then
    mkdir -p "$WORK/extract"; tar -xzf "$FROM_STATE" -C "$WORK/extract"
    mapfile -t roots < <(find "$WORK/extract" -mindepth 1 -maxdepth 1 -type d -print)
    [[ ${#roots[@]} -eq 1 ]] || die "state archive must contain exactly one top-level directory"
    cp -a "${roots[0]}/." "$STATE_ROOT/"
  else
    die "FROM_STATE must be a directory or .tar.gz"
  fi
  for f in manifest.json packages.tsv dpkg-status architecture.txt; do [[ -f "$STATE_ROOT/$f" ]] || die "state missing $f"; done
  [[ ! -f "$STATE_ROOT/SHA256SUMS" ]] || (cd "$STATE_ROOT"; sha256sum -c SHA256SUMS >/dev/null)
  echo "$STATE_ROOT"
}

build_bundle(){
  for c in apt-get apt-cache dpkg-deb sha256sum python3 gzip; do need "$c"; done
  local SERIES_CODENAME="noble" UBUNTU_SERIES="24.04" RELEASE_PREFIX="NOBLE"
  local FROM_STATE="" TRACK="" GEN="" REV="" SNAPSHOT="" OUT="" POINT="" POINT_STATUS="" META="" EXPECTED_CANDIDATE="" FORCE=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --series-codename) SERIES_CODENAME="${2:-}"; shift 2;;
      --ubuntu-series) UBUNTU_SERIES="${2:-}"; shift 2;;
      --release-prefix) RELEASE_PREFIX="${2:-}"; shift 2;;
      --from-state) FROM_STATE="${2:-}"; shift 2;;
      --track) TRACK="${2:-}"; shift 2;;
      --generation) GEN="${2:-}"; shift 2;;
      --revision) REV="${2:-}"; shift 2;;
      --snapshot) SNAPSHOT="${2:-}"; shift 2;;
      --out) OUT="${2:-}"; shift 2;;
      --point-release) POINT="${2:-}"; shift 2;;
      --point-release-status) POINT_STATUS="${2:-}"; shift 2;;
      --meta-package) META="${2:-}"; shift 2;;
      --expected-candidate) EXPECTED_CANDIDATE="${2:-}"; shift 2;;
      --force) FORCE=1; shift;;
      *) die "build: unknown option $1";;
    esac
  done
  [[ -n "$FROM_STATE" && -n "$TRACK" && -n "$GEN" && -n "$REV" && -n "$SNAPSHOT" && -n "$OUT" && -n "$POINT" && -n "$META" ]] || die "build: missing required options"
  [[ "$TRACK" == GA || "$TRACK" == HWE ]] || die "track must be GA or HWE"
  [[ "$GEN" =~ ^[0-9]+\.[0-9]+$ && "$REV" =~ ^R[0-9][0-9]$ && "$SNAPSHOT" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || die "invalid generation/revision/snapshot"
  FROM_STATE="$(abs "$FROM_STATE")"; OUT="$(abs "$OUT")"; mkdir -p "$OUT"
  local RELEASE_ID="${RELEASE_PREFIX}-${POINT}-${TRACK}-${GEN}-${REV}"
  local ZIP="$OUT/$RELEASE_ID.zip"
  [[ $FORCE -eq 1 || ! -e "$ZIP" ]] || die "output exists: $ZIP"

  local WORK; WORK="$(mktemp -d)"; chmod 755 "$WORK"; trap '[[ -z "${WORK:-}" ]] || rm -rf -- "$WORK"' EXIT
  local STATE_ROOT; STATE_ROOT="$(load_state "$FROM_STATE" "$WORK")"
  readarray -t SM < <(python3 - "$STATE_ROOT/manifest.json" <<'PYSM'
import json,sys
m=json.load(open(sys.argv[1],encoding='utf-8'))
print(m['state_id']); print(m['packages_sha256']); print(m.get('base_iso_sha256','unknown'))
PYSM
)
  local FROM_ID="${SM[0]}" FROM_SHA="${SM[1]}" BASE_ISO="${SM[2]}"
  [[ "$(sha256sum "$STATE_ROOT/packages.tsv" | awk '{print $1}')" == "$FROM_SHA" ]] || die "FROM_STATE package hash mismatch"
  local ARCH; ARCH="$(tr -d '[:space:]' < "$STATE_ROOT/architecture.txt")"

  local APTROOT="$WORK/apt" USERNAME; USERNAME="$(id -un)"
  mkdir -p "$APTROOT/lists/partial" "$APTROOT/cache/archives/partial" "$APTROOT/sourceparts" "$APTROOT/preferencesparts"
  chmod -R u+rwX "$APTROOT"; : > "$APTROOT/preferences"
  cat > "$APTROOT/ubuntu.sources" <<SOURCES
Types: deb
URIs: http://archive.ubuntu.com/ubuntu
Suites: $SERIES_CODENAME ${SERIES_CODENAME}-updates
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
Snapshot: $SNAPSHOT

Types: deb
URIs: http://security.ubuntu.com/ubuntu
Suites: ${SERIES_CODENAME}-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
Snapshot: $SNAPSHOT
SOURCES
  local -a AO=(
    -o "APT::Architecture=$ARCH"
    -o "Dir::State::status=$STATE_ROOT/dpkg-status"
    -o "Dir::State::lists=$APTROOT/lists"
    -o "Dir::Cache::archives=$APTROOT/cache/archives"
    -o "Dir::Etc::sourcelist=$APTROOT/ubuntu.sources"
    -o "Dir::Etc::sourceparts=$APTROOT/sourceparts"
    -o "Dir::Etc::preferences=$APTROOT/preferences"
    -o "Dir::Etc::preferencesparts=$APTROOT/preferencesparts"
    -o Debug::NoLocking=1
    -o "APT::Sandbox::User=$USERNAME"
    -o Acquire::Check-Valid-Until=false
  )
  [[ -f "$STATE_ROOT/extended_states" ]] && AO+=( -o "Dir::State::extended_states=$STATE_ROOT/extended_states" )
  local LOG="$WORK/apt-update.log"
  apt-get "${AO[@]}" update 2>&1 | tee "$LOG"
  local POLICY CANDIDATE RESOLVED
  POLICY="$(apt-cache "${AO[@]}" policy "$META")"
  CANDIDATE="$(awk '/Candidate:/ {candidate=$2} END {if (candidate != "") print candidate}' <<<"$POLICY")"
  [[ -n "$CANDIDATE" && "$CANDIDATE" != "(none)" ]] || die "snapshot has no candidate for $META"
  RESOLVED="$(sed -E 's/^([0-9]+\.[0-9]+)\..*/\1/' <<<"$CANDIDATE")"
  [[ "$RESOLVED" == "$GEN" ]] || die "snapshot resolves $META to $RESOLVED ($CANDIDATE), expected $GEN"
  [[ -z "$EXPECTED_CANDIDATE" || "$CANDIDATE" == "$EXPECTED_CANDIDATE" ]] || die "snapshot candidate $CANDIDATE differs from probed current candidate $EXPECTED_CANDIDATE; choose a newer --snapshot"

  local PLAN_INSTALL="$WORK/plan-install-meta.txt" PLAN_UPGRADE="$WORK/plan-upgrade.txt"
  apt-get "${AO[@]}" --simulate --ignore-hold --allow-change-held-packages --no-remove install "$META" > "$PLAN_INSTALL"
  apt-get "${AO[@]}" --simulate --ignore-hold --allow-change-held-packages --with-new-pkgs upgrade > "$PLAN_UPGRADE"
  if grep -q '^Remv ' "$PLAN_INSTALL" "$PLAN_UPGRADE"; then cat "$PLAN_INSTALL" "$PLAN_UPGRADE" >&2; die "simulation contains removals"; fi

  apt-get "${AO[@]}" -y --download-only --ignore-hold --allow-change-held-packages --no-remove install "$META"
  apt-get "${AO[@]}" -y --download-only --ignore-hold --allow-change-held-packages --with-new-pkgs upgrade
  mapfile -t DEBS < <(find "$APTROOT/cache/archives" -maxdepth 1 -type f -name '*.deb' -print | sort)

  local BUNDLE="$WORK/$RELEASE_ID"; mkdir -p "$BUNDLE/metadata" "$BUNDLE/repo" "$BUNDLE/tools"
  cp "$APTROOT/ubuntu.sources" "$BUNDLE/metadata/ubuntu.sources"; cp "$STATE_ROOT/packages.tsv" "$BUNDLE/metadata/from-packages.tsv"; cp "$LOG" "$BUNDLE/metadata/apt-update.log"
  cp "$PLAN_INSTALL" "$BUNDLE/metadata/plan-install-meta.txt"; cp "$PLAN_UPGRADE" "$BUNDLE/metadata/plan-upgrade.txt"; printf '%s\n' "$POLICY" > "$BUNDLE/metadata/apt-policy-kernel-meta.txt"
  if ((${#DEBS[@]})); then cp "${DEBS[@]}" "$BUNDLE/repo/"; fi
  local EXPECTED="$BUNDLE/metadata/expected-installed.tsv"; : > "$EXPECTED"
  shopt -s nullglob
  for deb in "$BUNDLE"/repo/*.deb; do
    printf '%s\t%s\t%s\n' "$(dpkg-deb -f "$deb" Package)" "$(dpkg-deb -f "$deb" Version)" "$(dpkg-deb -f "$deb" Architecture)" >> "$EXPECTED"
  done
  shopt -u nullglob
  sort -u -o "$EXPECTED" "$EXPECTED"
  make_packages_index "$BUNDLE/repo"
  local SCRIPT_DIR; SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  cp "$SCRIPT_DIR/bundle_verify.sh" "$BUNDLE/tools/verify.sh"; cp "$SCRIPT_DIR/bundle_apply.sh" "$BUNDLE/tools/apply.sh"; chmod +x "$BUNDLE/tools/"*.sh
  local CREATED COUNT TYPE
  CREATED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; COUNT="$(wc -l < "$EXPECTED" | tr -d ' ')"; TYPE=TRANSITION
  [[ "$COUNT" == 0 ]] && TYPE=BASELINE_ANCHOR
  python3 - "$BUNDLE/manifest.json" "$RELEASE_ID" "$POINT" "$POINT_STATUS" "$TRACK" "$GEN" "$REV" "$SNAPSHOT" "$CREATED" "$FROM_ID" "$FROM_SHA" "$BASE_ISO" "$META" "$CANDIDATE" "$COUNT" "$TYPE" "$SERIES_CODENAME" "$UBUNTU_SERIES" <<'PYMAN'
import json,sys
(out,rid,point,pstatus,track,gen,rev,snap,created,fromid,fromsha,iso,meta,cand,count,btype,series,ubuntu_series)=sys.argv[1:]
m={"schema":3,"release_id":rid,"status":"CANDIDATE","series":series,"ubuntu_series":ubuntu_series,"ubuntu_point_release":point,
   "target_point_release":point,"point_release_status":pstatus,"architecture":"amd64","kernel_track":track,"kernel_generation":gen,"revision":rev,
   "snapshot_id":snap,"created_utc":created,"from_state_id":fromid,"from_packages_sha256":fromsha,"base_iso_sha256":iso,
   "kernel_meta_package":meta,"kernel_meta_candidate_version":cand,"package_count":int(count),"bundle_type":btype,
   "upgrade_policy":"install target kernel meta with --no-remove, then upgrade --with-new-pkgs; removals forbidden",
   "repositories":[series,f"{series}-updates",f"{series}-security"],"components":["main","restricted","universe","multiverse"],
   "excluded_pockets":[f"{series}-backports",f"{series}-proposed"],"third_party_repositories":False}
with open(out,'w',encoding='utf-8') as f: json.dump(m,f,indent=2,ensure_ascii=False); f.write('\n')
PYMAN
  (cd "$BUNDLE"; find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
  rm -f "$ZIP" "$ZIP.sha256"
  python3 - "$BUNDLE" "$ZIP" <<'PYZIP'
import os,sys,zipfile
root=os.path.abspath(sys.argv[1]); out=os.path.abspath(sys.argv[2]); base=os.path.basename(root)
with zipfile.ZipFile(out,'w',compression=zipfile.ZIP_DEFLATED,compresslevel=9) as z:
    for dp,dns,fns in os.walk(root):
        dns.sort(); fns.sort()
        for fn in fns:
            p=os.path.join(dp,fn); z.write(p, os.path.join(base,os.path.relpath(p,root)))
PYZIP
  sha256sum "$ZIP" > "$ZIP.sha256"
  echo "Bundle created: $ZIP"
  echo "SHA256: $(sha256sum "$ZIP" | awk '{print $1}')"
  echo "Kernel meta: $META = $CANDIDATE"
  echo "Packages: $COUNT ($TYPE)"
  trap - EXIT; rm -rf "$WORK"
}


build_archive(){
  for c in apt-get apt-cache dpkg-deb sha256sum python3 gzip; do need "$c"; done
  local TRACK="" GEN="" REV="" SNAPSHOT="" OUT="" POINT="" POINT_STATUS="" META="" EXPECTED_CANDIDATE="" FORCE=0
  local -a ROOTS=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --track) TRACK="${2:-}"; shift 2;;
      --generation) GEN="${2:-}"; shift 2;;
      --revision) REV="${2:-}"; shift 2;;
      --snapshot) SNAPSHOT="${2:-}"; shift 2;;
      --out) OUT="${2:-}"; shift 2;;
      --point-release) POINT="${2:-}"; shift 2;;
      --point-release-status) POINT_STATUS="${2:-}"; shift 2;;
      --meta-package) META="${2:-}"; shift 2;;
      --package-root) ROOTS+=("${2:-}"); shift 2;;
      --expected-candidate) EXPECTED_CANDIDATE="${2:-}"; shift 2;;
      --force) FORCE=1; shift;;
      *) die "build-archive: unknown option $1";;
    esac
  done
  [[ -n "$TRACK" && -n "$GEN" && -n "$REV" && -n "$SNAPSHOT" && -n "$OUT" && -n "$POINT" && -n "$META" ]] || die "build-archive: missing required options"
  [[ "$TRACK" == GA || "$TRACK" == HWE ]] || die "track must be GA or HWE"
  [[ "$GEN" =~ ^[0-9]+\.[0-9]+$ && "$REV" =~ ^R[0-9][0-9]$ && "$SNAPSHOT" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || die "invalid generation/revision/snapshot"
  ((${#ROOTS[@]})) || ROOTS=(ubuntu-minimal ubuntu-standard ubuntu-desktop)
  ROOTS+=("$META")

  OUT="$(abs "$OUT")"; mkdir -p "$OUT"
  local RELEASE_ID="NOBLE-${TRACK}-${GEN}-${REV}"
  local ZIP="$OUT/$RELEASE_ID.zip"
  [[ $FORCE -eq 1 || ! -e "$ZIP" ]] || die "output exists: $ZIP"

  local WORK; WORK="$(mktemp -d)"; chmod 755 "$WORK"; trap '[[ -z "${WORK:-}" ]] || rm -rf -- "$WORK"' EXIT
  local APTROOT="$WORK/apt" USERNAME; USERNAME="$(id -un)"
  mkdir -p "$APTROOT/state/lists/partial" "$APTROOT/cache/archives/partial" "$APTROOT/sourceparts" "$APTROOT/preferencesparts"
  chmod -R u+rwX "$APTROOT"; : > "$APTROOT/preferences"; : > "$APTROOT/status"
  cat > "$APTROOT/ubuntu.sources" <<SOURCES
Types: deb
URIs: http://archive.ubuntu.com/ubuntu
Suites: noble noble-updates
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
Snapshot: $SNAPSHOT

Types: deb
URIs: http://security.ubuntu.com/ubuntu
Suites: noble-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
Snapshot: $SNAPSHOT
SOURCES
  local -a AO=(
    -o APT::Architecture=amd64
    -o "Dir::State::status=$APTROOT/status"
    -o "Dir::State::lists=$APTROOT/state/lists"
    -o "Dir::Cache::archives=$APTROOT/cache/archives"
    -o "Dir::Cache::pkgcache=$APTROOT/cache/pkgcache.bin"
    -o "Dir::Cache::srcpkgcache=$APTROOT/cache/srcpkgcache.bin"
    -o "Dir::Etc::sourcelist=$APTROOT/ubuntu.sources"
    -o "Dir::Etc::sourceparts=$APTROOT/sourceparts"
    -o "Dir::Etc::preferences=$APTROOT/preferences"
    -o "Dir::Etc::preferencesparts=$APTROOT/preferencesparts"
    -o Debug::NoLocking=1
    -o "APT::Sandbox::User=$USERNAME"
    -o Acquire::Check-Valid-Until=false
  )

  local LOG="$WORK/apt-update.log"
  if ! apt-get "${AO[@]}" update 2>&1 | tee "$LOG"; then
    die "snapshot update failed for $SNAPSHOT; the snapshot may no longer be retained or networking may be unavailable"
  fi

  local POLICY CANDIDATE RESOLVED
  POLICY="$(apt-cache "${AO[@]}" policy "$META")"
  CANDIDATE="$(awk '/Candidate:/ {candidate=$2} END {if (candidate != "") print candidate}' <<<"$POLICY")"
  [[ -n "$CANDIDATE" && "$CANDIDATE" != "(none)" ]] || die "snapshot has no candidate for $META"
  RESOLVED="$(sed -E 's/^([0-9]+\.[0-9]+)\..*/\1/' <<<"$CANDIDATE")"
  [[ "$RESOLVED" == "$GEN" ]] || die "snapshot resolves $META to $RESOLVED ($CANDIDATE), expected $GEN"
  [[ -z "$EXPECTED_CANDIDATE" || "$CANDIDATE" == "$EXPECTED_CANDIDATE" ]] || die "snapshot candidate $CANDIDATE differs from probed current candidate $EXPECTED_CANDIDATE; choose a newer --snapshot"

  local PLAN="$WORK/plan-full-install.txt"
  if ! apt-get "${AO[@]}" --simulate --no-remove install "${ROOTS[@]}" > "$PLAN"; then
    cat "$PLAN" >&2 || true
    die "could not resolve canonical package closure at snapshot $SNAPSHOT"
  fi
  if grep -q '^Remv ' "$PLAN"; then cat "$PLAN" >&2; die "simulation contains removals"; fi

  # With an empty dpkg status, download-only install resolves a complete package
  # closure for the requested Ubuntu desktop roots at the frozen snapshot.
  apt-get "${AO[@]}" -y --download-only --no-remove install "${ROOTS[@]}"
  mapfile -t DEBS < <(find "$APTROOT/cache/archives" -maxdepth 1 -type f -name '*.deb' -print | sort)
  ((${#DEBS[@]})) || die "APT resolved zero .deb files; refusing to create an empty archive"

  local BUNDLE="$WORK/$RELEASE_ID"; mkdir -p "$BUNDLE/metadata" "$BUNDLE/repo" "$BUNDLE/tools"
  cp "$APTROOT/ubuntu.sources" "$BUNDLE/metadata/ubuntu.sources"
  cp "$LOG" "$BUNDLE/metadata/apt-update.log"
  cp "$PLAN" "$BUNDLE/metadata/plan-full-install.txt"
  printf '%s\n' "$POLICY" > "$BUNDLE/metadata/apt-policy-kernel-meta.txt"
  printf '%s\n' "${ROOTS[@]}" > "$BUNDLE/metadata/package-roots.txt"
  cp "${DEBS[@]}" "$BUNDLE/repo/"

  local EXPECTED="$BUNDLE/metadata/expected-installed.tsv"; : > "$EXPECTED"
  shopt -s nullglob
  for deb in "$BUNDLE"/repo/*.deb; do
    printf '%s\t%s\t%s\n' "$(dpkg-deb -f "$deb" Package)" "$(dpkg-deb -f "$deb" Version)" "$(dpkg-deb -f "$deb" Architecture)" >> "$EXPECTED"
  done
  shopt -u nullglob
  sort -u -o "$EXPECTED" "$EXPECTED"
  make_packages_index "$BUNDLE/repo"

  local SCRIPT_DIR; SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  cp "$SCRIPT_DIR/bundle_verify.sh" "$BUNDLE/tools/verify.sh"
  cp "$SCRIPT_DIR/bundle_apply.sh" "$BUNDLE/tools/apply.sh"
  chmod +x "$BUNDLE/tools/"*.sh

  local CREATED COUNT TOTAL_BYTES
  CREATED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  COUNT="$(wc -l < "$EXPECTED" | tr -d ' ')"
  TOTAL_BYTES="$(du -cb "$BUNDLE"/repo/*.deb | tail -1 | awk '{print $1}')"
  python3 - "$BUNDLE/manifest.json" "$RELEASE_ID" "$POINT" "$POINT_STATUS" "$TRACK" "$GEN" "$REV" "$SNAPSHOT" "$CREATED" "$META" "$CANDIDATE" "$COUNT" "$TOTAL_BYTES" "${ROOTS[@]}" <<'PYMAN'
import json,sys
out,rid,point,pstatus,track,gen,rev,snap,created,meta,cand,count,total,*roots=sys.argv[1:]
m={
  "schema":3,
  "release_id":rid,
  "status":"CANDIDATE",
  "series":"noble",
  "ubuntu_series":"24.04",
  "ubuntu_point_release":point,
  "point_release_status":pstatus,
  "architecture":"amd64",
  "kernel_track":track,
  "kernel_generation":gen,
  "revision":rev,
  "snapshot_id":snap,
  "created_utc":created,
  "kernel_meta_package":meta,
  "kernel_meta_candidate_version":cand,
  "package_count":int(count),
  "package_bytes":int(total),
  "package_roots":roots,
  "bundle_type":"CANONICAL_SNAPSHOT_FULL",
  "baseline_model":"Complete APT dependency closure from an empty dpkg state for the listed Canonical Ubuntu roots at the frozen official Ubuntu snapshot.",
  "repositories":["noble","noble-updates","noble-security"],
  "components":["main","restricted","universe","multiverse"],
  "excluded_pockets":["noble-backports","noble-proposed"],
  "third_party_repositories":False,
  "apply_policy":"Archive/repository bundle. Validate on a test Ubuntu 24.04 machine before production rollout; exact ISO filesystem identity is not implied."
}
with open(out,'w',encoding='utf-8') as f: json.dump(m,f,indent=2,ensure_ascii=False); f.write('\n')
PYMAN
  (cd "$BUNDLE"; find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
  rm -f "$ZIP" "$ZIP.sha256"
  python3 - "$BUNDLE" "$ZIP" <<'PYZIP'
import os,sys,zipfile
root=os.path.abspath(sys.argv[1]); out=os.path.abspath(sys.argv[2]); base=os.path.basename(root)
with zipfile.ZipFile(out,'w',compression=zipfile.ZIP_DEFLATED,compresslevel=9,allowZip64=True) as z:
    for dp,dns,fns in os.walk(root):
        dns.sort(); fns.sort()
        for fn in fns:
            p=os.path.join(dp,fn); z.write(p, os.path.join(base,os.path.relpath(p,root)))
PYZIP
  sha256sum "$ZIP" > "$ZIP.sha256"
  echo "Bundle created: $ZIP"
  echo "SHA256: $(sha256sum "$ZIP" | awk '{print $1}')"
  echo "Kernel meta: $META = $CANDIDATE"
  echo "Packages: $COUNT"
  echo "Package bytes: $TOTAL_BYTES"
  trap - EXIT; rm -rf "$WORK"
}

build_cumulative(){
  for c in apt-get apt-cache dpkg-deb dpkg sha256sum python3 gzip; do need "$c"; done
  local SERIES_CODENAME="noble" UBUNTU_SERIES="24.04" RELEASE_PREFIX="NOBLE"
  local TRACK="" GEN="" REV="" SNAPSHOT="" OUT="" POINT="" POINT_STATUS="" META="" EXPECTED_CANDIDATE="" FORCE=0
  local BASELINE_SNAPSHOT="20240425T235959Z" BASELINE_META="linux-generic" BASELINE_POINT="24.04"
  local -a ROOTS=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --series-codename) SERIES_CODENAME="${2:-}"; shift 2;;
      --ubuntu-series) UBUNTU_SERIES="${2:-}"; shift 2;;
      --release-prefix) RELEASE_PREFIX="${2:-}"; shift 2;;
      --track) TRACK="${2:-}"; shift 2;;
      --generation) GEN="${2:-}"; shift 2;;
      --revision) REV="${2:-}"; shift 2;;
      --snapshot) SNAPSHOT="${2:-}"; shift 2;;
      --out) OUT="${2:-}"; shift 2;;
      --point-release) POINT="${2:-}"; shift 2;;
      --point-release-status) POINT_STATUS="${2:-}"; shift 2;;
      --meta-package) META="${2:-}"; shift 2;;
      --baseline-snapshot) BASELINE_SNAPSHOT="${2:-}"; shift 2;;
      --baseline-meta-package) BASELINE_META="${2:-}"; shift 2;;
      --baseline-point-release) BASELINE_POINT="${2:-}"; shift 2;;
      --package-root) ROOTS+=("${2:-}"); shift 2;;
      --expected-candidate) EXPECTED_CANDIDATE="${2:-}"; shift 2;;
      --force) FORCE=1; shift;;
      *) die "build-cumulative: unknown option $1";;
    esac
  done
  [[ -n "$SERIES_CODENAME" && -n "$UBUNTU_SERIES" && -n "$RELEASE_PREFIX" && -n "$TRACK" && -n "$GEN" && -n "$REV" && -n "$SNAPSHOT" && -n "$OUT" && -n "$POINT" && -n "$META" ]] || die "build-cumulative: missing required options"
  [[ "$SERIES_CODENAME" =~ ^[a-z]+$ && "$UBUNTU_SERIES" =~ ^[0-9]+\.[0-9]+$ && "$RELEASE_PREFIX" =~ ^[A-Z0-9_-]+$ ]] || die "invalid series metadata"
  [[ "$TRACK" == GA || "$TRACK" == HWE ]] || die "track must be GA or HWE"
  [[ "$GEN" =~ ^[0-9]+\.[0-9]+$ && "$REV" =~ ^R[0-9][0-9]$ && "$SNAPSHOT" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || die "invalid generation/revision/snapshot"
  [[ "$BASELINE_SNAPSHOT" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || die "invalid baseline snapshot"
  ((${#ROOTS[@]})) || ROOTS=(ubuntu-minimal ubuntu-standard ubuntu-desktop)

  OUT="$(abs "$OUT")"; mkdir -p "$OUT"
  local RELEASE_ID="${RELEASE_PREFIX}-${POINT}-${TRACK}-${GEN}-${REV}" ZIP="$OUT/${RELEASE_PREFIX}-${POINT}-${TRACK}-${GEN}-${REV}.zip"
  [[ $FORCE -eq 1 || ! -e "$ZIP" ]] || die "output exists: $ZIP"

  local WORK; WORK="$(mktemp -d)"; chmod 755 "$WORK"; trap '[[ -z "${WORK:-}" ]] || rm -rf -- "$WORK"' EXIT
  local USERNAME; USERNAME="$(id -un)"
  local BASE_ROOT="$WORK/base" TARGET_ROOT="$WORK/target"

  setup_apt_root(){
    local R="$1" SNAP="$2"
    mkdir -p "$R/state/lists/partial" "$R/cache/archives/partial" "$R/sourceparts" "$R/preferencesparts"
    chmod -R u+rwX "$R"; : > "$R/preferences"; : > "$R/status"
    cat > "$R/ubuntu.sources" <<SOURCES
Types: deb
URIs: http://archive.ubuntu.com/ubuntu
Suites: $SERIES_CODENAME ${SERIES_CODENAME}-updates
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
Snapshot: $SNAP

Types: deb
URIs: http://security.ubuntu.com/ubuntu
Suites: ${SERIES_CODENAME}-security
Components: main restricted universe multiverse
Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg
Snapshot: $SNAP
SOURCES
  }

  apt_update_root(){
    local R="$1" LOG="$2"
    local -a AO=(
      -o APT::Architecture=amd64
      -o "Dir::State::status=$R/status"
      -o "Dir::State::lists=$R/state/lists"
      -o "Dir::Cache::archives=$R/cache/archives"
      -o "Dir::Cache::pkgcache=$R/cache/pkgcache.bin"
      -o "Dir::Cache::srcpkgcache=$R/cache/srcpkgcache.bin"
      -o "Dir::Etc::sourcelist=$R/ubuntu.sources"
      -o "Dir::Etc::sourceparts=$R/sourceparts"
      -o "Dir::Etc::preferences=$R/preferences"
      -o "Dir::Etc::preferencesparts=$R/preferencesparts"
      -o Debug::NoLocking=1
      -o "APT::Sandbox::User=$USERNAME"
      -o Acquire::Check-Valid-Until=false
    )
    if ! apt-get "${AO[@]}" update 2>&1 | tee "$LOG"; then
      die "snapshot update failed; snapshot may no longer be retained or networking may be unavailable"
    fi
  }

  apt_policy_root(){
    local R="$1" PKG="$2"
    local -a AO=(
      -o APT::Architecture=amd64
      -o "Dir::State::status=$R/status"
      -o "Dir::State::lists=$R/state/lists"
      -o "Dir::Cache::archives=$R/cache/archives"
      -o "Dir::Cache::pkgcache=$R/cache/pkgcache.bin"
      -o "Dir::Cache::srcpkgcache=$R/cache/srcpkgcache.bin"
      -o "Dir::Etc::sourcelist=$R/ubuntu.sources"
      -o "Dir::Etc::sourceparts=$R/sourceparts"
      -o "Dir::Etc::preferences=$R/preferences"
      -o "Dir::Etc::preferencesparts=$R/preferencesparts"
      -o Debug::NoLocking=1
      -o "APT::Sandbox::User=$USERNAME"
      -o Acquire::Check-Valid-Until=false
    )
    apt-cache "${AO[@]}" policy "$PKG"
  }

  resolve_set(){
    local R="$1" META_PKG="$2" PLAN="$3" TSV="$4"
    local -a AO=(
      -o APT::Architecture=amd64
      -o "Dir::State::status=$R/status"
      -o "Dir::State::lists=$R/state/lists"
      -o "Dir::Cache::archives=$R/cache/archives"
      -o "Dir::Cache::pkgcache=$R/cache/pkgcache.bin"
      -o "Dir::Cache::srcpkgcache=$R/cache/srcpkgcache.bin"
      -o "Dir::Etc::sourcelist=$R/ubuntu.sources"
      -o "Dir::Etc::sourceparts=$R/sourceparts"
      -o "Dir::Etc::preferences=$R/preferences"
      -o "Dir::Etc::preferencesparts=$R/preferencesparts"
      -o Debug::NoLocking=1
      -o "APT::Sandbox::User=$USERNAME"
      -o Acquire::Check-Valid-Until=false
    )
    local -a WANT=("${ROOTS[@]}" "$META_PKG")
    if ! apt-get "${AO[@]}" --simulate --no-remove install "${WANT[@]}" > "$PLAN"; then
      cat "$PLAN" >&2 || true
      die "could not resolve package set for $META_PKG"
    fi
    if grep -q '^Remv ' "$PLAN"; then cat "$PLAN" >&2; die "fresh package-set simulation unexpectedly contains removals"; fi
    python3 - "$PLAN" "$TSV" <<'PYPARSE'
import re,sys
plan,out=sys.argv[1:]
rows={}
for raw in open(plan,encoding='utf-8',errors='replace'):
    line=raw.rstrip('\n')
    if not line.startswith('Inst '):
        continue
    rest=line[5:]
    pkg_token=rest.split(None,1)[0]
    if '(' not in rest:
        continue
    inside=rest.split('(',1)[1]
    version=inside.split(None,1)[0]
    m=re.search(r'\[([^\]]+)\]\)\s*$', line)
    arch=m.group(1) if m else ''
    if ':' in pkg_token:
        pkg,token_arch=pkg_token.rsplit(':',1)
        if not arch: arch=token_arch
    else:
        pkg=pkg_token
    if not arch:
        arch='amd64'
    rows[(pkg,arch)]=version
with open(out,'w',encoding='utf-8',newline='\n') as f:
    for (pkg,arch),ver in sorted(rows.items()):
        f.write(f'{pkg}\t{ver}\t{arch}\n')
if not rows:
    raise SystemExit('ERROR: package resolver produced an empty set')
PYPARSE
  }

  download_delta(){
    local R="$1" DELTA="$2" REPO="$3"
    local -a AO=(
      -o APT::Architecture=amd64
      -o "Dir::State::status=$R/status"
      -o "Dir::State::lists=$R/state/lists"
      -o "Dir::Cache::archives=$R/cache/archives"
      -o "Dir::Cache::pkgcache=$R/cache/pkgcache.bin"
      -o "Dir::Cache::srcpkgcache=$R/cache/srcpkgcache.bin"
      -o "Dir::Etc::sourcelist=$R/ubuntu.sources"
      -o "Dir::Etc::sourceparts=$R/sourceparts"
      -o "Dir::Etc::preferences=$R/preferences"
      -o "Dir::Etc::preferencesparts=$R/preferencesparts"
      -o Debug::NoLocking=1
      -o "APT::Sandbox::User=$USERNAME"
      -o Acquire::Check-Valid-Until=false
    )
    mkdir -p "$REPO"
    local -a SPECS=()
    flush_specs(){
      ((${#SPECS[@]})) || return 0
      (cd "$REPO"; apt-get "${AO[@]}" download "${SPECS[@]}")
      SPECS=()
    }
    while IFS=$'\t' read -r pkg ver arch change oldver; do
      [[ -n "$pkg" ]] || continue
      if [[ "$arch" == "all" || -z "$arch" ]]; then SPECS+=("$pkg=$ver"); else SPECS+=("$pkg:$arch=$ver"); fi
      ((${#SPECS[@]} >= 64)) && flush_specs
    done < "$DELTA"
    flush_specs
  }

  local BUNDLE="$WORK/$RELEASE_ID"; mkdir -p "$BUNDLE/metadata" "$BUNDLE/repo" "$BUNDLE/tools"
  local CREATED; CREATED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  # The GA release of each managed LTS series is the physical baseline ISO.  Its ZIP is an anchor,
  # not a re-packaging of the operating system, so no .deb download is needed.
  if [[ "$POINT" == "$BASELINE_POINT" && "$TRACK" == GA && "$REV" == R01 && "$SNAPSHOT" == "$BASELINE_SNAPSHOT" ]]; then
    : > "$BUNDLE/metadata/baseline-packages.tsv"
    : > "$BUNDLE/metadata/target-packages.tsv"
    : > "$BUNDLE/metadata/delta-packages.tsv"
    : > "$BUNDLE/metadata/expected-installed.tsv"
    : > "$BUNDLE/metadata/baseline-only.tsv"
    printf '%s\n' "Baseline anchor: install Ubuntu $BASELINE_POINT GA ISO offline; there are no additional APT packages in this ZIP." > "$BUNDLE/metadata/apply-notes.txt"
    make_packages_index "$BUNDLE/repo"
    local SCRIPT_DIR; SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    cp "$SCRIPT_DIR/bundle_verify.sh" "$BUNDLE/tools/verify.sh"; cp "$SCRIPT_DIR/bundle_apply.sh" "$BUNDLE/tools/apply.sh"; chmod +x "$BUNDLE/tools/"*.sh
    python3 - "$BUNDLE/manifest.json" "$RELEASE_ID" "$POINT" "$POINT_STATUS" "$TRACK" "$GEN" "$REV" "$SNAPSHOT" "$CREATED" "$META" "$SERIES_CODENAME" "$UBUNTU_SERIES" "$BASELINE_POINT" "$BASELINE_SNAPSHOT" <<'PYANCHOR'
import json,sys
out,rid,point,pstatus,track,gen,rev,snap,created,meta,series,ubuntu_series,bpoint,bsnap=sys.argv[1:]
m={
 "schema":6,"release_id":rid,"status":"CANDIDATE","series":series,"ubuntu_series":ubuntu_series,
 "ubuntu_point_release":point,"target_point_release":point,"point_release_status":pstatus,"architecture":"amd64",
 "kernel_track":track,"kernel_generation":gen,"revision":rev,"snapshot_id":snap,"created_utc":created,
 "kernel_meta_package":meta,"kernel_meta_candidate_version":"ISO_BASELINE","bundle_type":"BASELINE_ANCHOR",
 "baseline_point_release":bpoint,"baseline_snapshot_id":bsnap,"package_count":0,"package_bytes":0,
 "added_count":0,"upgraded_count":0,"baseline_only_count":0,
 "apply_rule":"older point release in the same Ubuntu LTS series, or same point release with lower Revision: apply; same point/revision: no action; newer point/revision or different LTS series: refuse",
 "content_model":f"The Ubuntu {ubuntu_series} GA ISO is this LTS series baseline OS. This ZIP contains metadata only and never duplicates the ISO package payload."
}
with open(out,'w',encoding='utf-8') as f: json.dump(m,f,indent=2,ensure_ascii=False); f.write('\n')
PYANCHOR
  else
    setup_apt_root "$BASE_ROOT" "$BASELINE_SNAPSHOT"
    setup_apt_root "$TARGET_ROOT" "$SNAPSHOT"
    apt_update_root "$BASE_ROOT" "$WORK/base-update.log"
    apt_update_root "$TARGET_ROOT" "$WORK/target-update.log"

    local BASE_POLICY TARGET_POLICY CANDIDATE RESOLVED
    BASE_POLICY="$(apt_policy_root "$BASE_ROOT" "$BASELINE_META")"
    TARGET_POLICY="$(apt_policy_root "$TARGET_ROOT" "$META")"
    CANDIDATE="$(awk '/Candidate:/ {candidate=$2} END {if (candidate != "") print candidate}' <<<"$TARGET_POLICY")"
    [[ -n "$CANDIDATE" && "$CANDIDATE" != "(none)" ]] || die "snapshot has no candidate for $META"
    RESOLVED="$(sed -E 's/^([0-9]+\.[0-9]+)\..*/\1/' <<<"$CANDIDATE")"
    [[ "$RESOLVED" == "$GEN" ]] || die "target snapshot resolves $META to $RESOLVED ($CANDIDATE), expected $GEN"
    [[ -z "$EXPECTED_CANDIDATE" || "$CANDIDATE" == "$EXPECTED_CANDIDATE" ]] || die "snapshot candidate $CANDIDATE differs from expected $EXPECTED_CANDIDATE"

    local BASE_SET="$BUNDLE/metadata/baseline-packages.tsv" TARGET_SET="$BUNDLE/metadata/target-packages.tsv"
    resolve_set "$BASE_ROOT" "$BASELINE_META" "$WORK/base-plan.txt" "$BASE_SET"
    resolve_set "$TARGET_ROOT" "$META" "$WORK/target-plan.txt" "$TARGET_SET"
    cp "$WORK/base-plan.txt" "$BUNDLE/metadata/plan-baseline.txt"
    cp "$WORK/target-plan.txt" "$BUNDLE/metadata/plan-target.txt"
    cp "$WORK/base-update.log" "$BUNDLE/metadata/apt-update-baseline.log"
    cp "$WORK/target-update.log" "$BUNDLE/metadata/apt-update-target.log"
    printf '%s\n' "$BASE_POLICY" > "$BUNDLE/metadata/apt-policy-baseline-kernel-meta.txt"
    printf '%s\n' "$TARGET_POLICY" > "$BUNDLE/metadata/apt-policy-target-kernel-meta.txt"

    local DELTA="$BUNDLE/metadata/delta-packages.tsv" EXPECTED="$BUNDLE/metadata/expected-installed.tsv" BASE_ONLY="$BUNDLE/metadata/baseline-only.tsv"
    python3 - "$BASE_SET" "$TARGET_SET" "$DELTA" "$EXPECTED" "$BASE_ONLY" <<'PYDIFF'
import sys
basef,targetf,deltaf,expectedf,baseonlyf=sys.argv[1:]
def load(p):
    out={}
    for line in open(p,encoding='utf-8'):
        if not line.strip(): continue
        pkg,ver,arch=line.rstrip('\n').split('\t')
        out[(pkg,arch)]=ver
    return out
base=load(basef); target=load(targetf)
rows=[]
for key,tver in sorted(target.items()):
    bver=base.get(key)
    if bver != tver:
        rows.append((key[0],tver,key[1],'ADDED' if bver is None else 'UPGRADED',bver or '-'))
with open(deltaf,'w',encoding='utf-8',newline='\n') as f:
    for r in rows: f.write('\t'.join(r)+'\n')
with open(expectedf,'w',encoding='utf-8',newline='\n') as f:
    for pkg,ver,arch,_,_ in rows: f.write(f'{pkg}\t{ver}\t{arch}\n')
with open(baseonlyf,'w',encoding='utf-8',newline='\n') as f:
    for key,bver in sorted(base.items()):
        if key not in target: f.write(f'{key[0]}\t{bver}\t{key[1]}\n')
PYDIFF

    download_delta "$TARGET_ROOT" "$DELTA" "$BUNDLE/repo"
    make_packages_index "$BUNDLE/repo"

    local SCRIPT_DIR; SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    cp "$SCRIPT_DIR/bundle_verify.sh" "$BUNDLE/tools/verify.sh"; cp "$SCRIPT_DIR/bundle_apply.sh" "$BUNDLE/tools/apply.sh"; chmod +x "$BUNDLE/tools/"*.sh
    cp "$TARGET_ROOT/ubuntu.sources" "$BUNDLE/metadata/target-ubuntu.sources"
    printf '%s\n' "${ROOTS[@]}" > "$BUNDLE/metadata/package-roots.txt"

    local COUNT ADDED UPGRADED BASE_ONLY_COUNT TOTAL_BYTES
    COUNT="$(wc -l < "$DELTA" | tr -d ' ')"
    ADDED="$(awk -F '\t' '$4=="ADDED"{n++} END{print n+0}' "$DELTA")"
    UPGRADED="$(awk -F '\t' '$4=="UPGRADED"{n++} END{print n+0}' "$DELTA")"
    BASE_ONLY_COUNT="$(wc -l < "$BASE_ONLY" | tr -d ' ')"
    shopt -s nullglob; local -a DEBS=("$BUNDLE"/repo/*.deb); shopt -u nullglob
    if ((${#DEBS[@]})); then TOTAL_BYTES="$(du -cb "${DEBS[@]}" | tail -1 | awk '{print $1}')"; else TOTAL_BYTES=0; fi
    local BASE_STATE_SHA TARGET_STATE_SHA DELTA_SHA
    BASE_STATE_SHA="$(sha256sum "$BASE_SET" | awk '{print $1}')"
    TARGET_STATE_SHA="$(sha256sum "$TARGET_SET" | awk '{print $1}')"
    DELTA_SHA="$(sha256sum "$DELTA" | awk '{print $1}')"

    python3 - "$BUNDLE/manifest.json" "$RELEASE_ID" "$POINT" "$POINT_STATUS" "$TRACK" "$GEN" "$REV" "$SNAPSHOT" "$CREATED" "$META" "$CANDIDATE" "$COUNT" "$TOTAL_BYTES" "$ADDED" "$UPGRADED" "$BASE_ONLY_COUNT" "$BASELINE_POINT" "$BASELINE_SNAPSHOT" "$BASE_STATE_SHA" "$TARGET_STATE_SHA" "$DELTA_SHA" "$SERIES_CODENAME" "$UBUNTU_SERIES" "${ROOTS[@]}" <<'PYMAN'
import json,sys,re
(out,rid,point,pstatus,track,gen,rev,snap,created,meta,cand,count,total,added,upgraded,baseonly,bpoint,bsnap,bsha,tsha,dsha,series,ubuntu_series,*roots)=sys.argv[1:]
def points(base,target):
    bm=re.fullmatch(r'(\d+)\.(\d+)(?:\.(\d+))?',base); tm=re.fullmatch(r'(\d+)\.(\d+)(?:\.(\d+))?',target)
    if not bm or not tm or bm.group(1,2)!=tm.group(1,2): return [base]
    n=int(tm.group(3) or 0); prefix=f'{tm.group(1)}.{tm.group(2)}'
    return [prefix]+[f'{prefix}.{i}' for i in range(1,n+1)]
applicable=points(ubuntu_series,point)
m={
 "schema":6,"release_id":rid,"status":"CANDIDATE","series":series,"ubuntu_series":ubuntu_series,
 "ubuntu_point_release":point,"target_point_release":point,"point_release_status":pstatus,"architecture":"amd64",
 "kernel_track":track,"kernel_generation":gen,"revision":rev,"snapshot_id":snap,"created_utc":created,
 "kernel_meta_package":meta,"kernel_meta_candidate_version":cand,"bundle_type":"CUMULATIVE_UPDATE_FROM_GA",
 "baseline_point_release":bpoint,"baseline_snapshot_id":bsnap,"package_count":int(count),"package_bytes":int(total),
 "baseline_state_sha256":bsha,"target_state_sha256":tsha,"delta_manifest_sha256":dsha,
 "added_count":int(added),"upgraded_count":int(upgraded),"baseline_only_count":int(baseonly),"package_roots":roots,
 "applicable_from_point_releases":applicable,
 "apply_rule":"older point release in the same Ubuntu LTS series, or same point release with lower Revision: apply; same point/revision: no action; newer point/revision or different LTS series: refuse",
 "content_model":f"Independent cumulative APT delta from the Ubuntu {ubuntu_series} GA baseline to this Point Release/Revision. Only added/changed .deb payloads are stored; the full OS is never stored in the ZIP.",
 "removal_policy":"Baseline-only packages are recorded for audit but are not removed automatically.",
 "repositories":[series,f'{series}-updates',f'{series}-security'],"components":["main","restricted","universe","multiverse"],
 "excluded_pockets":[f'{series}-backports',f'{series}-proposed'],"third_party_repositories":False
}
with open(out,'w',encoding='utf-8') as f: json.dump(m,f,indent=2,ensure_ascii=False); f.write('\n')
PYMAN
  fi

  (cd "$BUNDLE"; find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
  rm -f "$ZIP" "$ZIP.sha256"
  python3 - "$BUNDLE" "$ZIP" <<'PYZIP'
import os,sys,zipfile
root=os.path.abspath(sys.argv[1]); out=os.path.abspath(sys.argv[2]); base=os.path.basename(root)
with zipfile.ZipFile(out,'w',compression=zipfile.ZIP_DEFLATED,compresslevel=9,allowZip64=True) as z:
    for dp,dns,fns in os.walk(root):
        dns.sort(); fns.sort()
        for fn in fns:
            p=os.path.join(dp,fn); z.write(p, os.path.join(base,os.path.relpath(p,root)))
PYZIP
  sha256sum "$ZIP" > "$ZIP.sha256"
  local PC=0; [[ -f "$BUNDLE/metadata/expected-installed.tsv" ]] && PC="$(wc -l < "$BUNDLE/metadata/expected-installed.tsv" | tr -d ' ')"
  echo "Bundle created: $ZIP"
  echo "SHA256: $(sha256sum "$ZIP" | awk '{print $1}')"
  echo "Type: $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["bundle_type"])' "$BUNDLE/manifest.json")"
  echo "Delta packages: $PC"
  trap - EXIT; rm -rf "$WORK"
}

apply_bundle(){
  [[ $EUID -eq 0 ]] || exec sudo bash "$0" apply "$@"
  local BUNDLE="" YES=0
  while [[ $# -gt 0 ]]; do case "$1" in --bundle) BUNDLE="${2:-}"; shift 2;; --yes) YES=1; shift;; *) die "apply: unknown option $1";; esac; done
  [[ -n "$BUNDLE" ]] || die "apply requires --bundle"
  need python3; need unzip
  local WORK="" ROOT=""
  if [[ -f "$BUNDLE" && "$BUNDLE" == *.zip ]]; then
    WORK="$(mktemp -d)"; unzip -q "$BUNDLE" -d "$WORK"; mapfile -t roots < <(find "$WORK" -mindepth 1 -maxdepth 1 -type d -print); [[ ${#roots[@]} -eq 1 ]] || die "bad bundle ZIP"; ROOT="${roots[0]}"; trap '[[ -z "${WORK:-}" ]] || rm -rf -- "$WORK"' EXIT
  else ROOT="$(abs "$BUNDLE")"; fi
  bash "$ROOT/tools/verify.sh" "$ROOT" --check-state
  if [[ $YES -eq 1 ]]; then bash "$ROOT/tools/apply.sh" "$ROOT" --yes; else bash "$ROOT/tools/apply.sh" "$ROOT"; fi
  [[ -z "$WORK" ]] || { trap - EXIT; rm -rf "$WORK"; }
}

case "${1:-}" in
  probe-current) shift; probe_current "$@";;
  capture) shift; capture_state "$@";;
  build) shift; build_bundle "$@";;
  build-archive) shift; build_archive "$@";;
  build-cumulative) shift; build_cumulative "$@";;
  apply) shift; apply_bundle "$@";;
  *) die "usage: hwe_worker.sh {probe-current|capture|build|build-archive|build-cumulative|apply} ...";;
esac
