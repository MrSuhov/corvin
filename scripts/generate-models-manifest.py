#!/usr/bin/env python3
"""Generate models.json — the remote model catalogue served to Corvin clients.

`Shared/Resources/ModelCatalog.json` is the source of truth for *which* models
exist and how they are described; this script checks it and enriches each entry
with the exact byte size and sha256 pulled from the hosting repository's LFS
metadata, so integrity data never has to be maintained by hand.

    ./scripts/generate-models-manifest.py                 # writes build/models.json
    ./scripts/generate-models-manifest.py --out /tmp/m.json

Adding a model means adding it to that file on `main`: CI publishes it and
clients pick it up without an app release, provided their transcribe.cpp is at
least the `engine` the entry names. The app also bundles the file as its offline
fallback, which is allowed to lag behind the manifest.

*Which file* a listed model is comes from upstream. The published manifest is
the baseline: a file whose sha256 is unchanged on `main` keeps its entry, and a
replaced one moves to the new commit if its structure is the one the shipped
apps already load (`model_formats.py`). Otherwise the published version stays,
the model is reported as held and the exit code is 3 — the manifest is written
all the same. `.github/workflows/models-manifest.yml` runs this daily.

`scripts/models-pins.json` ({"<model or diarization id>": "<commit>"}) takes
exactly that commit, unchecked: to accept a held version, to roll back a bad
one, or to stay on the current one.
"""

import argparse
import hashlib
import json
import re
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import model_formats as formats  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent
CATALOGUE = REPO_ROOT / "Shared/Resources/ModelCatalog.json"
STRINGS = REPO_ROOT / "Shared/Resources/en.lproj/Localizable.strings"
SCHEMA_VERSION = 1

DEFAULT_MIN_APP_VERSION = "1.3.0"
# The transcribe.cpp in the apps that choose models by app version. Nothing to
# add here: since 1.5.14 an app compares `engine` with the library it carries.
APP_ENGINES = [("1.5.4", [0, 2, 4]), ("1.5.13", [0, 6, 0])]
ENGINE_AWARE_APP_VERSION = "1.5.14"

PINS_FILE = REPO_ROOT / "scripts/models-pins.json"
PUBLISHED_URL = "https://hyperstack.ru/corvin/models.json"
EXIT_HELD = 3


class Held(Exception):
    """The upstream version must not be published without a person deciding."""


class NotFound(Exception):
    pass


class Hub:
    """The few Hugging Face reads this script needs. Replaced by a fake in tests."""

    ATTEMPTS = 3
    BASE = "https://huggingface.co"

    def __init__(self):
        self._heads, self._trees = {}, {}

    def get(self, url: str, byte_count: int = None) -> bytes:
        """The body, or its first `byte_count` bytes. Retries what may pass."""
        request = urllib.request.Request(url)
        if byte_count:
            request.add_header("Range", f"bytes=0-{byte_count - 1}")
        for attempt in range(1, self.ATTEMPTS + 1):
            try:
                with urllib.request.urlopen(request, timeout=120) as r:
                    return r.read(byte_count) if byte_count else r.read()
            except urllib.error.HTTPError as e:
                if e.code == 404:
                    raise NotFound(url) from e
                if (e.code < 500 and e.code != 429) or attempt == self.ATTEMPTS:
                    sys.exit(f"{url}: HTTP {e.code}")
            except OSError as e:  # URLError, timeouts, resets
                if attempt == self.ATTEMPTS:
                    sys.exit(f"{url}: {e}")
            time.sleep(5 * attempt)

    def head(self, repo: str) -> str:
        """Commit `main` points at now."""
        if repo not in self._heads:
            self._heads[repo] = json.loads(self.get(f"{self.BASE}/api/models/{repo}/revision/main"))["sha"]
        return self._heads[repo]

    def tree(self, repo: str, rev: str) -> dict:
        """path -> {"size", "sha256" (None unless LFS)} for every file at `rev`."""
        if (repo, rev) not in self._trees:
            print(f"  reading {repo}@{rev[:7]}…")
            listing = json.loads(self.get(f"{self.BASE}/api/models/{repo}/tree/{rev}?recursive=true"))
            self._trees[(repo, rev)] = {
                e["path"]: {"size": e["size"], "sha256": (e.get("lfs") or {}).get("oid")}
                for e in listing if e["type"] == "file"
            }
        return self._trees[(repo, rev)]

    def url(self, repo: str, rev: str, path: str) -> str:
        return f"{self.BASE}/{repo}/resolve/{rev}/{path}"


REQUIRED = {"id": str, "name": str, "size": str, "ramRequired": str, "quality": str,
            "speed": str, "downloadURL": str, "recommended": bool, "tier": str}
