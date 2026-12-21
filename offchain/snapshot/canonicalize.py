#!/usr/bin/env python3
"""Deterministic corpus canonicalization and Merkle/CID manifest builder (novelty-manifest/v1).

A corpus is a directory of prior art. This tool turns it into the commitment that
`NoveltyRegistry.publishCorpus` stores and `CorpusMerkle.sol` verifies, so a challenger can prove
"this exact thing was already in the frozen snapshot" with a Merkle proof. Standard library only.

    python canonicalize.py manifest CORPUS_DIR -o manifest.json   # build the manifest; prints root + manifest CID
    python canonicalize.py digest PATH                             # the submissionCid of a file or directory
    python canonicalize.py prove manifest.json papers/a.txt        # counter-example for challengeInSnapshot
    python canonicalize.py verify manifest.json --dir CORPUS_DIR   # check a manifest (and the files behind it)

Commitment scheme (must match src/libraries/CorpusMerkle.sol)
-------------------------------------------------------------
* A file is canonicalized by the first normalizer in its profile cascade that accepts it. Its digest is
  sha256(canonical bytes), which is also the multihash digest of its CIDv1 (raw codec, sha2-256).
* Every directory below the root that holds at least one file is a `tree` entry. Its digest is the Merkle
  root of everything under it, with paths relative to it, built exactly like the corpus root. A directory
  therefore has the same digest wherever it sits, and the corpus root is the digest of the corpus directory.
* leaf = sha256(0x00 || kind:uint8 || sha256(utf8 path) || digest)   kind 1 = file, 2 = tree
  node = sha256(0x01 || min(a, b) || max(a, b)); an odd node is promoted; the empty tree is sha256("").
* Leaves are ordered by the UTF-8 bytes of their paths.

Determinism contract
--------------------
Output depends only on file contents and their relative paths: never on modification times, permissions,
directory walk order, locale, PYTHONHASHSEED, platform or the interpreter's Unicode version.

* Unicode NFC is applied only to runs of code points that were already assigned in Unicode 3.2.0, whose
  table is frozen inside every CPython 3 (`unicodedata.ucd_3_2_0`). Unicode's normalization stability
  policy makes NFC of such runs identical on every interpreter. A code point assigned later (an emoji, a
  newer script) is left as is and acts as a boundary, because interpreters with older tables would
  normalize it differently. Every real-world text this affects keeps all of its 3.2-era normalization.
* Canonical JSON: keys sorted by code point, compact separators, UTF-8, no NaN or Infinity.
* Everything that shapes a digest has a versioned id: the schema, the profile (cascade, ignore list,
  per-extension overrides) and each normalizer. Registered ids are immutable; new behaviour needs a new id.

Default profile (default/v1): every file's content goes through json/v1, then text/v1, then raw/v1.
* json/v1  Valid JSON -> canonical JSON, every string NFC, integral numbers within +/-2**53 written as
           integers. Not applicable: invalid UTF-8, duplicate keys (also after NFC), NaN or Infinity,
           numbers that overflow a double, integers over 640 digits, nesting deeper than 128.
* text/v1  UTF-8 without NUL -> leading BOMs removed, CRLF and CR -> LF, NFC, trailing spaces and tabs
           removed from every line, trailing blank lines removed, one final newline (empty stays empty).
* raw/v1   Bytes unchanged.
The cascade looks at content, not file extensions, so renaming a file cannot dodge normalization.

Plug-in hook
------------
Structural normalizers (ASTs, canonical graphs, CAD) plug in without editing this file: a module calls
`register_normalizer` and `register_profile`, and the CLI loads it with `--plugin`. A normalizer is a pure
function `bytes -> bytes | None` (None: not applicable, try the next one). It must be deterministic and
idempotent, and its id must change whenever its output could.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import importlib
import importlib.util
import json
import math
import os
import re
import sys
import unicodedata
from collections import defaultdict
from collections.abc import Callable, Iterable, Sequence
from dataclasses import dataclass
from pathlib import Path

SCHEMA = "novelty-manifest/v1"
DEFAULT_PROFILE_ID = "default/v1"

ENTRY_FILE = 1
ENTRY_TREE = 2
KIND_CODES = {"file": ENTRY_FILE, "tree": ENTRY_TREE}

MAX_JSON_DEPTH = 128
# CPython never refuses an int <-> str conversion of 640 digits or fewer, whatever sys.set_int_max_str_digits
# says, so this bound keeps json/v1 identical across interpreters and their settings.
MAX_JSON_INT_DIGITS = 640
MAX_SAFE_INTEGER = 2**53

DEFAULT_IGNORE = frozenset({".git", ".hg", ".svn", "__pycache__", ".DS_Store", "Thumbs.db"})

Normalizer = Callable[[bytes], "bytes | None"]


class CanonicalizationError(Exception):
    """The input cannot be canonicalized deterministically (symlink, name collision, unreadable name...)."""


class ManifestError(CanonicalizationError):
    """A manifest is malformed, not in canonical form, or does not match what it commits to."""


# ============================================================================================ hashing

def sha256(data: bytes) -> bytes:
    return hashlib.sha256(data).digest()


def to_hex(value: bytes) -> str:
    return "0x" + value.hex()


_HEX32 = re.compile(r"0x[0-9a-f]{64}")


def from_hex32(value: object, what: str) -> bytes:
    if not isinstance(value, str) or not _HEX32.fullmatch(value):
        raise ManifestError(f"{what}: expected 0x followed by 64 lowercase hex digits, got {value!r}")
    return bytes.fromhex(value[2:])


_CIDV1_RAW_SHA256 = bytes([0x01, 0x55, 0x12, 0x20])  # cidv1, raw codec, sha2-256, 32-byte digest


def cid_v1_raw(digest: bytes) -> str:
    """CIDv1 (raw codec, sha2-256) in base32, the form IPFS prints for raw blocks: `bafkrei...`."""
    if len(digest) != 32:
        raise ValueError("expected a 32-byte sha2-256 digest")
    return "b" + base64.b32encode(_CIDV1_RAW_SHA256 + digest).decode("ascii").lower().rstrip("=")


# ============================================================================================ merkle

EMPTY_ROOT = sha256(b"")


def leaf_hash(kind: int, path_hash: bytes, digest: bytes) -> bytes:
    """CorpusMerkle.leafHash: sha256(0x00 || kind:uint8 || pathHash || digest)."""
    if kind not in (ENTRY_FILE, ENTRY_TREE) or len(path_hash) != 32 or len(digest) != 32:
        raise ValueError("leaf_hash: bad kind or field length")
    return sha256(b"\x00" + bytes([kind]) + path_hash + digest)


def node_hash(a: bytes, b: bytes) -> bytes:
    """CorpusMerkle.nodeHash: sha256(0x01 || min || max), so proofs carry no left/right bits."""
    return sha256(b"\x01" + min(a, b) + max(a, b))


def _next_level(level: Sequence[bytes]) -> list[bytes]:
    nxt = [node_hash(level[i], level[i + 1]) for i in range(0, len(level) - 1, 2)]
    if len(level) % 2:
        nxt.append(level[-1])
    return nxt


def merkle_root(leaves: Sequence[bytes]) -> bytes:
    if not leaves:
        return EMPTY_ROOT
    level = list(leaves)
    while len(level) > 1:
        level = _next_level(level)
    return level[0]


def merkle_proof(leaves: Sequence[bytes], index: int) -> list[bytes]:
    if not 0 <= index < len(leaves):
        raise IndexError(f"leaf index {index} out of range for {len(leaves)} leaves")
    proof: list[bytes] = []
    level = list(leaves)
    while len(level) > 1:
        sibling = index ^ 1
        if sibling < len(level):
            proof.append(level[sibling])
        level = _next_level(level)
        index //= 2
    return proof


def process_proof(leaf: bytes, proof: Iterable[bytes]) -> bytes:
    """CorpusMerkle.processProof."""
    computed = leaf
    for sibling in proof:
        computed = node_hash(computed, sibling)
    return computed


# ============================================================================================ unicode

_post_unicode_32: re.Pattern[str] | None = None


def _post_unicode_32_pattern() -> re.Pattern[str]:
    """One-character class of every code point unassigned in Unicode 3.2.0 (built once, ~0.3 s)."""
    global _post_unicode_32
    if _post_unicode_32 is None:
        category = unicodedata.ucd_3_2_0.category
        ranges: list[str] = []
        start = None
        for cp in range(0x110000):
            if category(chr(cp)) == "Cn":
                if start is None:
                    start = cp
            elif start is not None:
                ranges.append(f"\\U{start:08x}-\\U{cp - 1:08x}")
                start = None
        if start is not None:
            ranges.append(f"\\U{start:08x}-\\U{0x10FFFF:08x}")
        _post_unicode_32 = re.compile("([" + "".join(ranges) + "])")
    return _post_unicode_32


def nfc(text: str) -> str:
    """NFC, applied run by run between code points that Unicode 3.2.0 did not assign (see module doc)."""
    if text.isascii():
        return text
    parts = _post_unicode_32_pattern().split(text)  # [run, newer code point, run, newer code point, ..., run]
    return "".join(unicodedata.normalize("NFC", p) if i % 2 == 0 else p for i, p in enumerate(parts))


# ============================================================================================ normalizers

def normalize_raw(data: bytes) -> bytes:
    """raw/v1: bytes unchanged. Always applies, so every cascade ends with it."""
    return data


def _decode_text(data: bytes) -> str | None:
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return None
    if "\x00" in text:  # binary, or UTF-16 that happens to be valid UTF-8
        return None
    return text.lstrip("\ufeff")


def normalize_text(data: bytes) -> bytes | None:
    """text/v1: see the module docstring."""
    text = _decode_text(data)
    if text is None:
        return None
    text = nfc(text.replace("\r\n", "\n").replace("\r", "\n"))
    text = "\n".join(line.rstrip(" \t") for line in text.split("\n")).rstrip("\n")
    return (text + "\n").encode("utf-8") if text else b""


class _NotCanonicalJSON(ValueError):
    pass


class _Members(list):
    """A JSON object's members in source order, so duplicate keys are caught instead of merged."""


