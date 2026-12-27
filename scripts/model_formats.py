"""What a model file looks like to the runtime that loads it.

`generate-models-manifest.py` publishes a replaced upstream file on its own only
when the shipped apps can load it, and decides that by comparing the structure
of the new file with the published one. Only headers are read (HTTP Range), so
a 3 GB model costs about a hundred kilobytes.

Each `*_structure` returns a dict of plain values; `differences` names the keys
that do not match. An empty list means "the same model with other weights".
"""

import re
import struct

GGML_MAGIC = 0x67676D6C
WHISPER_HPARAMS = ["n_vocab", "n_audio_ctx", "n_audio_state", "n_audio_head", "n_audio_layer",
                   "n_text_ctx", "n_text_state", "n_text_head", "n_text_layer", "n_mels", "ftype"]


class FormatError(Exception):
    """The file is not what its name says."""


def differences(old: dict, new: dict) -> list:
    return sorted(k for k in old.keys() | new.keys() if old.get(k) != new.get(k))


# --- whisper.cpp ggml ---------------------------------------------------------

# magic, hparams, mel filters (at most 128 x 201 floats) and the vocab count.
WHISPER_HEAD_BYTES = 128 * 1024


def whisper_structure(head: bytes, size: int) -> dict:
    """The tensor list follows from the hparams, so equal hparams and an equal
    file size mean an equal layout."""
    try:
        magic, *values = struct.unpack_from("<12I", head, 0)
        if magic != GGML_MAGIC:
            raise FormatError(f"not a ggml file (magic {magic:#x})")
        n_mel, n_fft = struct.unpack_from("<2I", head, 48)
        vocab, = struct.unpack_from("<I", head, 56 + n_mel * n_fft * 4)
    except struct.error as e:
        raise FormatError(f"truncated ggml header: {e}") from e
    return dict(zip(WHISPER_HPARAMS, values)) | {
        "mel_filters": [n_mel, n_fft], "vocab_entries": vocab, "file_size": size}


# --- GGUF ---------------------------------------------------------------------

_SCALARS = {0: "B", 1: "b", 2: "H", 3: "h", 4: "I", 5: "i", 6: "f", 7: "?", 10: "Q", 11: "q", 12: "d"}
_STRING, _ARRAY = 8, 9


class _Reader:
    def __init__(self, data: bytes):
        self.data, self.pos = data, 0

    def take(self, n: int) -> bytes:
        if self.pos + n > len(self.data):
            raise EOFError
        out = self.data[self.pos:self.pos + n]
        self.pos += n
        return out

    def scalar(self, fmt: str):
        return struct.unpack("<" + fmt, self.take(struct.calcsize("<" + fmt)))[0]

    def string(self) -> str:
        return self.take(self.scalar("Q")).decode("utf-8", "replace")

    def value(self, kind: int):
        """(type, value); arrays give their length only."""
        if kind in _SCALARS:
            return [kind, self.scalar(_SCALARS[kind])]
        if kind == _STRING:
            return [kind, self.string()]
        if kind == _ARRAY:
            item, count = self.scalar("I"), self.scalar("Q")
            if item in _SCALARS:
                self.take(struct.calcsize("<" + _SCALARS[item]) * count)
            else:
                for _ in range(count):
                    self.value(item)
            return [kind, [item, count]]
        raise FormatError(f"unknown GGUF value type {kind}")


def gguf_structure(head: bytes) -> dict:
    """Raises EOFError when `head` stops short of the end of the tensor list."""
    r = _Reader(head)
    if r.take(4) != b"GGUF":
        raise FormatError("not a GGUF file")
    out = {"version": r.scalar("I")}
    tensors, pairs = r.scalar("Q"), r.scalar("Q")
    for _ in range(pairs):
        key = r.string()
        value = r.value(r.scalar("I"))
        # general.* describes the file (name, licence, links) and changes with
        # every reconversion; only the two keys a loader acts on count.
        if not key.startswith("general.") or key in ("general.architecture", "general.file_type"):
            out[f"kv:{key}"] = value
    for _ in range(tensors):
        name = r.string()
        dims = [r.scalar("Q") for _ in range(r.scalar("I"))]
        out[f"tensor:{name}"] = [dims, r.scalar("I")]
        r.scalar("Q")  # offset
    return out


# --- CoreML -------------------------------------------------------------------

def mil_signature(text: str) -> dict:
    """Inputs, outputs and minimum OS of a compiled CoreML program. The body and
    the build info may change freely: CoreML runs whatever is inside."""
    head = re.search(r"func main<(\w+)>\((.*?)\)\s*\{", text, re.S)
    tail = re.search(r"\}\s*->\s*\((.*?)\)\s*;", text, re.S)
    if not head or not tail:
        raise FormatError("model.mil has no main function")
    outputs = [o.strip() for o in tail.group(1).split(",")]
    # The return line names the outputs only; their types are where they are made.
    types = {}
    for name in outputs:
        made = re.search(r"(tensor<[^=;]*?>)\s+" + re.escape(name) + r"\s*=", text)
        types[name] = made.group(1) if made else None
    return {"os": head.group(1), "inputs": " ".join(head.group(2).split()), "outputs": types}
