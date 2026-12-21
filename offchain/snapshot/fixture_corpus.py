#!/usr/bin/env python3
"""Fixture corpus behind the golden files shared by the Python and Solidity tests.

    python offchain/snapshot/fixture_corpus.py      # rewrite both golden files from the spec below

* offchain/snapshot/fixtures/manifest.json   the corpus manifest; pytest checks it byte for byte
* test/fixtures/corpus_vectors.json          leaves, proofs and submissions for test/CorpusVectors.t.sol

The corpus is written from bytes literals instead of being committed as files, so editors, git's line-ending
conversion and filesystems that rewrite Unicode names cannot change it under the tests.
"""

from __future__ import annotations

import json
import sys
import tempfile
from collections.abc import Mapping
from pathlib import Path

import canonicalize as cz

REPO = Path(__file__).resolve().parents[2]
GOLDEN_MANIFEST = REPO / "offchain" / "snapshot" / "fixtures" / "manifest.json"
GOLDEN_VECTORS = REPO / "test" / "fixtures" / "corpus_vectors.json"

CAFE_NFD = "cafe\u0301"  # the file name is decomposed on disk; its canonical path is NFC ("café")

CORPUS: dict[str, bytes] = {
    "README.txt": b"Fixture corpus for the novelty judge protocol tests.\n",
    "papers/attention.txt": b"Prior art A: weighting inputs by learned relevance scores.\n",
    f"papers/{CAFE_NFD}.md": (
        "# Caf\u00e9 queue scheduling  \r\n\r\nPrior art B: serve the shortest job first, cafe\u0301 style.\t\r\n\r\n"
    ).encode("utf-8"),
    "papers/results.json": (
        b'{"title": "Prior art C", "year": 2019, "metrics": {"n": 1000.0, "f1": 0.91}, "authors": ["Ng", "Lee"]}'
    ),
    "repos/sorter/README.md": b"# sorter\n\nA stable merge sort.\n",
    "repos/sorter/LICENSE": b"MIT\n",
    "repos/sorter/src/sort.py": b"def merge_sort(xs):\r\n    if len(xs) < 2:\r\n        return xs\r\n",
    "repos/sorter/src/util.py": b"def merge(a, b):\n    return sorted(a + b)\n",
    "notes/idea.txt": "\ufeffA note that starts with a byte-order mark.\n".encode("utf-8"),
    "data/blob.bin": bytes(range(256)),
    "data/empty.txt": b"",
}

# Present on disk, absent from the manifest.
IGNORED: dict[str, bytes] = {
    ".DS_Store": b"\x00\x00\x00\x01Bud1",
    "repos/sorter/.git/HEAD": b"ref: refs/heads/main\n",
    "repos/sorter/src/__pycache__/sort.cpython-313.pyc": b"\xcb\r\r\n\x00\x00\x00\x00",
}
EMPTY_DIRS = ("drafts/unused",)

# Trivially mutated copies of corpus entries, each paired with the entry it duplicates. Canonicalization
# must map each one onto that entry's digest, so the registry's mechanical exact-duplicate check fires.
SUBMISSIONS: dict[str, tuple[str, dict[str, bytes]]] = {
    # Renamed, LF instead of CRLF, NFC instead of NFD, BOM added, trailing whitespace and blank lines changed.
    "dupFile": (
        "papers/caf\u00e9.md",
        {"submission.markdown": (
            "\ufeff# Caf\u00e9 queue scheduling\n\nPrior art B: serve the shortest job first, caf\u00e9 style.\n\n\n"
        ).encode("utf-8")},
    ),
    # Renamed to .txt, pretty-printed, keys reordered, escapes and number spellings changed.
    "dupJson": (
        "papers/results.json",
        {"claim.txt": (
            b'{\r\n  "authors": ["Ng", "Lee"],\r\n  "metrics": {"f1": 9.1e-1, "n": 1000},\r\n'
            b'  "title": "Prior art \\u0043",\r\n  "year": 2019.0\r\n}\r\n'
        )},
    ),
    # The whole repository copied with line endings flipped and OS junk added.
    "dupTree": (
        "repos/sorter",
        {
            "README.md": b"# sorter\r\n\r\nA stable merge sort.\r\n",
            "LICENSE": b"MIT",
            "src/sort.py": b"def merge_sort(xs):\n    if len(xs) < 2:\n        return xs\n",
            "src/util.py": b"def merge(a, b):   \r\n    return sorted(a + b)\r\n",
            ".DS_Store": b"\x00\x00\x00\x01Bud1",
            "src/__pycache__/util.cpython-313.pyc": b"\xcb\r\r\n",
        },
    ),
    "novel": ("", {"novel.txt": b"A genuinely new idea: sort by asking the judges.\n"}),
}