_JSON_VALUE_START = re.compile(r'[ \t\n\r]*[\[{"\-0-9tfn]')
_JSON_STRUCTURE = re.compile(r'["\[\]{}]')
_JSON_STRING_TAIL = re.compile(r'[^"\\]*(?:\\.[^"\\]*)*"', re.DOTALL)


def _json_depth_ok(text: str) -> bool:
    """Nesting depth <= MAX_JSON_DEPTH, checked in linear time before parsing.

    The parser's own recursion limit depends on the interpreter and platform; this check does not.
    """
    depth = pos = 0
    while (match := _JSON_STRUCTURE.search(text, pos)) is not None:
        char = match.group()
        if char == '"':
            tail = _JSON_STRING_TAIL.match(text, match.end())
            if tail is None:
                return False  # unterminated string: not JSON
            pos = tail.end()
            continue
        depth += 1 if char in "[{" else -1
        if depth > MAX_JSON_DEPTH:
            return False
        pos = match.end()
    return True


def _json_int(token: str) -> int:
    if len(token.lstrip("-")) > MAX_JSON_INT_DIGITS:
        raise _NotCanonicalJSON("integer too long")
    return int(token)


def _json_float(token: str) -> int | float:
    value = float(token)
    if not math.isfinite(value):
        raise _NotCanonicalJSON("number overflows a double")
    if value.is_integer() and abs(value) <= MAX_SAFE_INTEGER:
        return int(value)
    return value


