#!/usr/bin/env python3
"""No network: the hub is a dict of commits. Run: python3 scripts/tests/test_models_manifest.py"""

import hashlib
import importlib.util
import json
import struct
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "generate-models-manifest.py"
spec = importlib.util.spec_from_file_location("manifest", SCRIPT)
manifest = importlib.util.module_from_spec(spec)
spec.loader.exec_module(manifest)

OLD, NEW = "a" * 40, "b" * 40


def ggml(weights: bytes, layers: int = 4) -> bytes:
    return (struct.pack("<12I", 0x67676D6C, 51865, 1500, 384, 6, layers, 448, 384, 6, 4, 80, 1)
            + struct.pack("<2I", 80, 201) + bytes(80 * 201 * 4) + struct.pack("<I", 50257) + weights)


def gguf(weights: bytes, name: str = "m", tensor: str = "enc.w", rate: int = 16000) -> bytes:
    def s(text): return struct.pack("<Q", len(text)) + text.encode()
    return (b"GGUF" + struct.pack("<IQQ", 3, 1, 3)
            + s("general.name") + struct.pack("<I", 8) + s(name)
            + s("audio.rate") + struct.pack("<II", 4, rate)
            + s("tokens") + struct.pack("<IIQ", 9, 8, 2) + s("a") + s("b")
            + s(tensor) + struct.pack("<IQQIQ", 2, 8, 4, 0, 0) + weights)


def mil(body: str, inputs: str = "tensor<fp16, [1, 8]> chunk") -> bytes:
    return (f"program(1.0)\n{{ func main<ios17>({inputs}) {{\n"
            f"  tensor<fp16, [1, 2]> preds = {body}(x = chunk);\n }} -> (preds);\n}}").encode()


class FakeHub:
    def __init__(self, commits: dict, head: str):
        self.commits, self._head = commits, head

    def head(self, repo): return self._head

    def tree(self, repo, rev):
        return {p: {"size": len(b), "sha256": hashlib.sha256(b).hexdigest() if not p.endswith(".mil") else None}
                for p, b in self.commits[rev].items()}

    def url(self, repo, rev, path): return f"https://huggingface.co/{repo}/resolve/{rev}/{path}"

    def get(self, url, byte_count=None):
        _, rev, path = manifest.repo_and_path(url)
        return self.commits[rev][path][:byte_count]


def swift(path="m.bin", rev="main", **extra):
    return {"id": "m", "size": "1 MB", "downloadURL": f"https://huggingface.co/o/r/resolve/{rev}/{path}"} | extra


def run(old: bytes, new: bytes, path="m.bin", pins=None, published=OLD, **extra):
    """Publishes `old`, then regenerates with `new` upstream (None: file removed)."""
    hub = FakeHub({OLD: {path: old}, NEW: {path: new} if new is not None else {}}, OLD)
    models, _, _ = manifest.build([swift(path, **extra)], {}, {}, hub, [])
    models[0]["downloadURL"] = hub.url("o/r", published, path)
    hub._head = NEW
    result, _, held = manifest.build([swift(path, **extra)], {"models": models}, pins or {}, hub, [])
    return models[0], result[0], held


class ModelTests(unittest.TestCase):
    def test_unchanged_file_keeps_its_entry(self):
        before, after, held = run(ggml(b"1"), ggml(b"1"))
        self.assertEqual((after, held), (before, []))

    def test_branch_url_is_pinned(self):
        before, after, held = run(ggml(b"1"), ggml(b"1"), published="main")
        self.assertIn(NEW, after["downloadURL"])
        self.assertEqual((after["sha256"], held), (before["sha256"], []))

    def test_new_weights_are_published(self):
        before, after, held = run(ggml(b"1"), ggml(b"2"))
        self.assertNotEqual(after["sha256"], before["sha256"])
        self.assertIn(NEW, after["downloadURL"])
        self.assertEqual(held, [])

    def test_other_structure_is_held(self):
        for new in (ggml(b"2", layers=5), ggml(b"longer"), b"garbage", None):
            before, after, held = run(ggml(b"1"), new)
            self.assertEqual(after, before)
            self.assertEqual([h[0] for h in held], ["m"])

    def test_replaced_file_published_from_a_branch_is_held(self):
        before, after, held = run(ggml(b"1"), ggml(b"2"), published="main")
        self.assertEqual((after, len(held)), (before, 1))

    def test_pin_accepts_and_rolls_back(self):
        before, after, held = run(ggml(b"1"), ggml(b"2", layers=5), pins={"m": NEW})
        self.assertNotEqual(after["sha256"], before["sha256"])
        self.assertEqual(held, [])
        before, after, held = run(ggml(b"1"), ggml(b"2"), pins={"m": OLD})
        self.assertEqual((after, held), (before, []))

    def test_unknown_pin_is_an_error(self):
        with self.assertRaises(SystemExit):
            run(ggml(b"1"), ggml(b"1"), pins={"typo": OLD})

    def test_gguf(self):
        old = gguf(b"1")
        for new, accepted in ((gguf(b"2"), True), (gguf(b"2", name="renamed"), True),
                              (gguf(b"2", tensor="other"), False), (gguf(b"2", rate=8000), False)):
            before, after, held = run(old, new, path="m.gguf", family="gigaam", engine="0.2.4")
            self.assertEqual(after != before, accepted)
            self.assertEqual(not held, accepted)

    def test_min_app_version_for_clients_that_do_not_read_engine(self):
        for extra, expected in (({}, "1.3.0"),
                                ({"family": "gigaam", "engine": "0.2.4"}, "1.5.4"),
                                ({"family": "gigaam", "engine": "0.6.0"}, "1.5.13"),
                                ({"family": "gigaam", "engine": "0.10.0"}, "1.5.14"),
                                ({"family": "parakeet", "engine": "0.6.0"}, "1.5.13")):
            hub = FakeHub({OLD: {"m.gguf": gguf(b"1")}}, OLD)
            entry = manifest.build([swift("m.gguf", **extra)], {}, {}, hub, [])[0][0]
            self.assertEqual((entry["minAppVersion"], entry.get("engine")), (expected, extra.get("engine")))

    def test_size_label(self):
        self.assertEqual(manifest.size_label("466 MB", 487601967), "466 MB")
        self.assertEqual(manifest.size_label("466 MB", 264000000), "264 MB")
        self.assertEqual(manifest.size_label("466 MB", 1500000000), "1.5 GB")