MERKLE_SIZES = range(0, 34)


def write_tree(dst: Path, files: Mapping[str, bytes], empty_dirs: tuple[str, ...] = (), reverse: bool = False) -> Path:
    """Writes `files` under `dst` (in reverse order if asked, to show creation order does not matter)."""
    items = list(files.items())
    for rel, data in reversed(items) if reverse else items:
        path = dst / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    for rel in empty_dirs:
        (dst / rel).mkdir(parents=True, exist_ok=True)
    return dst


def materialize_corpus(dst: Path, reverse: bool = False) -> Path:
    return write_tree(dst, {**CORPUS, **IGNORED}, EMPTY_DIRS, reverse)


def materialize_submissions(dst: Path) -> dict[str, Path]:
    """Writes each submission under dst/<name>/ and returns the path to register (a file or a directory)."""
    out: dict[str, Path] = {}
    for name, (_, files) in SUBMISSIONS.items():
        base = write_tree(dst / name, files)
        out[name] = base / next(iter(files)) if len(files) == 1 else base
    return out


def merkle_case_leaves(n: int) -> list[bytes]:
    """sha256(uint256(i)) for i < n; Solidity recomputes these as sha256(abi.encode(i))."""
    return [cz.sha256(i.to_bytes(32, "big")) for i in range(n)]


def build_golden(workdir: Path) -> tuple[bytes, bytes]:
    """Returns (manifest bytes, vectors bytes) for the fixture corpus."""
    manifest = cz.build_manifest(materialize_corpus(workdir / "corpus"))
    leaves = manifest.leaves
    entries = []
    for i, entry in enumerate(manifest.entries):
        entries.append({
            "index": i,
            "kind": entry.kind_code,
            "path": entry.path,
            "pathHash": cz.to_hex(entry.path_hash),
            "digest": cz.to_hex(entry.digest),
            "leaf": cz.to_hex(entry.leaf),
            "proof": [cz.to_hex(p) for p in cz.merkle_proof(leaves, i)],
        })
    submissions = {}
    for name, path in materialize_submissions(workdir / "submissions").items():
        target = SUBMISSIONS[name][0]
        record: dict[str, object] = {"digest": cz.digest_path(path)["digest"]}
        if target:
            record["entry"] = manifest.index_of(target)
        submissions[name] = record
    vectors = {
        "schema": cz.SCHEMA,
        "profile": manifest.profile,
        "root": cz.to_hex(manifest.root),
        "manifestDigest": cz.to_hex(manifest.digest),
        "entryCount": len(entries),
        "entries": entries,
        "submissions": submissions,
        "merkle": [{"n": n, "root": cz.to_hex(cz.merkle_root(merkle_case_leaves(n)))} for n in MERKLE_SIZES],
    }
    vectors_bytes = (json.dumps(vectors, indent=2, sort_keys=True, ensure_ascii=False) + "\n").encode("utf-8")
    return manifest.to_bytes(), vectors_bytes


def main() -> int:
    with tempfile.TemporaryDirectory() as tmp:
        manifest_bytes, vectors_bytes = build_golden(Path(tmp))
    for path, data in ((GOLDEN_MANIFEST, manifest_bytes), (GOLDEN_VECTORS, vectors_bytes)):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        print(f"wrote {path.relative_to(REPO)} ({len(data)} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