def _json_constant(name: str) -> None:
    raise _NotCanonicalJSON(f"{name} is not JSON")


def _json_canonical_value(value: object) -> object:
    if isinstance(value, str):
        return nfc(value)
    if isinstance(value, _Members):
        obj: dict[str, object] = {}
        for key, member in value:
            key = nfc(key)
            if key in obj:
                raise _NotCanonicalJSON(f"duplicate key {key!r}")
            obj[key] = _json_canonical_value(member)
        return obj
    if isinstance(value, list):
        return [_json_canonical_value(v) for v in value]
    return value


def canonical_json(value: object) -> bytes:
    """Sorted keys (by code point), compact separators, UTF-8, NaN and Infinity refused."""
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"), allow_nan=False).encode(
        "utf-8"
    )


def normalize_json(data: bytes) -> bytes | None:
    """json/v1: see the module docstring."""
    text = _decode_text(data)
    if text is None or not _JSON_VALUE_START.match(text) or not _json_depth_ok(text):
        return None
    try:
        parsed = json.loads(
            text,
            object_pairs_hook=_Members,
            parse_int=_json_int,
            parse_float=_json_float,
            parse_constant=_json_constant,
        )
        return canonical_json(_json_canonical_value(parsed))
    except (ValueError, UnicodeEncodeError):  # JSONDecodeError is a ValueError; lone surrogates fail to encode
        return None


# ============================================================================================ registry

_ID = re.compile(r"[a-z0-9][a-z0-9.+_-]*/v[1-9][0-9]*")
_NORMALIZERS: dict[str, Normalizer] = {}