class CatalogueTests(unittest.TestCase):
    GOOD = {"id": "p", "name": "p", "size": "740 MB", "ramRequired": "~1 GB", "quality": "models.quality.best",
            "speed": "~30x realtime", "recommended": False, "tier": "free", "family": "parakeet",
            "languages": ["ru"], "engine": "0.6.0",
            "downloadURL": "https://huggingface.co/o/r/resolve/main/p.gguf"}

    def load(self, *entries):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "c.json"
            path.write_text(json.dumps({"schemaVersion": 1, "models": list(entries)}))
            return manifest.load_catalogue(path)

    def test_shipped_catalogue_is_valid(self):
        self.assertGreater(len(manifest.load_catalogue()), 20)

    def test_new_family_needs_no_code(self):
        self.assertEqual(self.load(self.GOOD)[0]["family"], "parakeet")

    def test_wrong_entries_are_refused(self):
        without = lambda key: {k: v for k, v in self.GOOD.items() if k != key}
        for bad in (without("engine"), without("languages"), without("size"), without("downloadURL"),
                    self.GOOD | {"engine": "0.6"}, self.GOOD | {"quality": "models.quality.typo"},
                    self.GOOD | {"downloadURL": "https://example.com/p.gguf"}, self.GOOD | {"famly": "x"},
                    self.GOOD | {"recommended": "no"}, self.GOOD | {"chipRequirement": "m1"}):
            with self.assertRaises(SystemExit):
                self.load(bad)
        with self.assertRaises(SystemExit):
            self.load(self.GOOD, self.GOOD)


class DiarizationTests(unittest.TestCase):
    SPEC = {"id": "nemo", "repo": "o/d", "revision": OLD, "paths": ["v2/N.mlmodelc", "sil.bin"],
            "strip": "v2/", "helperAPI": 2, "minAppVersion": "1.5.3", "tracked": True}

    def files(self, **changes):
        return {"v2/N.mlmodelc/model.mil": mil("a"), "v2/N.mlmodelc/weights/weight.bin": b"w1",
                "sil.bin": b"0000", "README.md": b"r"} | changes

    def run_with(self, new, **spec):
        hub = FakeHub({OLD: self.files(), NEW: new}, OLD)
        specs = [self.SPEC | spec]
        _, before, _ = manifest.build([], {}, {}, hub, specs)
        hub._head = NEW
        _, after, held = manifest.build([], {"diarization": before}, {}, hub, specs)
        return before[0], after[0], held

    def test_readme_commit_changes_nothing(self):
        before, after, held = self.run_with(self.files(**{"README.md": b"new"}))
        self.assertEqual((after, held), (before, []))
        self.assertEqual(before["files"][0]["path"], "N.mlmodelc/model.mil")

    def test_new_weights_and_body_are_published(self):
        _, after, held = self.run_with(self.files(**{"v2/N.mlmodelc/weights/weight.bin": b"w2longer",
                                                     "v2/N.mlmodelc/model.mil": mil("b")}))
        self.assertEqual((after["revision"], held), (NEW, []))

    def test_incompatible_sets_are_held(self):
        gone = self.files()
        del gone["sil.bin"]
        for new in (self.files(**{"v2/N.mlmodelc/model.mil": mil("b", inputs="tensor<fp16, [1, 9]> chunk")}),
                    self.files(**{"v2/N.mlmodelc/extra.bin": b"x"}),
                    self.files(**{"sil.bin": b"00000"}), gone):
            before, after, held = self.run_with(new)
            self.assertEqual((after, len(held)), (before, 1))

    def test_untracked_set_is_frozen(self):
        before, after, held = self.run_with(self.files(**{"sil.bin": b"1111"}), tracked=False)
        self.assertEqual((after, held), (before, []))


if __name__ == "__main__":
    unittest.main()
