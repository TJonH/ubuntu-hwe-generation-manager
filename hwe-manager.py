#!/usr/bin/env python3
"""Ubuntu LTS GA/HWE generation manager (24.04 + 26.04).

User-facing cross-platform command. On Linux, APT worker operations run natively.
On Windows, APT worker operations are delegated to a WSL Ubuntu builder.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.request
import zipfile
from dataclasses import dataclass
from typing import Any, Iterable

ROOT = pathlib.Path(__file__).resolve().parent
DEFAULT_CONFIG = ROOT / "config" / "milestones.json"
DEFAULT_REGISTRY = ROOT / "config" / "registry.json"
DEFAULT_RELEASES = ROOT / "releases"
DEFAULT_STATES = ROOT / "states"
WORKER = ROOT / "libexec" / "hwe_worker.sh"

class ManagerError(RuntimeError):
    pass

@dataclass
class BundleInfo:
    path: pathlib.Path
    manifest: dict[str, Any]
    sha256: str
    size: int


def eprint(*args: Any) -> None:
    print(*args, file=sys.stderr)


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def load_json(path: pathlib.Path) -> dict[str, Any]:
    with path.open(encoding="utf-8") as f:
        return json.load(f)


def save_json(path: pathlib.Path, data: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(path.suffix + ".tmp")
    with tmp.open("w", encoding="utf-8", newline="\n") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write("\n")
    tmp.replace(path)


def load_catalog(config: pathlib.Path) -> dict[str, Any]:
    data = load_json(config)
    series = data.get("series_catalogs")
    if not isinstance(series, list) or not series:
        raise ManagerError("milestones.json must contain a non-empty series_catalogs list (schema 4+).")
    seen: set[str] = set()
    for s in series:
        required = {"codename", "release_prefix", "ubuntu_series", "baseline_point_release", "baseline_snapshot_id", "baseline_meta_package", "milestones"}
        missing = required - set(s)
        if missing:
            raise ManagerError(f"Series catalog missing fields: {', '.join(sorted(missing))}")
        us = str(s["ubuntu_series"])
        if us in seen:
            raise ManagerError(f"Duplicate ubuntu_series in catalog: {us}")
        seen.add(us)
    return data


def series_catalog(catalog: dict[str, Any], ubuntu_series: str) -> dict[str, Any]:
    for s in catalog["series_catalogs"]:
        if str(s["ubuntu_series"]) == ubuntu_series:
            return dict(s)
    raise ManagerError(f"Unsupported Ubuntu series {ubuntu_series}. Supported: {', '.join(supported_series(catalog))}")


def supported_series(catalog: dict[str, Any]) -> list[str]:
    return [str(s["ubuntu_series"]) for s in catalog["series_catalogs"]]


def milestones(catalog: dict[str, Any]) -> Iterable[dict[str, Any]]:
    for sraw in catalog["series_catalogs"]:
        s = dict(sraw)
        for mraw in s["milestones"]:
            m = dict(mraw)
            m["ubuntu_series"] = str(s["ubuntu_series"])
            m["series_codename"] = str(s["codename"])
            m["display_codename"] = str(s.get("display_codename", s["codename"]))
            m["release_prefix"] = str(s["release_prefix"])
            m["baseline_point_release"] = str(s["baseline_point_release"])
            m["baseline_snapshot_id"] = str(s["baseline_snapshot_id"])
            m["baseline_meta_package"] = str(s["baseline_meta_package"])
            m["probe_package"] = str(s.get("probe_package", m["meta_package"]))
            yield m


def read_bundle(path: pathlib.Path) -> BundleInfo:
    try:
        with zipfile.ZipFile(path) as z:
            names = [n for n in z.namelist() if n.count("/") == 1 and n.endswith("/manifest.json")]
            if len(names) != 1:
                raise ManagerError(f"{path.name}: expected exactly one top-level manifest.json")
            manifest = json.loads(z.read(names[0]).decode("utf-8"))
    except zipfile.BadZipFile as exc:
        raise ManagerError(f"Invalid ZIP: {path}") from exc
    return BundleInfo(path=path, manifest=manifest, sha256=sha256_file(path), size=path.stat().st_size)


def scan_bundles(releases: pathlib.Path) -> list[BundleInfo]:
    if not releases.exists():
        return []
    out: list[BundleInfo] = []
    for p in sorted(releases.glob("*.zip")):
        try:
            b = read_bundle(p)
            if b.manifest.get("ubuntu_series"):
                out.append(b)
        except ManagerError as exc:
            eprint(f"WARNING: {exc}")
    return out


def revision_number(rev: str) -> int:
    m = re.fullmatch(r"R(\d+)", rev or "")
    return int(m.group(1)) if m else 0


def version_tuple(point_release: str) -> tuple[int, int, int]:
    m = re.fullmatch(r"(\d+)\.(\d+)(?:\.(\d+))?", point_release or "")
    if not m:
        return (9999, 9999, 9999)
    return (int(m.group(1)), int(m.group(2)), int(m.group(3) or 0))


def point_index_value(point_release: str, ubuntu_series: str | None = None) -> int:
    p = version_tuple(point_release)
    if ubuntu_series and p[:2] != version_tuple(ubuntu_series)[:2]:
        return 9999
    return p[2]


def fmt_bytes(n: int) -> str:
    units = ["B", "KiB", "MiB", "GiB", "TiB"]
    v = float(n)
    for u in units:
        if v < 1024 or u == units[-1]:
            return f"{v:.1f} {u}" if u != "B" else f"{int(v)} B"
        v /= 1024
    return f"{n} B"


def print_table(rows: list[list[str]], headers: list[str]) -> None:
    widths = [len(h) for h in headers]
    for row in rows:
        for i, cell in enumerate(row):
            widths[i] = max(widths[i], len(str(cell)))
    fmt = "  ".join("{:<" + str(w) + "}" for w in widths)
    print(fmt.format(*headers))
    print(fmt.format(*["-" * w for w in widths]))
    for row in rows:
        print(fmt.format(*row))


def http_exists(url: str, timeout: float = 5.0) -> bool:
    ua = {"User-Agent": "ubuntu-hwe-generation-manager/2.5"}
    req = urllib.request.Request(url, method="HEAD", headers=ua)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return 200 <= r.status < 400
    except (urllib.error.URLError, urllib.error.HTTPError, TimeoutError):
        try:
            req = urllib.request.Request(url, method="GET", headers={**ua, "Range": "bytes=0-0"})
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return 200 <= r.status < 400
        except Exception:
            return False


def is_windows() -> bool:
    return os.name == "nt"


def _decode_subprocess_bytes(data: bytes) -> str:
    for enc in ("utf-8", "utf-16le", "cp932"):
        try:
            text = data.decode(enc).replace("\x00", "")
            if text or not data:
                return text
        except UnicodeDecodeError:
            continue
    return data.decode(errors="replace").replace("\x00", "")


def find_wsl_distro(requested: str | None) -> str:
    if not is_windows():
        return ""
    if shutil.which("wsl.exe") is None:
        raise ManagerError("WSL is required on Windows for APT probe/create. Install an Ubuntu WSL distribution first.")
    if requested:
        return requested
    cp = subprocess.run(["wsl.exe", "-l", "-q"], capture_output=True)
    raw = cp.stdout
    text = ""
    for enc in ("utf-16le", "utf-8", "cp932"):
        try:
            text = raw.decode(enc).replace("\x00", "")
            if text.strip():
                break
        except UnicodeDecodeError:
            continue
    distros = [x.strip() for x in text.splitlines() if x.strip()]
    if not distros:
        raise ManagerError("No WSL distribution found. Install Ubuntu in WSL.")
    for preferred in ("Ubuntu-26.04", "Ubuntu 26.04", "Ubuntu-24.04", "Ubuntu 24.04"):
        for d in distros:
            if preferred.lower() in d.lower():
                return d
    for d in distros:
        if "ubuntu" in d.lower():
            return d
    raise ManagerError(f"No Ubuntu WSL distribution found. Available: {', '.join(distros)}")


def win_to_wsl(path: pathlib.Path, distro: str) -> str:
    p = str(path.resolve())
    cp = subprocess.run(["wsl.exe", "-d", distro, "--exec", "wslpath", "-a", "-u", p], capture_output=True)
    stdout = _decode_subprocess_bytes(cp.stdout).strip()
    stderr = _decode_subprocess_bytes(cp.stderr).strip()
    if cp.returncode != 0 or not stdout:
        raise ManagerError(f"wslpath failed for {p}: {stderr or 'wslpath returned no output'}")
    lines = [line.strip() for line in stdout.splitlines() if line.strip()]
    if len(lines) != 1:
        raise ManagerError(f"wslpath returned unexpected output for {p}: {stdout!r}")
    return lines[0]


def _validate_wsl_worker(distro: str, worker: str) -> None:
    cp = subprocess.run(["wsl.exe", "-d", distro, "--exec", "test", "-f", worker], capture_output=True)
    if cp.returncode != 0:
        stderr = _decode_subprocess_bytes(cp.stderr).strip()
        raise ManagerError(f"WSL worker path is not a regular file: {worker}{f' ({stderr})' if stderr else ''}")


def run_worker(args: list[str], *, wsl_distro: str | None = None, capture: bool = False) -> subprocess.CompletedProcess[str]:
    if is_windows():
        distro = find_wsl_distro(wsl_distro)
        worker = win_to_wsl(WORKER, distro)
        _validate_wsl_worker(distro, worker)
        converted: list[str] = []
        path_flags = {"--from-state", "--out", "--state-out", "--bundle", "--registry"}
        prev = ""
        for a in args:
            converted.append(win_to_wsl(pathlib.Path(a), distro) if prev in path_flags else a)
            prev = a
        cmd = ["wsl.exe", "-d", distro, "--exec", "bash", worker, *converted]
    else:
        cmd = ["bash", str(WORKER), *args]
    cp = subprocess.run(cmd, text=True, capture_output=capture)
    if cp.returncode != 0:
        if capture:
            if cp.stdout: eprint(cp.stdout.rstrip())
            if cp.stderr: eprint(cp.stderr.rstrip())
        raise ManagerError(f"Worker failed with exit code {cp.returncode}")
    return cp


def probe_current(wsl_distro: str | None, series: dict[str, Any]) -> dict[str, str]:
    cp = run_worker([
        "probe-current",
        "--series-codename", str(series["codename"]),
        "--ubuntu-series", str(series["ubuntu_series"]),
        "--package", str(series.get("probe_package", "linux-generic")),
    ], wsl_distro=wsl_distro, capture=True)
    try:
        return json.loads(cp.stdout)
    except json.JSONDecodeError as exc:
        raise ManagerError(f"Could not parse APT probe output: {cp.stdout!r}") from exc


def point_token(point_release: str) -> str:
    return point_release.replace("/", "-")


def release_id_for(prefix: str, point_release: str, track: str, generation: str, revision: str) -> str:
    return f"{prefix}-{point_token(point_release)}-{track}-{generation}-{revision}"


def next_revision(bundles: list[BundleInfo], ubuntu_series: str, point_release: str) -> str:
    max_rev = 0
    for b in bundles:
        m = normalized_manifest(b.manifest)
        if m["ubuntu_series"] == ubuntu_series and m["point_release"] == point_release:
            max_rev = max(max_rev, revision_number(str(m.get("revision", ""))))
    return f"R{max_rev + 1:02d}"


def normalized_manifest(m: dict[str, Any]) -> dict[str, Any]:
    return {
        "release_id": m.get("release_id", "?"),
        "ubuntu_series": m.get("ubuntu_series", "?"),
        "series": m.get("series", "?"),
        "point_release": m.get("ubuntu_point_release", m.get("point_release", "-")),
        "track": m.get("kernel_track", "HWE" if m.get("hwe_generation") else "?"),
        "generation": m.get("kernel_generation", m.get("hwe_generation", "?")),
        "revision": m.get("revision", "?"),
        "candidate": m.get("kernel_meta_candidate_version", m.get("hwe_meta_candidate_version", "?")),
        "snapshot": m.get("snapshot_id", "?"),
        "status": m.get("status", "?"),
        "type": m.get("bundle_type", "STATE_TRANSITION" if m.get("from_state_id") else "?"),
    }


def is_standard_update_bundle(bundle: BundleInfo) -> bool:
    return str(bundle.manifest.get("bundle_type", "")) in {"BASELINE_ANCHOR", "CUMULATIVE_UPDATE_FROM_GA"}


def milestone_status(ms: dict[str, Any], offline: bool = False) -> str:
    status = str(ms.get("status", ""))
    url = ms.get("release_media_url")
    if status != "RELEASED" and url and not offline and http_exists(str(url)):
        return "RELEASED"
    return status


def find_milestone(catalog: dict[str, Any], target: str) -> dict[str, Any] | None:
    for ms in milestones(catalog):
        if ms["point_release"] == target or ms["release_id"] == target:
            return dict(ms)
    return None


def point_for_generation(catalog: dict[str, Any], ubuntu_series: str, generation: str, offline: bool) -> dict[str, Any] | None:
    matches = []
    for ms in milestones(catalog):
        if ms["ubuntu_series"] == ubuntu_series and str(ms["generation"]) == generation:
            x = dict(ms); x["status"] = milestone_status(x, offline); matches.append(x)
    if not matches:
        return None
    matches.sort(key=lambda x: point_index_value(str(x["point_release"]), ubuntu_series))
    return matches[-1]


def auto_snapshot() -> str:
    return (dt.datetime.now(dt.timezone.utc) - dt.timedelta(hours=24)).strftime("%Y%m%dT%H%M%SZ")


def _archive_bundle_exists(bundles: list[BundleInfo], release_id: str) -> bool:
    return any(str(b.manifest.get("release_id")) == release_id for b in bundles)


def cmd_list(ns: argparse.Namespace) -> int:
    releases = pathlib.Path(ns.releases).resolve()
    bundles = scan_bundles(releases)
    if not bundles:
        print(f"No bundle ZIP files found in: {releases}")
        return 0
    rows = []
    for b in sorted(bundles, key=lambda x: (version_tuple(str(normalized_manifest(x.manifest)["ubuntu_series"])), version_tuple(str(normalized_manifest(x.manifest)["point_release"])), revision_number(str(normalized_manifest(x.manifest)["revision"])))):
        m = normalized_manifest(b.manifest)
        rows.append([str(m["release_id"]), str(m["ubuntu_series"]), str(m["point_release"]), f"{m['track']}-{m['generation']}", str(m["revision"]), str(m["candidate"]), str(m["status"]), str(m["type"]), fmt_bytes(b.size), b.sha256[:12]])
    print_table(rows, ["Release ID", "Series", "Ubuntu", "Kernel", "Rev", "Meta candidate", "Status", "Type", "Size", "SHA256"])
    return 0


def cmd_check(ns: argparse.Namespace) -> int:
    catalog = load_catalog(pathlib.Path(ns.config).resolve())
    releases = pathlib.Path(ns.releases).resolve()
    bundles = scan_bundles(releases)
    existing_ids = {str(b.manifest.get("release_id")) for b in bundles if is_standard_update_bundle(b)}
    suggestions: list[str] = []

    for sraw in catalog["series_catalogs"]:
        s = dict(sraw)
        rows = []
        missing = []
        for raw in s["milestones"]:
            ms = dict(raw)
            status = milestone_status({**ms, "ubuntu_series": s["ubuntu_series"]}, ns.offline)
            required = status == "RELEASED"
            have = str(ms["release_id"]) in existing_ids
            result = "PRESENT" if have else ("MISSING" if required else "PENDING")
            rows.append([str(ms["point_release"]), f"{ms['track']}-{ms['generation']}", str(ms["revision"]), status, result])
            if required and not have: missing.append(ms)
        print(f"Ubuntu {s['ubuntu_series']} ({s.get('display_codename', s['codename'])}) canonical R01 coverage")
        print_table(rows, ["Ubuntu", "Kernel generation", "Rev", "Canonical state", "ZIP"])
        if missing:
            suggestions.append(f"Ubuntu {s['ubuntu_series']}: missing released R01 bundles: " + ", ".join(str(x["release_id"]) for x in missing))

        if not ns.offline:
            try:
                probe = probe_current(ns.wsl_distro, s)
                gen, candidate = str(probe["generation"]), str(probe["candidate"])
                point_ms = point_for_generation(catalog, str(s["ubuntu_series"]), gen, False)
                print(f"\nCurrent Ubuntu {s['ubuntu_series']} official repository probe")
                print(f"  {probe['package']} candidate : {candidate}")
                print(f"  Kernel generation             : {gen}")
                if point_ms:
                    point, track = str(point_ms["point_release"]), str(point_ms["track"])
                    print(f"  Managed point release         : {point} ({point_ms['status']})")
                    matching = [b for b in bundles if is_standard_update_bundle(b) and normalized_manifest(b.manifest)["ubuntu_series"] == str(s["ubuntu_series"]) and normalized_manifest(b.manifest)["point_release"] == point and normalized_manifest(b.manifest)["generation"] == gen and normalized_manifest(b.manifest)["candidate"] == candidate]
                    if matching:
                        print("  Matching kernel-meta ZIP       : " + ", ".join(str(b.manifest.get("release_id")) for b in matching))
                    else:
                        rev = next_revision(bundles, str(s["ubuntu_series"]), point)
                        rid = release_id_for(str(s["release_prefix"]), point, track, gen, rev)
                        print(f"  New ZIP candidate              : {rid}")
                        suggestions.append(f"Ubuntu {s['ubuntu_series']}: repository state {candidate} is not archived; suggested {rid}.")
                else:
                    print("  Managed point release         : unknown")
            except ManagerError as exc:
                eprint(f"WARNING: Ubuntu {s['ubuntu_series']} online APT probe unavailable: {exc}")
        print()

    print("Result")
    if suggestions:
        for item in suggestions: print(f"  - {item}")
        return 10
    print("  No missing released R01 bundle or unarchived repository state was detected.")
    return 0


def _create_one_archive(*, ns: argparse.Namespace, releases: pathlib.Path, bundles: list[BundleInfo], ms: dict[str, Any], rev: str, snapshot: str, expected_candidate: str | None = None) -> None:
    if not re.fullmatch(r"R\d+", rev): raise ManagerError("Revision must look like R01, R02, ...")
    rev = f"R{int(rev[1:]):02d}"
    if not re.fullmatch(r"\d{8}T\d{6}Z", snapshot): raise ManagerError("Snapshot must be YYYYMMDDTHHMMSSZ")
    rid = release_id_for(str(ms["release_prefix"]), str(ms["point_release"]), str(ms["track"]), str(ms["generation"]), rev)
    out_zip = releases / f"{rid}.zip"
    if out_zip.exists() and not ns.force: raise ManagerError(f"Bundle already exists: {out_zip}")
    args = [
        "build-cumulative",
        "--series-codename", str(ms["series_codename"]),
        "--ubuntu-series", str(ms["ubuntu_series"]),
        "--release-prefix", str(ms["release_prefix"]),
        "--track", str(ms["track"]), "--generation", str(ms["generation"]), "--revision", rev,
        "--point-release", str(ms["point_release"]), "--point-release-status", str(ms.get("status", "CANDIDATE")),
        "--meta-package", str(ms["meta_package"]), "--snapshot", snapshot,
        "--baseline-snapshot", str(ms["baseline_snapshot_id"]), "--baseline-meta-package", str(ms["baseline_meta_package"]),
        "--baseline-point-release", str(ms["baseline_point_release"]), "--out", str(releases),
    ]
    roots = ns.package_root or ["ubuntu-minimal", "ubuntu-standard", "ubuntu-desktop"]
    for root in roots: args += ["--package-root", root]
    if expected_candidate: args += ["--expected-candidate", expected_candidate]
    if ns.force: args.append("--force")
    is_anchor = str(ms["point_release"]) == str(ms["baseline_point_release"]) and str(ms["track"]) == "GA" and rev == "R01" and snapshot == str(ms["baseline_snapshot_id"])
    print(f"\nCreating {rid}")
    print(f"  Ubuntu series        : {ms['ubuntu_series']} ({ms['display_codename']})")
    print("  Mode                 : BASELINE_ANCHOR" if is_anchor else "  Mode                 : CUMULATIVE_UPDATE_FROM_GA")
    print(f"  Ubuntu point release : {ms['point_release']}")
    print(f"  Kernel track/gen     : {ms['track']} {ms['generation']}")
    print(f"  Target snapshot      : {snapshot}")
    print(f"  Series baseline      : {ms['baseline_point_release']} @ {ms['baseline_snapshot_id']}")
    print("  Packages             : none (GA ISO is the series baseline OS)" if is_anchor else f"  Content              : only packages added/changed from the {ms['baseline_point_release']} GA baseline")
    run_worker(args, wsl_distro=ns.wsl_distro, capture=False)
    if out_zip.exists() and not ns.force:
        newb = read_bundle(out_zip); newsha = str(newb.manifest.get("target_state_sha256", ""))
        if newsha:
            for old in bundles:
                om = normalized_manifest(old.manifest)
                if om["ubuntu_series"] == str(ms["ubuntu_series"]) and om["point_release"] == str(ms["point_release"]) and om["track"] == str(ms["track"]) and om["generation"] == str(ms["generation"]) and str(old.manifest.get("target_state_sha256", "")) == newsha:
                    out_zip.unlink(missing_ok=True); out_zip.with_suffix(out_zip.suffix + ".sha256").unlink(missing_ok=True)
                    raise ManagerError(f"Target package state is identical to {old.manifest.get('release_id')}; a new Revision is not required.")


def _create_transition(ns: argparse.Namespace, target: str) -> int:
    # Keep legacy exact-state mode, now series-aware.
    catalog = load_catalog(pathlib.Path(ns.config).resolve())
    releases = pathlib.Path(ns.releases).resolve(); releases.mkdir(parents=True, exist_ok=True)
    from_state = pathlib.Path(ns.from_state).resolve()
    if not from_state.exists(): raise ManagerError(f"FROM_STATE not found: {from_state}")
    if target == "current":
        s = series_catalog(catalog, ns.series)
        probe = probe_current(ns.wsl_distro, s)
        gen, cand = str(probe["generation"]), str(probe["candidate"])
        ms = point_for_generation(catalog, str(s["ubuntu_series"]), gen, False)
        if ms is None: raise ManagerError(f"Current repository generation {gen} is not mapped for Ubuntu {s['ubuntu_series']}")
        ms["snapshot_id"] = ns.snapshot or auto_snapshot(); ms["revision"] = ns.revision or next_revision(scan_bundles(releases), str(s["ubuntu_series"]), str(ms["point_release"])); expected = cand
    else:
        ms = find_milestone(catalog, target)
        if ms is None: raise ManagerError(f"Unknown target {target!r}")
        status = milestone_status(ms, ns.offline)
        if status != "RELEASED" and not ns.allow_pending: raise ManagerError(f"{ms['point_release']} is not a confirmed final point release. Use --allow-pending.")
        ms["status"] = status; ms["snapshot_id"] = ns.snapshot or ms.get("snapshot_id") or auto_snapshot(); ms["revision"] = ns.revision or ms["revision"]; expected = None
    rev = f"R{int(str(ms['revision'])[1:]):02d}"
    rid = release_id_for(str(ms["release_prefix"]), str(ms["point_release"]), str(ms["track"]), str(ms["generation"]), rev)
    args = ["build", "--from-state", str(from_state), "--series-codename", str(ms["series_codename"]), "--ubuntu-series", str(ms["ubuntu_series"]), "--release-prefix", str(ms["release_prefix"]), "--track", str(ms["track"]), "--generation", str(ms["generation"]), "--revision", rev, "--point-release", str(ms["point_release"]), "--point-release-status", str(ms.get("status", "CANDIDATE")), "--meta-package", str(ms["meta_package"]), "--snapshot", str(ms["snapshot_id"]), "--out", str(releases)]
    if expected: args += ["--expected-candidate", expected]
    if ns.force: args.append("--force")
    print(f"Creating {rid} (STATE_TRANSITION)")
    run_worker(args, wsl_distro=ns.wsl_distro, capture=False)
    return 0


def cmd_create(ns: argparse.Namespace) -> int:
    if ns.from_state:
        if not ns.target: raise ManagerError("--from-state transition mode requires --target")
        return _create_transition(ns, ns.target)
    if not ns.target and (ns.snapshot or ns.revision): raise ManagerError("--snapshot and --revision require an explicit --target")
    catalog = load_catalog(pathlib.Path(ns.config).resolve())
    releases = pathlib.Path(ns.releases).resolve(); releases.mkdir(parents=True, exist_ok=True)
    bundles = scan_bundles(releases)
    targets: list[dict[str, Any]] = []

    if ns.target == "current":
        s = series_catalog(catalog, ns.series)
        if ns.offline: raise ManagerError("target=current requires online APT probing")
        probe = probe_current(ns.wsl_distro, s); gen, cand = str(probe["generation"]), str(probe["candidate"])
        ms = point_for_generation(catalog, str(s["ubuntu_series"]), gen, False)
        if ms is None: raise ManagerError(f"Current repository generation {gen} is not mapped for Ubuntu {s['ubuntu_series']}")
        if str(ms["status"]) != "RELEASED" and not ns.allow_pending: raise ManagerError(f"Current repository maps to {ms['point_release']} ({ms['status']}); use --allow-pending")
        point = str(ms["point_release"]); rev = ns.revision or next_revision(bundles, str(s["ubuntu_series"]), point)
        ms["revision"] = rev; ms["release_id"] = release_id_for(str(s["release_prefix"]), point, str(ms["track"]), gen, rev); ms["snapshot_id"] = ns.snapshot or auto_snapshot(); ms["expected_candidate"] = cand; targets.append(ms)
    elif ns.target:
        ms = find_milestone(catalog, ns.target)
        if ms is None: raise ManagerError(f"Unknown target {ns.target!r}. Supported examples: 24.04.4, 26.04, 26.04.1, release ID, or current.")
        status = milestone_status(ms, ns.offline)
        if status != "RELEASED" and not ns.allow_pending: raise ManagerError(f"{ms['point_release']} is not a confirmed final point release. Use --allow-pending to archive it explicitly.")
        ms["status"] = status; point = str(ms["point_release"])
        canonical_exists = _archive_bundle_exists(bundles, str(ms["release_id"]))
        if ns.revision: rev = ns.revision
        elif ns.snapshot: rev = next_revision(bundles, str(ms["ubuntu_series"]), point)
        elif canonical_exists and not ns.force:
            print(f"No ZIP needs to be created: canonical {ms['release_id']} already exists.")
            print("To create a later Revision, supply --snapshot (and optionally --revision).")
            return 0
        else: rev = str(ms["revision"])
        ms["revision"] = rev; ms["release_id"] = release_id_for(str(ms["release_prefix"]), point, str(ms["track"]), str(ms["generation"]), rev)
        if ns.snapshot: ms["snapshot_id"] = ns.snapshot
        elif revision_number(rev) > 1: raise ManagerError(f"{point} {rev} is a maintenance Revision. Specify --snapshot YYYYMMDDTHHMMSSZ.")
        targets.append(ms)
    else:
        existing = {str(b.manifest.get("release_id")) for b in bundles if is_standard_update_bundle(b)}
        for ms0 in milestones(catalog):
            ms = dict(ms0); status = milestone_status(ms, ns.offline); ms["status"] = status
            if status == "RELEASED" and (str(ms["release_id"]) not in existing or ns.force): targets.append(ms)
            elif ns.include_pending and status != "RELEASED" and (str(ms["release_id"]) not in existing or ns.force): targets.append(ms)

    if not targets:
        print("No ZIP needs to be created for the selected scope."); return 0
    print("ZIP creation plan")
    rows = [[str(ms["ubuntu_series"]), str(ms["point_release"]), f"{ms['track']}-{ms['generation']}", str(ms["revision"]), str(ms.get("status", "?")), str(ms.get("snapshot_id") or "AUTO"), str(ms["release_id"])] for ms in targets]
    print_table(rows, ["Series", "Ubuntu", "Kernel", "Rev", "State", "Snapshot", "ZIP ID"])
    print("\nStorage model")
    print("  One independent GA baseline per LTS series (24.04 Noble, 26.04 Resolute)")
    print("  ZIP payload: only .deb packages added/changed from that series' GA baseline")
    print("  Cross-LTS apply (24.04 -> 26.04) is intentionally refused")

    created = 0; failures = []
    for ms in targets:
        try:
            snapshot = str(ms.get("snapshot_id") or auto_snapshot())
            _create_one_archive(ns=ns, releases=releases, bundles=bundles, ms=ms, rev=str(ms["revision"]), snapshot=snapshot, expected_candidate=str(ms.get("expected_candidate")) if ms.get("expected_candidate") else None)
            created += 1; bundles = scan_bundles(releases)
        except ManagerError as exc:
            failures.append(f"{ms.get('release_id')}: {exc}")
            if ns.target is not None and not ns.keep_going: raise
            eprint(f"WARNING: {failures[-1]}")
    print(f"\nCreated {created} ZIP bundle(s).")
    if failures:
        print(f"Failed {len(failures)} target(s):")
        for item in failures: print(f"  - {item}")
        return 11
    return 0


def cmd_capture(ns: argparse.Namespace) -> int:
    out = pathlib.Path(ns.out).resolve(); out.mkdir(parents=True, exist_ok=True)
    args = ["capture", "--state-id", ns.state_id, "--state-out", str(out)]
    if ns.iso_sha256: args += ["--iso-sha256", ns.iso_sha256]
    run_worker(args, wsl_distro=ns.wsl_distro, capture=False); return 0


def cmd_apply(ns: argparse.Namespace) -> int:
    bundle = pathlib.Path(ns.bundle).resolve()
    if is_windows(): raise ManagerError("apply must be run on the target Ubuntu machine, not on Windows/WSL management host")
    args = ["apply", "--bundle", str(bundle)]
    if ns.yes: args.append("--yes")
    run_worker(args, capture=False); return 0


def cmd_register(ns: argparse.Namespace) -> int:
    registry_path = pathlib.Path(ns.registry).resolve(); bundle = read_bundle(pathlib.Path(ns.bundle).resolve()); m = normalized_manifest(bundle.manifest)
    reg = load_json(registry_path) if registry_path.exists() else {"schema": 4, "management_key": ["ubuntu_series", "point_release", "generation", "revision"], "series": {}, "releases": []}
    entry = {"release_id":m["release_id"],"ubuntu_series":m["ubuntu_series"],"series_codename":m["series"],"point_release":m["point_release"],"track":m["track"],"generation":m["generation"],"revision":m["revision"],"snapshot_id":m["snapshot"],"kernel_meta_candidate_version":m["candidate"],"target_state_sha256":bundle.manifest.get("target_state_sha256"),"delta_manifest_sha256":bundle.manifest.get("delta_manifest_sha256"),"package_count":bundle.manifest.get("package_count"),"package_bytes":bundle.manifest.get("package_bytes"),"bundle_filename":bundle.path.name,"bundle_sha256":bundle.sha256,"status":ns.status,"registered_utc":dt.datetime.now(dt.timezone.utc).isoformat()}
    releases = reg.setdefault("releases", []); old = next((x for x in releases if x.get("release_id") == entry["release_id"]), None)
    if old:
        if old.get("bundle_sha256") not in (None, bundle.sha256) and not ns.force: raise ManagerError("Release ID exists with a different ZIP SHA256. Use --force only after investigating.")
        hist = old.setdefault("status_history", [])
        if old.get("status") != ns.status: hist.append({"from":old.get("status"),"to":ns.status,"changed_utc":entry["registered_utc"]})
        old.update(entry)
    else:
        entry["status_history"]=[{"from":None,"to":ns.status,"changed_utc":entry["registered_utc"]}]; releases.append(entry)
    releases.sort(key=lambda x:(version_tuple(str(x.get("ubuntu_series",""))),version_tuple(str(x.get("point_release",""))),revision_number(str(x.get("revision","")))))
    save_json(registry_path, reg); print(f"Registered {entry['release_id']} as {ns.status}"); print(f"SHA256 {bundle.sha256}"); return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="hwe-manager", description="Ubuntu 24.04/26.04 GA/HWE Generation + Revision offline bundle manager")
    version_file = ROOT / "VERSION"; version = version_file.read_text(encoding="utf-8").strip() if version_file.exists() else "unknown"
    p.add_argument("--version", action="version", version=f"%(prog)s {version}")
    p.add_argument("--config", default=str(DEFAULT_CONFIG), help="milestones.json path")
    p.add_argument("--wsl-distro", default=None, help="Windows only: Ubuntu WSL distro name (default: auto-detect)")
    p.add_argument("--series", default="24.04", choices=["24.04","26.04"], help="series used by --target current (default: 24.04)")
    sub = p.add_subparsers(dest="command", required=True)
    q=sub.add_parser("check",help="check whether new/missing ZIP targets exist across managed LTS series"); q.add_argument("--releases",default=str(DEFAULT_RELEASES)); q.add_argument("--offline",action="store_true"); q.set_defaults(func=cmd_check)
    q=sub.add_parser("list",help="list currently created ZIP bundles"); q.add_argument("--releases",default=str(DEFAULT_RELEASES)); q.set_defaults(func=cmd_list)
    q=sub.add_parser("create",help="create independent cumulative-delta ZIPs from each LTS series GA baseline"); q.add_argument("--target",help="24.04.x, 26.04.x, release ID, or current; omit to create all missing released milestones"); q.add_argument("--from-state",help="advanced exact machine-state transition mode"); q.add_argument("--releases",default=str(DEFAULT_RELEASES)); q.add_argument("--snapshot"); q.add_argument("--revision"); q.add_argument("--package-root",action="append"); q.add_argument("--allow-pending",action="store_true"); q.add_argument("--include-pending",action="store_true"); q.add_argument("--offline",action="store_true"); q.add_argument("--keep-going",action="store_true"); q.add_argument("--force",action="store_true"); q.set_defaults(func=cmd_create)
    q=sub.add_parser("capture",help="capture current Ubuntu package state"); q.add_argument("--state-id",required=True); q.add_argument("--out",default=str(DEFAULT_STATES)); q.add_argument("--iso-sha256"); q.set_defaults(func=cmd_capture)
    q=sub.add_parser("apply",help="simulate/apply a bundle on an Ubuntu target"); q.add_argument("--bundle",required=True); q.add_argument("--yes",action="store_true"); q.set_defaults(func=cmd_apply)
    q=sub.add_parser("register",help="register/update bundle approval status"); q.add_argument("--bundle",required=True); q.add_argument("--registry",default=str(DEFAULT_REGISTRY)); q.add_argument("--status",required=True,choices=["CANDIDATE","VALIDATED","APPROVED","RETIRED","REVOKED"]); q.add_argument("--force",action="store_true"); q.set_defaults(func=cmd_register)
    return p


def main() -> int:
    ns = build_parser().parse_args()
    try: return int(ns.func(ns))
    except ManagerError as exc: eprint(f"ERROR: {exc}"); return 2
    except KeyboardInterrupt: eprint("Interrupted"); return 130

if __name__ == "__main__": raise SystemExit(main())