@dataclass(frozen=True)
class Profile:
    """Which normalizers apply to which files and which names are skipped. Pinned by `id`."""

    id: str
    cascade: tuple[str, ...]
    ignore: frozenset[str] = DEFAULT_IGNORE
    by_extension: tuple[tuple[str, tuple[str, ...]], ...] = ()  # ((".py", cascade), ...), lowercase ASCII

    def cascade_for(self, name: str) -> tuple[str, ...]:
        extension = _extension(name)
        for ext, cascade in self.by_extension:
            if ext == extension:
                return cascade
        return self.cascade

    def normalizers(self) -> frozenset[str]:
        return frozenset(self.cascade).union(*(c for _, c in self.by_extension))


_PROFILES: dict[str, Profile] = {}


def _extension(name: str) -> str:
    """Lowercased final suffix, ASCII only, so the answer never depends on the interpreter's Unicode tables."""
    dot = name.rfind(".")
    if dot <= 0:
        return ""
    ext = name[dot:]
    return ext.lower() if ext.isascii() else ""


def register_normalizer(name: str, fn: Normalizer) -> None:
    """Adds a normalizer under an immutable id such as `python-ast/v1`."""
    if not _ID.fullmatch(name):
        raise ValueError(f"normalizer id {name!r} must look like 'name/v1'")
    existing = _NORMALIZERS.get(name)
    if existing is not None and existing is not fn:
        raise ValueError(f"normalizer {name!r} is already registered; ids are immutable, publish a new version")
    _NORMALIZERS[name] = fn


def register_profile(profile: Profile) -> None:
    """Adds a profile under an immutable id. Every cascade must end with raw/v1 so every file has a digest."""
    if not _ID.fullmatch(profile.id):
        raise ValueError(f"profile id {profile.id!r} must look like 'name/v1'")
    cascades = [profile.cascade] + [c for _, c in profile.by_extension]
    for cascade in cascades:
        if not cascade or cascade[-1] != "raw/v1":
            raise ValueError(f"profile {profile.id}: every cascade must end with raw/v1")
        unknown = [n for n in cascade if n not in _NORMALIZERS]
        if unknown:
            raise ValueError(f"profile {profile.id}: unknown normalizers {unknown}")
    for ext, _ in profile.by_extension:
        if not (ext.startswith(".") and len(ext) > 1 and ext.isascii() and ext == ext.lower()):
            raise ValueError(f"profile {profile.id}: extension {ext!r} must be a lowercase ASCII suffix")
    existing = _PROFILES.get(profile.id)
    if existing is not None and existing != profile:
        raise ValueError(f"profile {profile.id!r} is already registered; ids are immutable, publish a new version")
    _PROFILES[profile.id] = profile


def get_profile(profile: Profile | str) -> Profile:
    if isinstance(profile, Profile):
        if _PROFILES.get(profile.id) != profile:
            raise CanonicalizationError(f"profile {profile.id!r} is not registered")
        return profile
    try:
        return _PROFILES[profile]
    except KeyError:
        raise CanonicalizationError(
            f"unknown profile {profile!r}: load the plugin that registers it with --plugin"
        ) from None


register_normalizer("raw/v1", normalize_raw)
register_normalizer("text/v1", normalize_text)
register_normalizer("json/v1", normalize_json)
DEFAULT_PROFILE = Profile(id=DEFAULT_PROFILE_ID, cascade=("json/v1", "text/v1", "raw/v1"))
register_profile(DEFAULT_PROFILE)


@dataclass(frozen=True)
class Canonical:
    normalizer: str
    data: bytes

    @property
    def digest(self) -> bytes:
        return sha256(self.data)


def canonicalize_bytes(data: bytes, name: str = "", profile: Profile | str = DEFAULT_PROFILE_ID) -> Canonical:
    """Runs the profile's cascade for a file called `name` (only per-extension overrides look at it)."""
    for normalizer in get_profile(profile).cascade_for(nfc(name)):
        out = _NORMALIZERS[normalizer](data)
        if out is not None:
            return Canonical(normalizer, out)
    raise CanonicalizationError("no normalizer accepted the input")  # unreachable: cascades end with raw/v1


# ============================================================================================ paths