OPTIONAL = {"chipRequirement": str, "family": str, "languages": list, "engine": str}


def load_catalogue(path: Path = CATALOGUE) -> list:
    """The entries of ModelCatalog.json, refused as a whole if one is wrong: a
    client cannot tell a typo from a model it should offer."""
    data = json.loads(path.read_text())
    if data.get("schemaVersion") != SCHEMA_VERSION or not data.get("models"):
        sys.exit(f"{path.name}: not a catalogue of schema {SCHEMA_VERSION}")
    strings = STRINGS.read_text()
    problems, seen = [], set()
    for m in data["models"]:
        def bad(what):
            problems.append(f"{m.get('id', '?')}: {what}")
        for key, kind in REQUIRED.items():
            if not isinstance(m.get(key), kind) or m[key] == "":
                bad(f"{key} is missing or not a {kind.__name__}")
        for key in m.keys() - REQUIRED.keys():
            if key not in OPTIONAL:
                bad(f"unknown field {key}")
            elif not isinstance(m[key], OPTIONAL[key]) or not m[key]:
                bad(f"{key} is empty or not a {OPTIONAL[key].__name__}")
        if m.get("id") in seen:
            bad("listed twice")
        seen.add(m.get("id"))
        if repo_and_path(str(m.get("downloadURL")))[0] is None:
            bad("downloadURL is not a Hugging Face resolve URL")
        if not re.fullmatch(r"[0-9.]+ (MB|GB)", str(m.get("size"))):
            bad("size must read like '255 MB'")
        if m.get("tier") not in ("free", "pro"):
            bad("tier must be free or pro")
        if m.get("chipRequirement") not in (None, "applesilicon", "intel"):
            bad("chipRequirement must be applesilicon or intel")
        if f'"{m.get("quality")}" =' not in strings:
            bad("quality is not a key of Localizable.strings")
        if m.get("family", "whisper") == "whisper":
            if "engine" in m:
                bad("whisper models take no engine")
        else:
            if not re.fullmatch(r"\d+\.\d+\.\d+", str(m.get("engine"))):
                bad("engine must name the oldest transcribe.cpp that loads it, like 0.6.0")
            if "languages" not in m:
                bad("languages are required for a model that is not whisper")
    if problems:
        sys.exit(f"{path.name}:\n  " + "\n  ".join(problems))
    # The clients that wrote `chipRequirement: null` into their cache expect it.
    return [{"chipRequirement": None} | m for m in data["models"]]


def min_app_version(entry: dict) -> str:
    """For clients before 1.5.14, which do not read `engine`. They know GigaAM
    as the only other family and drop the rest by name."""
    if entry.get("family", "whisper") == "whisper":
        return DEFAULT_MIN_APP_VERSION
    engine = [int(n) for n in entry["engine"].split(".")]
    for app, carried in APP_ENGINES:
        if engine <= carried:
            return app
    return ENGINE_AWARE_APP_VERSION


def repo_and_path(url: str):
    """https://huggingface.co/<owner>/<repo>/resolve/<rev>/<path> -> (owner/repo, rev, path)"""
    m = re.match(r"https://huggingface\.co/([^/]+/[^/]+)/resolve/([^/]+)/(.+)$", url)
    return m.groups() if m else (None, None, None)


def is_commit(rev: str) -> bool:
    return re.fullmatch(r"[0-9a-f]{40}", rev or "") is not None


def size_label(label: str, size: int) -> str:
    """The hand-written label while it still describes the file."""
    number, unit = label.split()
    power = {"MB": 2, "GB": 3}[unit]
    if any(abs(float(number) * base ** power / size - 1) < 0.05 for base in (1000, 1024)):
        return label
    return f"{size / 1e9:.1f} GB" if size >= 1e9 else f"{size / 1e6:.0f} MB"


def structure(hub, family: str, url: str, size: int) -> dict:
    if family == "whisper":
        return formats.whisper_structure(hub.get(url, formats.WHISPER_HEAD_BYTES), size)
    byte_count = 2 * 1024 * 1024
    while True:
        try:
            return formats.gguf_structure(hub.get(url, byte_count))
        except EOFError:
            byte_count *= 4
            if byte_count > 128 * 1024 * 1024:
                raise formats.FormatError("GGUF header does not end") from None


def check_structure(old: dict, new: dict):
    changed = formats.differences(old, new)
    if changed:
        more = f" and {len(changed) - 5} more" if len(changed) > 5 else ""
        raise Held("structure changed: " + ", ".join(changed[:5]) + more)


