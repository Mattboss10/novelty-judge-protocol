"""Tests for canonicalize.py: normalizers, path rules, Merkle/CID encoding, manifests, determinism across
processes, the near-duplicate defence, the plug-in hook and the CLI. Run with `pytest offchain/snapshot`."""

from __future__ import annotations

import json
import math
import os
import random
import subprocess
import sys
import unicodedata
from pathlib import Path

import pytest

import canonicalize as cz
import fixture_corpus as fc

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "canonicalize.py"


def run_cli(*args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[bytes]:
    full_env = {"PATH": os.environ.get("PATH", "")}
    full_env.update(env or {})
    return subprocess.run([sys.executable, "-I", str(SCRIPT), *args], capture_output=True, env=full_env, timeout=120)


def text(data: str) -> bytes | None:
    return cz.normalize_text(data.encode("utf-8"))


def canon(data: bytes, name: str = "") -> cz.Canonical:
    return cz.canonicalize_bytes(data, name)


@pytest.fixture
def corpus(tmp_path: Path) -> Path:
    return fc.materialize_corpus(tmp_path / "corpus")


@pytest.fixture
def manifest(corpus: Path) -> cz.Manifest:
    return cz.build_manifest(corpus)


# ================================================================================================ text/v1

@pytest.mark.parametrize(
    "variant",
    [
        "Hello\n\nWorld\n",
        "Hello\r\n\r\nWorld\r\n",  # CRLF
        "Hello\r\rWorld\r",  # classic Mac CR
        "\ufeffHello\n\nWorld\n",  # BOM
        "\ufeff\ufeffHello\n\nWorld",  # repeated BOM, no final newline
        "Hello   \n\t\nWorld\t \n\n\n",  # trailing whitespace and blank lines
    ],
)
def test_text_collapses_encoding_noise(variant: str) -> None:
    assert text(variant) == b"Hello\n\nWorld\n"


def test_text_composes_to_nfc() -> None:
    assert text("cafe\u0301\n") == "caf\u00e9\n".encode("utf-8")
    assert text("\u212b") == "\u00c5\n".encode("utf-8")  # ANGSTROM SIGN is a canonical singleton


def test_text_keeps_meaningful_content() -> None:
    src = "  indented\n\n\n  middle\tTab\u00a0\n\u2028end"
    # Leading indentation, inner blank lines, inner tabs, NBSP and U+2028 are content, not noise.
    assert text(src) == (src + "\n").encode("utf-8")


def test_text_empty_and_blank_inputs() -> None:
    assert text("") == b""
    assert text(" \t\r\n\n  \n") == b""


@pytest.mark.parametrize("data", [b"\xff\xfeH\x00i\x00", b"abc\x00def", b"\xc3\x28", b"\xed\xa0\x80"])
def test_text_refuses_binary_and_invalid_utf8(data: bytes) -> None:
    assert cz.normalize_text(data) is None
    assert canon(data) == cz.Canonical("raw/v1", data)


def test_nfc_treats_post_unicode_32_code_points_as_boundaries() -> None:
    # U+1AB0 (Unicode 7.0) has combining class 230 today but is unknown to older tables. Plain NFC would
    # reorder and compose across it on new interpreters only; the pinned rule leaves the run boundaries alone.
    assert cz.nfc("a\u1ab0\u0323") == "a\u1ab0\u0323"
    assert unicodedata.normalize("NFC", "a\u1ab0\u0323") == "\u1ea1\u1ab0"
    # Inert newer code points (emoji) change nothing around them.
    assert cz.nfc("cafe\u0301\U0001f600cafe\u0301") == "caf\u00e9\U0001f600caf\u00e9"


def test_nfc_equals_unicodedata_on_unicode_32_text() -> None:
    rng = random.Random(1234)
    alphabet = [chr(c) for c in range(0x20, 0x250)] + [chr(c) for c in range(0x300, 0x370)]
    alphabet += [chr(c) for c in range(0x1100, 0x11FA)] + ["\uac00", "\u212b", "\u2126", "\u0f73", "\u1e9b"]
    alphabet = [c for c in alphabet if unicodedata.ucd_3_2_0.category(c) != "Cn"]  # e.g. U+0350..U+036F are newer
    assert "\u0357" not in alphabet and "\u0301" in alphabet
    for _ in range(3000):
        s = "".join(rng.choice(alphabet) for _ in range(rng.randint(0, 12)))
        assert cz.nfc(s) == unicodedata.normalize("NFC", s), ascii(s)


# ================================================================================================ json/v1

@pytest.mark.parametrize(
    ("src", "expected"),
    [
        ('{"b": 1, "a": 2}', '{"a":2,"b":1}'),
        ('\ufeff{ "a" : [ 1 , 2 ] }\r\n', '{"a":[1,2]}'),
        ('"caf\\u00e9"', '"caf\u00e9"'),
        ('"cafe\u0301"', '"caf\u00e9"'),
        ('{"cafe\u0301": {"z": null, "y": [true, false]}}', '{"caf\u00e9":{"y":[true,false],"z":null}}'),
        ("1.0", "1"),
        ("1e2", "100"),
        ("-0.0", "0"),
        ("-0", "0"),
        ("0.5", "0.5"),
        ("1E-7", "1e-07"),
        ("9007199254740992.0", "9007199254740992"),
        ("1e16", "1e+16"),  # above 2**53 a float stays a float
        ("12345678901234567890123", "12345678901234567890123"),  # integers stay exact
        ('"\\n\\t\\"\\\\\\/"', '"\\n\\t\\"\\\\/"'),
        ('"\\u0000"', '"\\u0000"'),
    ],
)
def test_json_canonical_form(src: str, expected: str) -> None:
    out = cz.normalize_json(src.encode("utf-8"))
    assert out == expected.encode("utf-8")
    assert canon(src.encode("utf-8")).normalizer == "json/v1"


@pytest.mark.parametrize(
    "src",
    [
        '{"a": 1, "a": 2}',  # duplicate key
        '{"caf\u00e9": 1, "cafe\u0301": 2}',  # duplicate after NFC
        "NaN",
        "[Infinity]",
        "-Infinity",
        "1e400",  # overflows a double
        "[" * (cz.MAX_JSON_DEPTH + 1) + "]" * (cz.MAX_JSON_DEPTH + 1),
        "1" * (cz.MAX_JSON_INT_DIGITS + 1),
        '"\\ud800"',  # lone surrogate
        '{"a": 1} x',
        "{'a': 1}",
        "[1,]",
        '"unterminated',
        "",
        "   ",
        "hello",
    ],
)
def test_json_not_applicable_falls_back_to_text(src: str) -> None:
    data = src.encode("utf-8")
    assert cz.normalize_json(data) is None
    assert canon(data).normalizer == "text/v1"


def test_json_limits_are_inclusive() -> None:
    depth = cz.MAX_JSON_DEPTH
    assert cz.normalize_json(("[" * depth + "]" * depth).encode()) == ("[" * depth + "]" * depth).encode()
    digits = "9" * cz.MAX_JSON_INT_DIGITS
    assert cz.normalize_json(digits.encode()) == digits.encode()
    # Brackets inside strings are not nesting.
    deep_string = '["' + "[{" * 500 + '\\"]"]'
    assert cz.normalize_json(deep_string.encode()) is not None


# ================================================================================================ cascade

PIECES = [
    "a", "Z", "1", "0.5", "-", "e", "true", "null", " ", "\t", "\n", "\r", "\r\n", "\ufeff", "\u00a0", "\u2028",
    "{", "}", "[", "]", '"', ":", ",", "\\", "\\u00e9", "\\ud800", "\u00e9", "e\u0301", "\u1ab0", "\u0323",
    "\U0001f600", "\x00", "NaN",
]


def test_canonical_bytes_are_a_fixed_point() -> None:
    """Re-canonicalizing canonical bytes changes nothing, so an already-canonical copy matches too."""
    rng = random.Random(0x1234)
    for _ in range(4000):
        data = "".join(rng.choice(PIECES) for _ in range(rng.randint(0, 10))).encode("utf-8", "surrogatepass")
        if rng.random() < 0.1:
            data = bytes(rng.randrange(256) for _ in range(rng.randint(0, 8)))
        first = canon(data)
        second = canon(first.data)
        assert second == first, (data, first, second)


def test_cascade_is_content_based_not_extension_based() -> None:
    noisy = b"Hello  \r\nWorld\r\n"
    digests = {canon(noisy, name).digest for name in ("a.txt", "a.bin", "a", "A.JSON", "x.py")}
    assert digests == {cz.sha256(b"Hello\nWorld\n")}


# ================================================================================================ merkle / cid

def reference_root(leaves: list[bytes]) -> bytes:
    if not leaves:
        return cz.sha256(b"")
    while len(leaves) > 1:
        pairs = [leaves[i : i + 2] for i in range(0, len(leaves), 2)]
        leaves = [cz.node_hash(*pair) if len(pair) == 2 else pair[0] for pair in pairs]
    return leaves[0]


@pytest.mark.parametrize("n", range(0, 41))
def test_merkle_roots_and_proofs(n: int) -> None:
    leaves = fc.merkle_case_leaves(n)
    root = cz.merkle_root(leaves)
    assert root == reference_root(leaves)
    for i, leaf in enumerate(leaves):
        proof = cz.merkle_proof(leaves, i)
        assert len(proof) <= math.ceil(math.log2(n)) if n > 1 else proof == []
        assert cz.process_proof(leaf, proof) == root
        assert cz.process_proof(cz.sha256(leaf), proof) != root  # tampered leaf
        if proof:
            bad = list(proof)
            bad[-1] = bytes([bad[-1][0] ^ 1]) + bad[-1][1:]
            assert cz.process_proof(leaf, bad) != root  # tampered sibling
            assert cz.process_proof(leaf, proof[:-1]) != root  # truncated proof
    with pytest.raises(IndexError):
        cz.merkle_proof(leaves, n)


def test_leaf_and_node_encodings_match_solidity() -> None:
    path_hash, digest = cz.sha256(b"papers/a.txt"), cz.sha256(b"content")
    assert cz.leaf_hash(1, path_hash, digest) == cz.sha256(b"\x00\x01" + path_hash + digest)
    assert cz.leaf_hash(2, path_hash, digest) == cz.sha256(b"\x00\x02" + path_hash + digest)
    a, b = sorted([cz.sha256(b"a"), cz.sha256(b"b")])
    assert cz.node_hash(a, b) == cz.node_hash(b, a) == cz.sha256(b"\x01" + a + b)
    assert cz.merkle_root([]) == cz.EMPTY_ROOT == bytes.fromhex(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    )
    with pytest.raises(ValueError):
        cz.leaf_hash(3, path_hash, digest)


def test_cid_v1_raw_matches_ipfs() -> None:
    # `ipfs add --raw-leaves --cid-version 1` of an empty file
    assert cz.cid_v1_raw(cz.sha256(b"")) == "bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku"


# ================================================================================================ paths

def test_entries_are_nfc_and_ordered_by_utf8_bytes(tmp_path: Path) -> None:
    fc.write_tree(tmp_path, {
        "z.txt": b"z", "B.txt": b"b", "a.txt": b"a", "a-b.txt": b"ab", "a/b.txt": b"a/b", "e\u0301.txt": b"e",
    })
    paths = [e.path for e in cz.build_manifest(tmp_path).entries]
    assert paths == ["B.txt", "a", "a-b.txt", "a.txt", "a/b.txt", "z.txt", "\u00e9.txt"]
    # Ordering by component tuples would put "a/b.txt" before "a.txt"; the scheme orders whole paths.
    assert sorted(["a.txt", "a/b.txt"], key=lambda p: tuple(p.split("/"))) == ["a/b.txt", "a.txt"]


def test_names_that_collide_after_nfc_are_rejected(tmp_path: Path) -> None:
    (tmp_path / "caf\u00e9.txt").write_bytes(b"1")
    (tmp_path / "cafe\u0301.txt").write_bytes(b"2")
    with pytest.raises(cz.CanonicalizationError, match="same name after NFC"):
        cz.build_manifest(tmp_path)


def test_symlinks_and_special_files_are_rejected(tmp_path: Path) -> None:
    (tmp_path / "real.txt").write_bytes(b"x")
    (tmp_path / "link.txt").symlink_to(tmp_path / "real.txt")
    with pytest.raises(cz.CanonicalizationError, match="symbolic links"):
        cz.build_manifest(tmp_path)
    (tmp_path / "link.txt").unlink()
    if hasattr(os, "mkfifo"):
        os.mkfifo(tmp_path / "pipe")
        with pytest.raises(cz.CanonicalizationError, match="not a regular file"):
            cz.build_manifest(tmp_path)


@pytest.mark.parametrize("name", [b"back\\slash.txt", b"new\nline.txt", b"\xff\xfe.txt", b"del\x7f.txt"])
def test_unportable_names_are_rejected(tmp_path: Path, name: bytes) -> None:
    fd = os.open(os.path.join(os.fsencode(tmp_path), name), os.O_CREAT | os.O_WRONLY, 0o644)
    os.close(fd)
    with pytest.raises(cz.CanonicalizationError):
        cz.build_manifest(tmp_path)


def test_ignored_names_and_empty_directories_leave_no_trace(tmp_path: Path) -> None:
    fc.write_tree(tmp_path / "a", {"x.txt": b"x"})
    fc.write_tree(tmp_path / "b", {
        "x.txt": b"x", ".git/HEAD": b"ref", "__pycache__/x.pyc": b"\x00", ".DS_Store": b"\x00", "Thumbs.db": b"\x00",
        "only-junk/.DS_Store": b"\x00",
    }, empty_dirs=("empty/deeper",))
    a, b = cz.build_manifest(tmp_path / "a"), cz.build_manifest(tmp_path / "b")
    assert a == b
    assert [e.path for e in b.entries] == ["x.txt"]


def test_commit_rejects_noncanonical_or_conflicting_paths() -> None:
    d = cz.sha256(b"x")
    for bad in ["a//b", "./a", "a/../b", "/a", "a/", "cafe\u0301", ".git/config"]:
        with pytest.raises(cz.CanonicalizationError):
            cz.commit([cz.Entry("file", bad, d, 1, "raw/v1")])
    with pytest.raises(cz.CanonicalizationError, match="both a file and a directory"):
        cz.commit([cz.Entry("file", "a", d, 1, "raw/v1"), cz.Entry("file", "a/b", d, 1, "raw/v1")])
    with pytest.raises(cz.CanonicalizationError, match="duplicate"):
        cz.commit([cz.Entry("file", "a", d, 1, "raw/v1"), cz.Entry("file", "a", d, 1, "raw/v1")])


# ================================================================================================ manifests

def test_golden_files_are_current(tmp_path: Path) -> None:
    """The committed manifest and Solidity vectors are exactly what the fixture spec produces today."""
    manifest_bytes, vectors_bytes = fc.build_golden(tmp_path)
    assert fc.GOLDEN_MANIFEST.read_bytes() == manifest_bytes, "run: python offchain/snapshot/fixture_corpus.py"
    assert fc.GOLDEN_VECTORS.read_bytes() == vectors_bytes, "run: python offchain/snapshot/fixture_corpus.py"


def test_fixture_corpus_shape(manifest: cz.Manifest) -> None:
    kinds = [e.kind for e in manifest.entries]
    assert len(manifest.entries) % 2 == 1, "an odd leaf count exercises node promotion"
    assert kinds.count("tree") == 6 and kinds.count("file") == len(fc.CORPUS)
    by_path = {e.path: e for e in manifest.entries}
    assert by_path["papers/caf\u00e9.md"].normalizer == "text/v1"
    assert by_path["papers/results.json"].normalizer == "json/v1"
    assert by_path["data/blob.bin"].normalizer == "raw/v1"
    assert by_path["repos/sorter"].files == 4 and by_path["repos"].files == 4


def test_manifest_ignores_creation_order_times_and_modes(tmp_path: Path) -> None:
    first = fc.materialize_corpus(tmp_path / "one")
    second = fc.materialize_corpus(tmp_path / "two", reverse=True)
    for i, path in enumerate(sorted(p for p in second.rglob("*") if p.is_file())):
        os.utime(path, (1_000_000 + i, 2_000_000 + i))
        path.chmod(0o600 if i % 2 else 0o755)
    assert cz.build_manifest(first).to_bytes() == cz.build_manifest(second).to_bytes()


def test_manifest_identical_across_processes_hash_seeds_and_locales(corpus: Path, manifest: cz.Manifest) -> None:
    expected = manifest.to_bytes()
    for env in ({"PYTHONHASHSEED": "0"}, {"PYTHONHASHSEED": "1", "LC_ALL": "C"},
                {"PYTHONHASHSEED": "4242", "LC_ALL": "C.UTF-8"}, {"PYTHONHASHSEED": "random", "TZ": "Asia/Tokyo"}):
        result = run_cli("manifest", str(corpus), env=env)
        assert result.returncode == 0, result.stderr.decode()
        assert result.stdout == expected, env


def test_directory_digest_is_the_root_of_its_own_manifest(corpus: Path, manifest: cz.Manifest) -> None:
    for entry in manifest.entries:
        if entry.kind == "tree":
            assert cz.build_manifest(corpus / entry.path).root == entry.digest
            assert cz.digest_path(corpus / entry.path)["digest"] == cz.to_hex(entry.digest)
    assert cz.digest_path(corpus)["digest"] == cz.to_hex(manifest.root)


def test_manifest_round_trips(manifest: cz.Manifest) -> None:
    data = manifest.to_bytes()
    assert data.endswith(b"\n") and data.count(b"\n") == 1
    assert cz.load_manifest(data) == manifest


def _mutate(manifest: cz.Manifest, edit) -> bytes:
    obj = manifest.to_json()
    edit(obj)
    return cz.canonical_json(obj) + b"\n"


def _flip(hex32: str) -> str:
    return hex32[:-1] + ("0" if hex32[-1] != "0" else "1")


@pytest.mark.parametrize(
    ("edit", "message"),
    [
        (lambda m: m["entries"][2].update(digest=_flip(m["entries"][2]["digest"])), "root"),
        (lambda m: m.update(root=_flip(m["root"])), "root"),
        (lambda m: m["entries"].__setitem__(slice(0, 2), m["entries"][1::-1]), "differs"),
        (lambda m: m["entries"].pop(1), "entries"),
        (lambda m: m["entries"].append({**m["entries"][1], "path": "zzz"}), "entries"),
        (lambda m: m["entries"][1].update(files=99), "differs"),
        (lambda m: m["entries"][0].update(pathHash=_flip(m["entries"][0]["pathHash"])), "differs"),
        (lambda m: m["entries"][0].update(cid="bafkrei"), "differs"),
        (lambda m: m["entries"][0].update(size=-1), "size"),
        (lambda m: m["entries"][0].update(normalizer="yaml/v1"), "normalizer"),
        (lambda m: m["entries"][0].update(kind="blob"), "kind"),
        (lambda m: m["entries"][0].update(extra=1), "keys"),
        (lambda m: m.update(schema="novelty-manifest/v2"), "schema"),
        (lambda m: m.update(profile="nope/v1"), "--plugin"),
        (lambda m: m["entries"][8].update(path="papers/cafe\u0301.md"), "canonical"),
        (lambda m: m["entries"][0].update(path=".git/README.txt"), "ignores"),
    ],
)
def test_load_manifest_rejects_tampering(manifest: cz.Manifest, edit, message: str) -> None:
    with pytest.raises(cz.ManifestError, match=message):
        cz.load_manifest(_mutate(manifest, edit))


@pytest.mark.parametrize(
    "transform",
    [
        lambda b: b[:-1],  # final newline missing
        lambda b: json.dumps(json.loads(b), indent=1, sort_keys=True, ensure_ascii=False).encode() + b"\n",
        lambda b: json.dumps(json.loads(b), separators=(",", ":"), sort_keys=True).encode() + b"\n",  # \u escapes
        lambda b: b.replace(b'{"entries"', b'{"schema":"x","entries"', 1),  # duplicate key
    ],
)
def test_load_manifest_requires_the_canonical_bytes(manifest: cz.Manifest, transform) -> None:
    with pytest.raises(cz.ManifestError):
        cz.load_manifest(transform(manifest.to_bytes()))


# ================================================================================================ the protocol property

def test_trivially_mutated_copies_hit_the_mechanical_check(tmp_path: Path, manifest: cz.Manifest) -> None:
    """Each fixture submission differs byte-wise from its corpus entry but has the same digest, so a
    challenger's counter-example satisfies the registry's `ce.digest == submissionCid` check."""
    submissions = fc.materialize_submissions(tmp_path / "subs")
    for name, (target, files) in fc.SUBMISSIONS.items():
        digest = cz.digest_path(submissions[name])["digest"]
        if not target:
            assert digest not in {cz.to_hex(e.digest) for e in manifest.entries}
            continue
        counter_example = manifest.prove(target)
        assert counter_example["digest"] == digest, name
        assert cz.process_proof(bytes.fromhex(counter_example["leaf"][2:]),
                                [bytes.fromhex(p[2:]) for p in counter_example["proof"]]) == manifest.root
        if len(files) == 1:
            assert next(iter(files.values())) != fc.CORPUS.get(target, b""), "the copy must differ byte-wise"


def test_meaningful_edits_are_not_collapsed(tmp_path: Path, corpus: Path, manifest: cz.Manifest) -> None:
    corpus_digests = {e.digest for e in manifest.entries}
    edited = fc.CORPUS[f"papers/{fc.CAFE_NFD}.md"].replace(b"shortest", b"longest")
    assert canon(edited).digest not in corpus_digests

    # Renaming one file inside a copied repository changes the tree digest, so the copy is no longer an
    # exact duplicate and goes to the arbiter; the renamed file still matches its corpus file entry, which is
    # the evidence the challenger cites.
    copy = fc.write_tree(tmp_path / "copy", {
        k.removeprefix("repos/sorter/").replace("util.py", "helpers.py"): v
        for k, v in fc.CORPUS.items() if k.startswith("repos/sorter/")
    })
    tree = cz.digest_path(copy)["digest"]
    assert tree != cz.to_hex(manifest.entries[manifest.index_of("repos/sorter")].digest)
    renamed = cz.digest_path(copy / "src" / "helpers.py")["digest"]
    assert renamed == cz.to_hex(manifest.entries[manifest.index_of("repos/sorter/src/util.py")].digest)


# ================================================================================================ plug-in hook

PLUGIN = '''
import ast
import sys

import canonicalize as cz

NAME = f"python-ast-example-{sys.version_info[0]}{sys.version_info[1]}/v1"  # ast.unparse output varies by version


def python_ast(data):
    try:
        return (ast.unparse(ast.parse(data.decode("utf-8"))) + "\\n").encode("utf-8")
    except (UnicodeDecodeError, SyntaxError, ValueError):
        return None


cz.register_normalizer(NAME, python_ast)
cz.register_profile(cz.Profile(
    id="code-example/v1",
    cascade=cz.DEFAULT_PROFILE.cascade,
    by_extension=((".py", (NAME, "text/v1", "raw/v1")),),
))
'''


def test_plugin_adds_a_structural_normalizer(tmp_path: Path) -> None:
    plugin = tmp_path / "ast_plugin.py"
    plugin.write_text(PLUGIN)
    one = fc.write_tree(tmp_path / "one", {"m.py": b"x = 'a'  # a comment\ndef f( y ):\n    return y+1\n"})
    two = fc.write_tree(tmp_path / "two", {"m.py": b'x = "a"\n\n\ndef f(y):\n    return (y + 1)\n'})

    def digest(path: Path, *extra: str) -> dict:
        result = run_cli("digest", str(path), *extra)
        assert result.returncode == 0, result.stderr.decode()
        return json.loads(result.stdout)

    plain = [digest(p / "m.py")["digest"] for p in (one, two)]
    structural = [digest(p / "m.py", "--plugin", str(plugin), "--profile", "code-example/v1") for p in (one, two)]
    assert plain[0] != plain[1], "the default profile only removes encoding noise"
    assert structural[0]["digest"] == structural[1]["digest"], "the plug-in collapses formatting and comments"
    assert structural[0]["normalizer"].startswith("python-ast-example-")

    # A manifest names its profile; reading it needs the plug-in that defines that profile.
    out = tmp_path / "manifest.json"
    built = run_cli("manifest", str(one), "-o", str(out), "--plugin", str(plugin), "--profile", "code-example/v1")
    assert built.returncode == 0, built.stderr.decode()
    assert json.loads(out.read_bytes())["profile"] == "code-example/v1"
    without = run_cli("verify", str(out))
    assert without.returncode == 1 and b"--plugin" in without.stderr
    with_plugin = run_cli("verify", str(out), "--dir", str(one), "--plugin", str(plugin))
    assert with_plugin.returncode == 0, with_plugin.stderr.decode()


def test_registered_ids_are_immutable() -> None:
    with pytest.raises(ValueError, match="immutable"):
        cz.register_normalizer("text/v1", lambda data: data)
    cz.register_normalizer("text/v1", cz.normalize_text)  # re-registering the same function is a no-op
    with pytest.raises(ValueError, match="immutable"):
        cz.register_profile(cz.Profile(id="default/v1", cascade=("text/v1", "raw/v1")))
    with pytest.raises(ValueError, match="name/v1"):
        cz.register_normalizer("NoVersion", lambda data: data)
    with pytest.raises(ValueError, match="end with raw/v1"):
        cz.register_profile(cz.Profile(id="lossy-test/v1", cascade=("text/v1",)))
    with pytest.raises(ValueError, match="unknown normalizers"):
        cz.register_profile(cz.Profile(id="unknown-test/v1", cascade=("missing/v1", "raw/v1")))
    with pytest.raises(ValueError, match="lowercase ASCII"):
        cz.register_profile(cz.Profile(id="ext-test/v1", cascade=("raw/v1",), by_extension=((".PY", ("raw/v1",)),)))
    with pytest.raises(cz.CanonicalizationError, match="not registered"):
        cz.get_profile(cz.Profile(id="ghost/v1", cascade=("raw/v1",)))


# ================================================================================================ CLI

def test_cli_round_trip(tmp_path: Path, corpus: Path, manifest: cz.Manifest) -> None:
    out = tmp_path / "m.json"
    built = run_cli("manifest", str(corpus), "-o", str(out))
    assert built.returncode == 0, built.stderr.decode()
    assert out.read_bytes() == manifest.to_bytes()
    assert cz.to_hex(manifest.root).encode() in built.stderr
    assert cz.to_hex(manifest.digest).encode() in built.stderr

    proved = run_cli("prove", str(out), "papers/cafe\u0301.md")  # NFD input is accepted and normalized
    assert proved.returncode == 0, proved.stderr.decode()
    ce = json.loads(proved.stdout)
    assert ce["path"] == "papers/caf\u00e9.md" and ce["kind"] == cz.ENTRY_FILE
    assert ce["leaf"] == cz.to_hex(cz.leaf_hash(ce["kind"], cz.sha256(ce["path"].encode()), bytes.fromhex(ce["digest"][2:])))
    assert ce["proof"] == [cz.to_hex(p) for p in cz.merkle_proof(manifest.leaves, ce["index"])]

    assert run_cli("verify", str(out), "--dir", str(corpus)).returncode == 0
    assert run_cli("prove", str(out), "papers/missing.txt").returncode == 1


def test_cli_verify_reports_changed_added_and_removed_files(tmp_path: Path, corpus: Path) -> None:
    out = tmp_path / "m.json"
    assert run_cli("manifest", str(corpus), "-o", str(out)).returncode == 0
    (corpus / "papers" / "attention.txt").write_bytes(b"edited after publication\n")
    (corpus / "notes" / "new.txt").write_bytes(b"new\n")
    (corpus / "data" / "blob.bin").unlink()
    result = run_cli("verify", str(out), "--dir", str(corpus))
    assert result.returncode == 1
    report = result.stderr.decode()
    assert "~ papers/attention.txt" in report and "+ notes/new.txt" in report and "- data/blob.bin" in report


def test_cli_errors_are_reported_not_raised(tmp_path: Path) -> None:
    fc.write_tree(tmp_path / "c", {"a.txt": b"a"})
    (tmp_path / "c" / "link").symlink_to(tmp_path / "c" / "a.txt")
    result = run_cli("manifest", str(tmp_path / "c"))
    assert result.returncode == 1 and result.stderr.startswith(b"error:")
    bad = tmp_path / "bad.json"
    bad.write_bytes(b"{}")
    result = run_cli("verify", str(bad))
    assert result.returncode == 1 and b"expected keys" in result.stderr