def canonical_component(name: str, where: str) -> str:
    """One path component: valid UTF-8, NFC, no separators, no control characters, not '.' or '..'."""
    try:
        name.encode("utf-8")
    except UnicodeEncodeError:
        raise CanonicalizationError(f"{where}: file name is not valid UTF-8") from None
    canonical = nfc(name)
    if canonical in ("", ".", ".."):
        raise CanonicalizationError(f"{where}: invalid path component {name!r}")
    if "/" in canonical or "\\" in canonical or any(ord(c) < 0x20 or ord(c) == 0x7F for c in canonical):
        raise CanonicalizationError(f"{where}: file name {name!r} contains a separator or control character")
    return canonical


def _path_key(path: str) -> bytes:
    return path.encode("utf-8")


# ============================================================================================ manifest

@dataclass(frozen=True)
class Entry:
    kind: str  # "file" | "tree"
    path: str  # canonical, relative, "/"-separated
    digest: bytes
    size: int = 0  # file: canonical byte length
    normalizer: str = ""  # file: which normalizer produced the canonical bytes
    files: int = 0  # tree: number of files below it

    @property
    def kind_code(self) -> int:
        return KIND_CODES[self.kind]

    @property
    def path_hash(self) -> bytes:
        return sha256(self.path.encode("utf-8"))

    @property
    def leaf(self) -> bytes:
        return leaf_hash(self.kind_code, self.path_hash, self.digest)

    def to_json(self) -> dict[str, object]:
        out: dict[str, object] = {
            "kind": self.kind,
            "path": self.path,
            "pathHash": to_hex(self.path_hash),
            "digest": to_hex(self.digest),
        }
        if self.kind == "file":
            out.update(cid=cid_v1_raw(self.digest), size=self.size, normalizer=self.normalizer)
        else:
            out["files"] = self.files
        return out


@dataclass(frozen=True)
class Manifest:
    profile: str
    root: bytes
    entries: tuple[Entry, ...]

    def to_json(self) -> dict[str, object]:
        return {
            "schema": SCHEMA,
            "profile": self.profile,
            "root": to_hex(self.root),
            "entries": [e.to_json() for e in self.entries],
        }

    def to_bytes(self) -> bytes:
        """Canonical JSON plus a final newline: the exact bytes whose sha256 is the on-chain manifestCid."""
        return canonical_json(self.to_json()) + b"\n"

    @property
    def digest(self) -> bytes:
        return sha256(self.to_bytes())

    @property
    def cid(self) -> str:
        return cid_v1_raw(self.digest)

    @property
    def leaves(self) -> list[bytes]:
        return [e.leaf for e in self.entries]

    def index_of(self, path: str) -> int:
        wanted = nfc(path).strip("/")
        for i, entry in enumerate(self.entries):
            if entry.path == wanted:
                return i
        raise CanonicalizationError(f"{path!r} is not an entry of this manifest")

    def prove(self, path: str) -> dict[str, object]:
        """The fields of a CounterExample (src/NoveltyTypes.sol) for one entry, plus the root to check against."""
        index = self.index_of(path)
        entry = self.entries[index]
        return {
            "root": to_hex(self.root),
            "index": index,
            "kind": entry.kind_code,
            "path": entry.path,
            "pathHash": to_hex(entry.path_hash),
            "digest": to_hex(entry.digest),
            "leaf": to_hex(entry.leaf),
            "proof": [to_hex(p) for p in merkle_proof(self.leaves, index)],
        }