def resolve_model(entry: dict, baseline: dict, pin: str, hub) -> dict:
    """`entry` from the catalogue with the file it stands for: URL, sha256 and size.
    Raises Held when `baseline` (the published entry) has to stay."""
    repo, listed_rev, path = repo_and_path(entry["downloadURL"])
    if repo is None:
        sys.exit(f"{entry['id']}: not a Hugging Face resolve URL")
    family = entry.get("family", "whisper")

    def at(rev):
        meta = hub.tree(repo, rev).get(path)
        if meta is None or not meta["sha256"]:
            raise NotFound(f"{path} not found in {repo}@{rev[:7]}")
        return entry | {
            "size": size_label(entry["size"], meta["size"]),
            "downloadURL": hub.url(repo, rev, path),
            "sha256": meta["sha256"],
            "sizeBytes": meta["size"],
            "minAppVersion": min_app_version(entry),
        }

    if pin:
        return at(pin)

    published_repo, published_rev, published_path = repo_and_path((baseline or {}).get("downloadURL", ""))
    if (published_repo, published_path) != (repo, path):
        # A new model, or one pointed at another file by hand in the catalogue.
        return at(listed_rev if is_commit(listed_rev) else hub.head(repo))

    try:
        latest = at(hub.head(repo))
    except NotFound as e:
        raise Held(f"gone upstream: {e}") from e
    if latest["sha256"] == baseline["sha256"]:
        # Other files moved on, this one did not: keep the URL, so a commit to
        # the README is not a new manifest. A URL on `main` is pinned once.
        return latest | {"downloadURL": baseline["downloadURL"]} if is_commit(published_rev) else latest

    if not is_commit(published_rev):
        raise Held("replaced upstream while published from a branch: nothing to compare with")
    try:
        check_structure(structure(hub, family, baseline["downloadURL"], baseline["sizeBytes"]),
                        structure(hub, family, latest["downloadURL"], latest["sizeBytes"]))
    except formats.FormatError as e:
        raise Held(str(e)) from e
    print(f"  UPDATED {entry['id']}: {baseline['sha256'][:12]} -> {latest['sha256'][:12]}")
    return latest


def build(listed: list, baseline: dict, pins: dict, hub, diarization_specs: list):
    """(models, diarization, held) — held is a list of (id, reason)."""
    published = {m["id"]: m for m in baseline.get("models", [])}
    published_sets = baseline.get("diarization", [])
    known = {m["id"] for m in listed} | {s["id"] for s in diarization_specs}
    if pins.keys() - known:
        sys.exit(f"models-pins.json names unknown models: {', '.join(sorted(pins.keys() - known))}")

    models, diarization, held = [], [], []
    for entry in listed:
        try:
            models.append(resolve_model(entry, published.get(entry["id"]), pins.get(entry["id"]), hub))
        except Held as e:
            held.append((entry["id"], str(e)))
            models.append(published[entry["id"]])
    for spec in diarization_specs:
        old = next((e for e in published_sets if e["id"].startswith(spec["id"] + "-")), None)
        try:
            diarization.append(resolve_diarization(spec, old, pins.get(spec["id"]), hub))
        except Held as e:
            held.append((spec["id"], str(e)))
            diarization.append(old)
    return models, diarization, held


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=str(REPO_ROOT / "build/models.json"))
    ap.add_argument("--baseline", default=PUBLISHED_URL,
                    help="published manifest to update: URL, file, or 'none' to start over")
    args = ap.parse_args()

    hub = Hub()
    listed = load_catalogue()
    print(f"{len(listed)} models in {CATALOGUE.name}")
    # An unreachable baseline is fatal: without it every upstream change would
    # look like a new model and skip the structure check.
    if args.baseline == "none":
        baseline = {}
    elif args.baseline.startswith("https://"):
        baseline = json.loads(hub.get(args.baseline))
    else:
        baseline = json.loads(Path(args.baseline).read_text())

    try:
        models, diarization, held = build(listed, baseline, json.loads(PINS_FILE.read_text()),
                                          hub, DIARIZATION_ENTRIES)
    except NotFound as e:
        sys.exit(f"refusing to emit a manifest with unverifiable models: {e}")

    manifest = {
        "schemaVersion": SCHEMA_VERSION,
        "generatedAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "models": models,
        # Ignored by clients that predate it (JSONDecoder skips unknown keys),
        # so schemaVersion stays 1.
        "diarization": diarization,
    }

    out = Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n")
    total = sum(m["sizeBytes"] for m in models)
    print(f"wrote {out} — {len(models)} models, {total/2**30:.1f} GiB catalogued, "
          "diarization " + ", ".join(f"{d['id']} ({d['sizeBytes']/2**20:.1f} MiB)" for d in diarization))
    for model_id, why in held:
        print(f"HELD {model_id}: {why}. The published version stays; decide in scripts/models-pins.json",
              file=sys.stderr)
    if held:
        sys.exit(EXIT_HELD)