def commit(files: Iterable[Entry], profile: Profile | str = DEFAULT_PROFILE_ID) -> Manifest:
    """Builds the tree entries and the root from file entries alone. Input order does not matter."""
    profile = get_profile(profile)
    by_parts: dict[tuple[str, ...], Entry] = {}
    for f in files:
        if f.kind != "file":
            raise CanonicalizationError(f"{f.path!r}: commit() takes file entries only")
        parts = tuple(canonical_component(p, f.path) for p in f.path.split("/"))
        if "/".join(parts) != f.path:
            raise CanonicalizationError(f"{f.path!r}: path is not canonical (expected {'/'.join(parts)!r})")
        if any(p in profile.ignore for p in parts):
            raise CanonicalizationError(f"{f.path!r}: path contains a name the profile ignores")
        if parts in by_parts:
            raise CanonicalizationError(f"{f.path!r}: duplicate path")
        by_parts[parts] = f

    # members[d] = everything strictly below directory d: (path relative to d, kind, digest, entry)
    members: dict[tuple[str, ...], list[tuple[str, int, bytes]]] = defaultdict(list)
    directories: set[tuple[str, ...]] = set()
    for parts, f in by_parts.items():
        for j in range(len(parts)):
            members[parts[:j]].append(("/".join(parts[j:]), ENTRY_FILE, f.digest))
        directories.update(parts[:j] for j in range(1, len(parts)))
    clash = directories.intersection(by_parts)
    if clash:
        raise CanonicalizationError(f"{'/'.join(min(clash))!r} is both a file and a directory")

    def root_of(items: list[tuple[str, int, bytes]]) -> bytes:
        ordered = sorted(items, key=lambda item: _path_key(item[0]))
        return merkle_root([leaf_hash(kind, sha256(_path_key(path)), digest) for path, kind, digest in ordered])

    tree_digests: dict[tuple[str, ...], bytes] = {}
    # Deepest first, so every subdirectory's digest exists before its parent's is computed.
    for d in sorted(directories, key=lambda p: (-len(p), _path_key("/".join(p)))):
        digest = root_of(members[d])
        tree_digests[d] = digest
        for j in range(len(d)):
            members[d[:j]].append(("/".join(d[j:]), ENTRY_TREE, digest))

    entries: list[Entry] = []
    for path, kind, digest in sorted(members[()], key=lambda item: _path_key(item[0])):
        parts = tuple(path.split("/"))
        if kind == ENTRY_FILE:
            entries.append(by_parts[parts])
        else:
            n_files = sum(1 for _, k, _ in members[parts] if k == ENTRY_FILE)
            entries.append(Entry("tree", path, digest, files=n_files))
    return Manifest(profile.id, root_of(members[()]), tuple(entries))


def scan(root: str | os.PathLike[str], profile: Profile | str = DEFAULT_PROFILE_ID) -> list[Entry]:
    """Canonicalizes every file under `root` into a file entry. Rejects symlinks, special files and names
    that are invalid or collide after NFC; skips the profile's ignored names wherever they appear."""
    profile = get_profile(profile)
    root = Path(root)
    if not root.is_dir():
        raise CanonicalizationError(f"{root}: not a directory")
    files: list[Entry] = []
    stack: list[tuple[str, tuple[str, ...]]] = [(os.fspath(root), ())]
    while stack:
        directory, prefix = stack.pop()
        try:
            with os.scandir(directory) as it:
                listing = sorted(it, key=lambda e: e.name)  # fixed order, so errors are reported reproducibly
        except OSError as exc:
            raise CanonicalizationError(f"{directory}: {exc.strerror or exc}") from None
        seen: dict[str, str] = {}
        for item in listing:
            name = canonical_component(item.name, item.path)
            if name in profile.ignore:
                continue
            if name in seen:
                raise CanonicalizationError(
                    f"{item.path}: {item.name!r} and {seen[name]!r} are the same name after NFC normalization"
                )
            seen[name] = item.name
            parts = prefix + (name,)
            if item.is_symlink():
                raise CanonicalizationError(f"{item.path}: symbolic links are not allowed in a corpus")
            if item.is_dir(follow_symlinks=False):
                stack.append((item.path, parts))
            elif item.is_file(follow_symlinks=False):
                try:
                    with open(item.path, "rb") as fh:
                        data = fh.read()
                except OSError as exc:
                    raise CanonicalizationError(f"{item.path}: {exc.strerror or exc}") from None
                canonical = canonicalize_bytes(data, name, profile)
                files.append(
                    Entry("file", "/".join(parts), canonical.digest, size=len(canonical.data),
                          normalizer=canonical.normalizer)
                )
            else:
                raise CanonicalizationError(f"{item.path}: not a regular file or directory")
    return files


def build_manifest(root: str | os.PathLike[str], profile: Profile | str = DEFAULT_PROFILE_ID) -> Manifest:
    return commit(scan(root, profile), profile)


def digest_path(path: str | os.PathLike[str], profile: Profile | str = DEFAULT_PROFILE_ID) -> dict[str, object]:
    """What to register as `submissionCid`: a file's canonical digest, or a directory's tree digest."""
    path = Path(path)
    if path.is_dir():
        manifest = build_manifest(path, profile)
        return {
            "kind": "tree",
            "digest": to_hex(manifest.root),
            "files": sum(1 for e in manifest.entries if e.kind == "file"),
            "trees": sum(1 for e in manifest.entries if e.kind == "tree"),
            "profile": manifest.profile,
        }
    if not path.is_file():
        raise CanonicalizationError(f"{path}: not a file or directory")
    canonical = canonicalize_bytes(path.read_bytes(), path.name, profile)
    return {
        "kind": "file",
        "digest": to_hex(canonical.digest),
        "cid": cid_v1_raw(canonical.digest),
        "size": len(canonical.data),
        "normalizer": canonical.normalizer,
        "profile": get_profile(profile).id,
    }


def _strict_object(pairs: list[tuple[str, object]]) -> dict[str, object]:
    obj: dict[str, object] = {}
    for key, value in pairs:
        if key in obj:
            raise ManifestError(f"duplicate key {key!r}")
        obj[key] = value
    return obj


def _expect_keys(obj: object, keys: set[str], what: str) -> dict[str, object]:
    if not isinstance(obj, dict) or set(obj) != keys:
        found = sorted(obj) if isinstance(obj, dict) else type(obj).__name__
        raise ManifestError(f"{what}: expected keys {sorted(keys)}, found {found}")
    return obj


_FILE_KEYS = {"kind", "path", "pathHash", "digest", "cid", "size", "normalizer"}
_TREE_KEYS = {"kind", "path", "pathHash", "digest", "files"}


def load_manifest(data: bytes) -> Manifest:
    """Parses and fully checks a manifest. The tree entries, counts, path hashes, CIDs and root are all
    recomputed from the file entries, and the input must be byte-for-byte the canonical serialization."""
    try:
        obj = json.loads(data.decode("utf-8"), object_pairs_hook=_strict_object, parse_constant=_json_constant)
    except ManifestError:
        raise
    except (UnicodeDecodeError, ValueError, RecursionError) as exc:
        raise ManifestError(f"not valid JSON: {exc}") from None
    top = _expect_keys(obj, {"schema", "profile", "root", "entries"}, "manifest")
    if top["schema"] != SCHEMA:
        raise ManifestError(f"unsupported schema {top['schema']!r} (this tool reads {SCHEMA})")
    if not isinstance(top["profile"], str):
        raise ManifestError("profile must be a string")
    try:
        profile = get_profile(top["profile"])
    except CanonicalizationError as exc:
        raise ManifestError(str(exc)) from None
    if not isinstance(top["entries"], list):
        raise ManifestError("entries must be a list")

    files: list[Entry] = []
    for i, raw in enumerate(top["entries"]):
        kind = raw.get("kind") if isinstance(raw, dict) else None
        if kind == "tree":
            _expect_keys(raw, _TREE_KEYS, f"entries[{i}]")
            continue  # recomputed below
        if kind != "file":
            raise ManifestError(f"entries[{i}]: kind must be 'file' or 'tree'")
        _expect_keys(raw, _FILE_KEYS, f"entries[{i}]")
        path, size, normalizer = raw["path"], raw["size"], raw["normalizer"]
        if not isinstance(path, str):
            raise ManifestError(f"entries[{i}]: path must be a string")
        if not isinstance(size, int) or isinstance(size, bool) or size < 0:
            raise ManifestError(f"entries[{i}]: size must be a non-negative integer")
        if normalizer not in profile.normalizers():
            raise ManifestError(f"entries[{i}]: normalizer {normalizer!r} is not part of profile {profile.id}")
        files.append(Entry("file", path, from_hex32(raw["digest"], f"entries[{i}].digest"), size, normalizer))

    try:
        rebuilt = commit(files, profile)
    except ManifestError:
        raise
    except CanonicalizationError as exc:
        raise ManifestError(str(exc)) from None
    if rebuilt.to_bytes() != data:
        raise ManifestError(_first_difference(top, rebuilt))
    return rebuilt


def _first_difference(found: dict[str, object], rebuilt: Manifest) -> str:
    expected = rebuilt.to_json()
    if found.get("root") != expected["root"]:
        return f"root {found.get('root')} does not match the entries (expected {expected['root']})"
    got, want = found["entries"], expected["entries"]
    assert isinstance(got, list) and isinstance(want, list)
    for i, (a, b) in enumerate(zip(got, want)):
        if a != b:
            return f"entries[{i}] differs: found {json.dumps(a, sort_keys=True)}, expected {json.dumps(b, sort_keys=True)}"
    if len(got) != len(want):
        return f"expected {len(want)} entries, found {len(got)}"
    return "manifest is not in canonical form (key order, whitespace, escaping or final newline)"