# --- Speaker diarization models (macOS, corvin-diarize) ----------------------
#
# A directory of CoreML bundles rather than one file, so an entry lists every
# file. URLs are pinned to the revision, never `main`: clients only move to new
# models when a manifest naming them is published.

# Every entry stays published: a client takes the last one whose helperAPI its
# bundled corvin-diarize reads, so 1.5.0–1.5.2 keep getting pyannote while newer
# builds move to Nemotron. Append new entries; never edit a published one.
#
# `revision` is where an entry starts; a `tracked` one then follows upstream as
# the models above do. The others are frozen.
#
# `strip` is a repo-path prefix dropped from local paths that have it —
# corvin-diarize reads one flat directory, the repo keeps presets in
# subdirectories next to shared root files.
DIARIZATION_ENTRIES = [
    {
        "id": "fluid-offline",
        "repo": "FluidInference/speaker-diarization-coreml",
        "revision": "1ed7a662fdc7109e36d822db793ee6eebdaf8594",
        "paths": ["Segmentation.mlmodelc", "FBank.mlmodelc", "Embedding.mlmodelc",
                  "PldaRho.mlmodelc", "plda-parameters.json"],
        "strip": "",
        "helperAPI": 1,
        "minAppVersion": "1.5.0",
    },
    {
        # NVIDIA Nemotron 3 Diarization, `offline` preset (30 s context).
        "id": "nemotron3-offline",
        "repo": "FluidInference/nemotron-3-diarization-coreml",
        "revision": "1b0b133f6f8820292010afd776d8f9fbc9fca17e",
        "paths": ["monolithic/v2/Nemotron3Diarizer_offline.mlmodelc", "learnable_sil_emb.bin"],
        "strip": "monolithic/v2/",
        "helperAPI": 2,
        "minAppVersion": "1.5.3",
        "tracked": True,
    },
]


def resolve_diarization(spec: dict, baseline: dict, pin: str, hub) -> dict:
    if pin:
        return diarization_entry(spec, pin, hub)
    if baseline is None:
        return diarization_entry(spec, spec["revision"], hub)
    if not spec.get("tracked"):
        return baseline
    head = hub.head(spec["repo"])
    if head == baseline["revision"]:
        return baseline
    try:
        latest = diarization_entry(spec, head, hub)
    except NotFound as e:
        raise Held(f"gone upstream: {e}") from e

    old = {f["path"]: f for f in baseline["files"]}
    new = {f["path"]: f for f in latest["files"]}
    if {p: f["sha256"] for p, f in old.items()} == {p: f["sha256"] for p, f in new.items()}:
        return baseline
    if old.keys() != new.keys():
        raise Held("file list changed: " + ", ".join(sorted(old.keys() ^ new.keys())))
    try:
        for path in old:
            if old[path]["sha256"] == new[path]["sha256"]:
                continue
            if path.endswith("model.mil"):
                check_structure(*(formats.mil_signature(hub.get(f[path]["url"]).decode())
                                  for f in (old, new)))
            elif ".mlmodelc/" not in path and old[path]["sizeBytes"] != new[path]["sizeBytes"]:
                # A raw table corvin-diarize reads itself, with a fixed shape.
                raise Held(f"{path} changed size")
    except formats.FormatError as e:
        raise Held(str(e)) from e
    print(f"  UPDATED {spec['id']}: {baseline['revision'][:7]} -> {head[:7]}")
    return latest


def diarization_entry(spec: dict, revision: str, hub) -> dict:
    """Files of one entry with sha256 and size. LFS files carry their sha256
    in the tree listing; the rest (small) are downloaded and hashed."""
    repo = spec["repo"]
    tree = hub.tree(repo, revision)
    files = []
    for wanted in spec["paths"]:
        matching = {p: m for p, m in tree.items() if p == wanted or p.startswith(wanted + "/")}
        if not matching:
            raise NotFound(f"{wanted} not found in {repo}@{revision[:7]}")
        for path, meta in matching.items():
            url = hub.url(repo, revision, path)
            sha = meta["sha256"]
            if not sha:
                body = hub.get(url)
                if len(body) != meta["size"]:
                    sys.exit(f"diarization: {path} size {len(body)} != listed {meta['size']}")
                sha = hashlib.sha256(body).hexdigest()
            files.append({"path": path.removeprefix(spec["strip"]), "url": url,
                          "sha256": sha, "sizeBytes": meta["size"]})

    return {
        "id": f"{spec['id']}-{revision[:7]}",
        "revision": revision,
        "minAppVersion": spec["minAppVersion"],
        "helperAPI": spec["helperAPI"],
        "sizeBytes": sum(f["sizeBytes"] for f in files),
        "files": files,
    }


if __name__ == "__main__":
    main()