def compare(expected: Manifest, actual: Manifest) -> list[str]:
    """Human-readable differences between a published manifest and one rebuilt from the files."""
    problems: list[str] = []
    if expected.profile != actual.profile:
        problems.append(f"profile: {expected.profile} vs {actual.profile}")
    old = {e.path: e for e in expected.entries}
    new = {e.path: e for e in actual.entries}
    for path in sorted(old.keys() | new.keys(), key=_path_key):
        a, b = old.get(path), new.get(path)
        if a is None:
            problems.append(f"+ {path}: not in the manifest")
        elif b is None:
            problems.append(f"- {path}: missing from the directory")
        elif a != b:
            problems.append(f"~ {path}: {a.kind} digest {to_hex(a.digest)} -> {b.kind} digest {to_hex(b.digest)}")
    if expected.root != actual.root and not problems:
        problems.append(f"root: {to_hex(expected.root)} vs {to_hex(actual.root)}")
    return problems


# ============================================================================================ CLI

def load_plugin(spec: str) -> None:
    """Imports a module by name, or a .py file by path, that registers normalizers and profiles."""
    if spec.endswith(".py") or os.sep in spec or "/" in spec:
        path = Path(spec).resolve()
        module_spec = importlib.util.spec_from_file_location(f"novelty_plugin_{path.stem}", path)
        if module_spec is None or module_spec.loader is None:
            raise CanonicalizationError(f"cannot load plugin {spec}")
        module = importlib.util.module_from_spec(module_spec)
        module_spec.loader.exec_module(module)
    else:
        importlib.import_module(spec)


def _print_json(obj: object) -> None:
    sys.stdout.write(json.dumps(obj, indent=2, sort_keys=True, ensure_ascii=False) + "\n")


def main(argv: Sequence[str] | None = None) -> int:
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument(
        "--plugin", action="append", default=[], metavar="MODULE",
        help="module name or .py file that registers extra normalizers or profiles (repeatable)",
    )
    parser = argparse.ArgumentParser(
        prog="canonicalize.py", description=__doc__.split("\n\n")[0],
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("manifest", parents=[common], help="canonicalize a corpus directory and write its manifest")
    p.add_argument("corpus")
    p.add_argument("-o", "--output", help="write the manifest here instead of stdout")
    p.add_argument("--profile", default=DEFAULT_PROFILE_ID)

    p = sub.add_parser("digest", parents=[common], help="the submissionCid of a file or directory")
    p.add_argument("path")
    p.add_argument("--profile", default=DEFAULT_PROFILE_ID)

    p = sub.add_parser("prove", parents=[common], help="counter-example fields and Merkle proof for one entry")
    p.add_argument("manifest")
    p.add_argument("path", help="the entry's path inside the corpus, e.g. papers/a.txt")

    p = sub.add_parser("verify", parents=[common], help="check a manifest, and optionally the files behind it")
    p.add_argument("manifest")
    p.add_argument("--dir", help="corpus directory to re-canonicalize and compare")

    args = parser.parse_args(argv)
    try:
        for plugin in args.plugin:
            load_plugin(plugin)
        if args.command == "manifest":
            manifest = build_manifest(args.corpus, args.profile)
            data = manifest.to_bytes()
            if args.output:
                Path(args.output).write_bytes(data)
            else:
                sys.stdout.buffer.write(data)
            n_files = sum(1 for e in manifest.entries if e.kind == "file")
            print(
                f"root         {to_hex(manifest.root)}\n"
                f"manifestCid  {to_hex(manifest.digest)}  (bytes32 for publishCorpus)\n"
                f"manifest     {manifest.cid}\n"
                f"entries      {len(manifest.entries)} ({n_files} files, {len(manifest.entries) - n_files} trees)",
                file=sys.stderr,
            )
        elif args.command == "digest":
            _print_json(digest_path(args.path, args.profile))
        elif args.command == "prove":
            _print_json(load_manifest(Path(args.manifest).read_bytes()).prove(args.path))
        elif args.command == "verify":
            manifest = load_manifest(Path(args.manifest).read_bytes())
            if args.dir:
                problems = compare(manifest, build_manifest(args.dir, manifest.profile))
                if problems:
                    print("mismatch:\n  " + "\n  ".join(problems), file=sys.stderr)
                    return 1
            checked = "manifest and files" if args.dir else "manifest"
            print(f"ok: {checked} match root {to_hex(manifest.root)} ({len(manifest.entries)} entries)")
    except (CanonicalizationError, OSError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    # Plugins `import canonicalize`; make that resolve to this module rather than a second copy.
    sys.modules.setdefault("canonicalize", sys.modules[__name__])
    sys.exit(main())
