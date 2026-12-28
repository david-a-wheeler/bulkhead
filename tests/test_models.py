#!/usr/bin/env python3
"""tests/test_models.py: the checks manage_models.py owns: that check
accepts good entries and refuses each kind of bad one, that the queries
and the llama-swap config render correctly, and that a load-and-dump
round trip keeps the list (including notes). Run by ci.sh.

These port the cases tests/test_host_models.sh ran against the old awk
checker, restated for the list's real fields (files/generated/notes)
instead of its "# file:" comments.
"""
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from argparse import Namespace

import yaml

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import manage_models as mm  # noqa: E402

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
Z64 = "0" * 64


def file_entry(path="m.gguf", sha=Z64, license="apache-2.0",
               url="https://example.com/m.gguf"):
    return {"path": path, "sha256": sha, "license": license, "url": url}


def generalist(cmd="${llama-server} --model ${models-dir}/m.gguf --ctx-size 4096", **kw):
    m = {"cmd": cmd, "proxy": "${proxy}",
         "capabilities": {"context": 4096, "out": ["text"]},
         "metadata": {"max_tokens": 4096},
         "files": [file_entry()]}
    m.update(kw)
    return m


def specialist(cmd="${sd-server} --diffusion-model ${models-dir}/m.gguf", **kw):
    m = {"cmd": cmd, "proxy": "${specialist-proxy}", "ttl": 300,
         "capabilities": {"in": ["text"], "out": ["image"]},
         "files": [file_entry()]}
    m.update(kw)
    return m


def data(*models):
    return {"models": {name: m for name, m in models}}


class CheckAcceptsGood(unittest.TestCase):
    def test_good_entries(self):
        d = data(("m", generalist()),
                 ("m-img", specialist()),
                 ("m-vision", generalist(cmd="${llama-server} --model ${models-dir}/v.gguf --ctx-size 4096",
                                         capabilities={"in": ["text", "image"], "out": ["text"]},
                                         files=[file_entry(path="v.gguf",
                                                           url="https://example.com/v.gguf")])))
        self.assertEqual(mm.check(d), [])

    def test_default_may_be_absent(self):
        self.assertIsNone(mm.default_name(data(("m", generalist()))))

    def test_shared_file_listed_the_same_way(self):
        e = file_entry()
        d = data(("m", generalist(files=[e])),
                 ("n", generalist(cmd="${llama-server} --model ${models-dir}/m.gguf --ctx-size 4096",
                                  files=[e])))
        self.assertEqual(mm.check(d), [])
        self.assertEqual(len(mm.model_files(d)), 1)

    def test_split_gguf_listing_every_part(self):
        parts = [file_entry(path="d/p-0000%d-of-00003.gguf" % i,
                            url="https://example.com/p-0000%d-of-00003.gguf" % i)
                 for i in (1, 2, 3)]
        d = data(("p", generalist(cmd="${llama-server} --model ${models-dir}/d/p-00001-of-00003.gguf",
                                  files=parts)))
        self.assertEqual(mm.check(d), [])

    def test_generated_chat_template(self):
        d = data(("g", generalist(
            cmd="${llama-server} --model ${models-dir}/g.gguf --chat-template "
                "${models-dir}/g.chat-template.jinja --ctx-size 4096",
            files=[file_entry(path="g.gguf", url="https://example.com/g.gguf")],
            generated=["g.chat-template.jinja"])))
        self.assertEqual(mm.check(d), [])
        self.assertEqual(mm.generated_files(d), ["g.chat-template.jinja"])


class CheckRefusesBad(unittest.TestCase):
    def assertRefused(self, d, label):
        self.assertNotEqual(mm.check(d), [], "check accepted %s" % label)

    def test_top_level(self):
        d = data(("m", generalist()))
        d["apiKeys"] = ["sk-x"]
        self.assertRefused(d, "a top-level apiKeys")
        d = data(("m", generalist()))
        d["notes"] = "x"
        self.assertRefused(d, "a top-level notes (the warning is a comment, not a field)")

    def test_bad_cmd(self):
        for cmd, label in [
            ("/bin/sh -c evil", "a cmd with no macro"),
            ("${llama-server} --model ${models-dir}/n.gguf --host 0.0.0.0", "--host"),
            ("${other} --model ${models-dir}/n.gguf", "an unknown macro"),
        ]:
            self.assertRefused(data(("n", generalist(
                cmd=cmd, files=[file_entry(path="n.gguf", url="https://example.com/n.gguf")]))),
                label)

    def test_proxy(self):
        self.assertRefused(data(("n", generalist(proxy="http://127.0.0.1:1234"))),
                           "a wrong proxy")
        d = data(("n", generalist()))
        del d["models"]["n"]["proxy"]
        self.assertRefused(d, "a missing proxy")
        self.assertRefused(data(("n", generalist(proxy="${specialist-proxy}"))),
                           "a generalist with the specialist proxy")
        self.assertRefused(data(("n", specialist(proxy="${proxy}"))),
                           "a specialist with the generalist proxy")

    def test_specialist_rules(self):
        base = dict(cmd="${sd-server} --diffusion-model ${models-dir}/m.gguf",
                    proxy="${specialist-proxy}", files=[file_entry()])
        self.assertRefused(data(("n", dict(base, ttl=300))),
                           "a specialist with no capabilities.out")
        for ttl in (None, 0, 7200):
            m = dict(base, capabilities={"out": ["image"]})
            if ttl is not None:
                m["ttl"] = ttl
            self.assertRefused(data(("n", m)), "a specialist with ttl %r" % ttl)

    def test_generalist_rules(self):
        self.assertRefused(data(("n", generalist(capabilities={"out": ["image"]}))),
                           "a generalist whose out is [image]")
        self.assertRefused(data(("n", generalist(ttl=600))), "a generalist with a ttl")

    def test_ram_must_be_a_mapping_with_a_total(self):
        self.assertEqual(
            mm.check(data(("n", generalist(ram={"total": "~40 GiB"})))), [])
        for ram in ("~40 GiB", "", {}, {"total": ""}, {"base": "x"}, 5, ["x"]):
            self.assertRefused(data(("n", generalist(ram=ram))), "ram %r" % ram)

    def test_default_rules(self):
        self.assertRefused(data(("n", specialist(metadata={"default": True}))),
                           "a specialist as the default")
        self.assertRefused(data(
            ("m", generalist(metadata={"max_tokens": 1, "default": True})),
            ("n", generalist(cmd="${llama-server} --model ${models-dir}/n.gguf --ctx-size 4096",
                             files=[file_entry(path="n.gguf",
                                               url="https://example.com/n.gguf")],
                             metadata={"max_tokens": 1, "default": True}))),
            "two defaults")

    def test_macros_forbidden(self):
        self.assertRefused(data(("n", generalist(macros={"llama-server": "/bin/sh"}))),
                           "a model with its own macros")

    def test_model_name(self):
        self.assertRefused(data(("bad name", generalist())), "a name with a space")

    def test_top_level_allows_archive(self):
        d = data(("m", generalist()))
        d["archive"] = {"old": generalist()}
        self.assertEqual(mm.check(d), [])

    def test_archive_must_be_a_mapping(self):
        d = data(("m", generalist()))
        d["archive"] = "nope"
        self.assertNotEqual(mm.check(d), [])


class CheckRefusesBadFiles(unittest.TestCase):
    def refused(self, entry, cmd_path="m.gguf"):
        d = data(("m", generalist(
            cmd="${llama-server} --model ${models-dir}/%s --ctx-size 4096" % cmd_path,
            files=[entry])))
        self.assertNotEqual(mm.check(d), [], "check accepted files entry %r" % entry)

    def test_bad_entries(self):
        self.refused({"path": "m.gguf", "sha256": Z64, "license": "apache-2.0"})  # no url
        self.refused(file_entry(url="http://example.com/m.gguf"))
        self.refused(file_entry(url="https://example.com/other.gguf"))
        self.refused(file_entry(sha="0" * 65))
        self.refused(file_entry(sha="A" * 64))
        self.refused(file_entry(license='apache"2'))
        self.refused(file_entry(url="https://example.com/m.gguf?x=$y"))
        self.refused(file_entry(path="m.bin", url="https://example.com/m.bin"))
        self.refused(file_entry(path="../m.gguf"))
        self.refused(file_entry(path="a/b/m.gguf"))

    def test_file_cmd_mismatch(self):
        # A file listed but not used, and a file used but not listed.
        self.assertNotEqual(mm.check(data(("m", generalist(
            files=[file_entry(path="x.gguf", url="https://example.com/x.gguf")])))), [])
        self.assertNotEqual(mm.check(data(("m", generalist(files=[])))), [])

    def test_split_gguf_missing_or_wrong_part(self):
        parts = [file_entry(path="d/p-0000%d-of-00003.gguf" % i,
                            url="https://example.com/p-0000%d-of-00003.gguf" % i)
                 for i in (1, 2, 3)]
        self.assertNotEqual(mm.check(data(("p", generalist(
            cmd="${llama-server} --model ${models-dir}/d/p-00001-of-00003.gguf",
            files=[parts[0], parts[2]])))), [])
        self.assertNotEqual(mm.check(data(("p", generalist(
            cmd="${llama-server} --model ${models-dir}/d/p-00002-of-00003.gguf",
            files=parts)))), [])

    def test_shared_file_listed_differently(self):
        self.assertNotEqual(mm.check(data(
            ("m", generalist(files=[file_entry(sha="a" * 64)])),
            ("n", generalist(cmd="${llama-server} --model ${models-dir}/m.gguf --ctx-size 4096",
                             files=[file_entry(sha="b" * 64)])))), [])


class Queries(unittest.TestCase):
    def test_roles_and_default(self):
        d = data(("m", generalist()),
                 ("img", specialist()),
                 ("def", generalist(cmd="${llama-server} --model ${models-dir}/d.gguf --ctx-size 4096",
                                    files=[file_entry(path="d.gguf",
                                                      url="https://example.com/d.gguf")],
                                    metadata={"max_tokens": 1, "default": True})))
        self.assertEqual(mm.roles(d), [("m", "generalist"), ("img", "specialist"),
                                       ("def", "generalist")])
        self.assertEqual(mm.default_name(d), "def")


class Render(unittest.TestCase):
    def render(self, d):
        return mm.render_config(d, "sk-test", "/llama-server", "/sd-server", 8999, 8998,
                                "/models")

    def test_matches_what_pi_and_compart_need(self):
        # The config check_llama_swap_config.py asserts: llama-swap isn't in
        # ci.sh, so this stands in for it.
        d = data(
            ("g", generalist(cmd="${llama-server} --model ${models-dir}/g.gguf --ctx-size 4096",
                             files=[file_entry(path="g.gguf",
                                               url="https://example.com/g.gguf")],
                             metadata={"max_tokens": 2048, "default": True})),
            ("img", specialist(cmd="${sd-server} --diffusion-model ${models-dir}/i.gguf",
                               files=[file_entry(path="i.gguf",
                                                 url="https://example.com/i.gguf")])))
        with tempfile.NamedTemporaryFile("w", suffix=".yaml", delete=False) as f:
            f.write(self.render(d))
            path = f.name
        try:
            subprocess.run([sys.executable, "-I",
                            os.path.join(REPO, "tests", "check_llama_swap_config.py"), path],
                           check=True)
        finally:
            os.unlink(path)

    def test_groups_and_macros(self):
        cfg = yaml.safe_load(self.render(data(("g", generalist()), ("img", specialist()))))
        groups = cfg["routing"]["router"]["settings"]["groups"]
        self.assertEqual(set(groups), {"generalists", "specialists"})
        self.assertEqual(sorted(groups["generalists"]["members"]), ["g"])
        self.assertEqual(sorted(groups["specialists"]["members"]), ["img"])
        self.assertIn("--port 8999 ", cfg["macros"]["llama-server"])
        self.assertTrue(cfg["macros"]["sd-server"].endswith("--listen-port 8998"))
        self.assertEqual(cfg["macros"]["models-dir"], "/models")


class ArchiveRestore(unittest.TestCase):
    """remove archives a model under archive:, restore brings it back."""

    def model(self, gguf, default=False):
        m = {"name": gguf,
             "cmd": "${llama-server} --model ${models-dir}/%s --ctx-size 4096" % gguf,
             "proxy": "${proxy}",
             "capabilities": {"context": 4096, "out": ["text"]},
             "metadata": {"max_tokens": 4096},
             "files": [{"path": gguf, "sha256": Z64, "license": "apache-2.0",
                        "url": "https://example.com/%s" % gguf}]}
        if default:
            m["metadata"]["default"] = True
        return m

    def test_remove_archives_and_restore_brings_back(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "models.local.yaml")
            orig = mm.MODELS_FILE
            mm.MODELS_FILE = path
            try:
                mm.save({"models": {"i1": self.model("i.gguf", default=True),
                                    "g1": self.model("g.gguf")}}, path)
                mm.cmd_remove(Namespace(name="g1", yes=True))
                d = mm.load(path)
                self.assertNotIn("g1", d["models"])
                self.assertIn("g1", d["archive"])
                mm.cmd_restore(Namespace(name="g1"))
                d = mm.load(path)
                self.assertIn("g1", d["models"])
                self.assertNotIn("archive", d)  # dropped once empty
            finally:
                mm.MODELS_FILE = orig

    def test_restore_of_unknown_name_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "models.local.yaml")
            orig = mm.MODELS_FILE
            mm.MODELS_FILE = path
            try:
                mm.save({"models": {"i1": self.model("i.gguf", default=True)}}, path)
                with self.assertRaises(SystemExit):
                    mm.cmd_restore(Namespace(name="nosuch"))
            finally:
                mm.MODELS_FILE = orig


class RoundTrip(unittest.TestCase):
    def test_notes_survive_a_load_and_dump(self):
        note = "--reasoning-budget caps thinking at 32768 tokens.\nSecond line.\n"
        d = {"models": {"m": dict(generalist(), notes=note)}}
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "models.local.yaml")
            mm.save(d, path)
            with open(path) as f:
                text = f.read()
            # The warning comment goes back on top, and the note is a
            # readable block, not an escaped blob.
            self.assertTrue(text.startswith("#"))
            self.assertIn("removes comments", text)
            self.assertIn("notes: |", text)
            self.assertEqual(mm.load(path), d)


class ListSummary(unittest.TestCase):
    """The one-line facts manage-models.sh list shows beside each model."""

    def test_fmt_ctx(self):
        self.assertEqual(mm.fmt_ctx(1048576), "1M")
        self.assertEqual(mm.fmt_ctx(1572864), "1.5M")
        self.assertEqual(mm.fmt_ctx(262144), "256K")
        self.assertEqual(mm.fmt_ctx(32768), "32K")
        self.assertEqual(mm.fmt_ctx(8192), "8K")
        self.assertIsNone(mm.fmt_ctx(None))
        self.assertIsNone(mm.fmt_ctx(0))
        self.assertIsNone(mm.fmt_ctx(-5))
        self.assertIsNone(mm.fmt_ctx("big"))
        self.assertIsNone(mm.fmt_ctx(True))

    def test_fmt_modality(self):
        self.assertEqual(
            mm.fmt_modality({"capabilities": {"in": ["text", "image"],
                                              "out": ["text"]}}),
            "text+image")
        self.assertEqual(
            mm.fmt_modality({"capabilities": {"in": ["text"], "out": ["text"]}}),
            "text")
        self.assertEqual(mm.fmt_modality(specialist()), "text->image")
        self.assertIsNone(mm.fmt_modality({"capabilities": {"context": 4096}}))
        self.assertIsNone(mm.fmt_modality({}))

    def test_fmt_origin(self):
        self.assertEqual(
            mm.fmt_origin({"metadata": {"company": "Mistral AI", "country": "FR"}}),
            "Mistral AI FR")
        self.assertEqual(mm.fmt_origin({"metadata": {"country": "US"}}), "US")
        self.assertEqual(mm.fmt_origin({"metadata": {"company": "Meta"}}), "Meta")
        self.assertIsNone(mm.fmt_origin({"metadata": {"max_tokens": 100}}))
        self.assertIsNone(mm.fmt_origin({}))

    def test_model_role(self):
        self.assertEqual(mm.model_role(generalist()), "generalist")
        self.assertEqual(mm.model_role(specialist()), "specialist")
        self.assertEqual(mm.model_role({}), "generalist")

    def test_summary_shows_ram_total(self):
        m = generalist(ram={"total": "~40 GiB", "base": "~27 GiB",
                            "kv": "~13 GiB = 1 x 1 x 1 x 1 x 1 bytes"})
        s = mm.model_summary(m)
        self.assertIn("4K ctx", s)                        # generalist's context
        self.assertIn("~40 GiB", s)
        self.assertNotIn("~27 GiB", s)                    # only the total shows
        # No ram: field, so the summary says nothing about RAM.
        self.assertNotIn("~", mm.model_summary(generalist()))

    @staticmethod
    def gguf_header(extra=()):
        """A minimal GGUF v3 header with the keys the RAM estimate reads,
        plus a tokenizer key the parser must stop at. extra holds more
        (key, value bytes) pairs, which land before the tokenizer key."""
        def u32(v):
            return struct.pack("<I", 4) + struct.pack("<I", v)

        def string(v):
            b = v.encode()
            return struct.pack("<I", 8) + struct.pack("<Q", len(b)) + b

        pairs = [
            ("general.architecture", string("testarch")),
            ("testarch.block_count", u32(4)),
            ("testarch.attention.head_count_kv", u32(2)),
            ("testarch.attention.key_length", u32(128)),
            ("testarch.attention.value_length", u32(128)),
        ] + list(extra) + [
            ("tokenizer.ggml.model", string("gpt2")),
        ]
        buf = (b"GGUF" + struct.pack("<I", 3) + struct.pack("<Q", 0)
               + struct.pack("<Q", len(pairs)))
        for k, v in pairs:
            kb = k.encode()
            buf += struct.pack("<Q", len(kb)) + kb + v
        return buf

    def test_ram_fields(self):
        # generalist()'s cmd loads m.gguf with --ctx-size 4096; the file
        # is a real GGUF header padded to exactly 10 MiB.
        buf = self.gguf_header()
        m = generalist()
        with tempfile.TemporaryDirectory() as d:
            with open(os.path.join(d, "m.gguf"), "wb") as f:
                f.write(buf + b"\0" * (10 * 1024 * 1024 - len(buf)))
            ram = mm.ram_fields(m, d)
            # KV: 4 layers x 2 kv heads x (128+128) dims x 4096 tokens x 2
            # bytes, which is 16 MiB, on top of the 10 MiB of weights.
            self.assertEqual(ram["total"],
                             "~" + mm.human_size(10 * 1024 * 1024 + 16 * 1024 * 1024))
            self.assertIn("4 layers x 2 kv heads x 256 dims x 4096 tokens"
                          " x 2 bytes", ram["kv"])
            self.assertIn("(1 model file cmd loads)", ram["base"])
        # Not synced: no files here, so no estimate.
        self.assertIsNone(mm.ram_fields(m, tempfile.mkdtemp()))

    def test_ram_fields_hybrid_layers(self):
        # A hybrid model keeps a fixed-size state in its recurrent layers,
        # so only the layers that keep a per-token cache count. With
        # full_attention_interval = 2 and 4 layers, llama.cpp's rule
        # ((i + 1) % interval != 0 is recurrent) makes layers 2 and 4 the
        # full-attention ones: half the KV of the plain test above.
        m = generalist()
        interval = struct.pack("<I", 4) + struct.pack("<I", 2)
        with tempfile.TemporaryDirectory() as d:
            with open(os.path.join(d, "m.gguf"), "wb") as f:
                f.write(self.gguf_header(
                    extra=[("testarch.full_attention_interval", interval)]))
            ram = mm.ram_fields(m, d)
            self.assertIn("2 of 4 layers x 2 kv heads x 256 dims x 4096"
                          " tokens x 2 bytes", ram["kv"])
        # The header can also name the layers outright; there, layers 2
        # and 4 are recurrent and 1 and 3 keep the cache, same size.
        rec = (struct.pack("<I", 9) + struct.pack("<I", 7)
               + struct.pack("<Q", 4) + bytes([1, 0, 1, 0]))
        with tempfile.TemporaryDirectory() as d:
            with open(os.path.join(d, "m.gguf"), "wb") as f:
                f.write(self.gguf_header(
                    extra=[("testarch.attention.recurrent_layers", rec)]))
            ram = mm.ram_fields(m, d)
            self.assertIn("2 of 4 layers", ram["kv"])

    def test_ram_fields_split_and_no_ctx(self):
        # A split GGUF's parts all count toward the base, and a cmd with
        # no --ctx-size gets no KV part.
        m = generalist(cmd="${llama-server} --model ${models-dir}/d/m-00001-of-00002.gguf")
        with tempfile.TemporaryDirectory() as d:
            os.mkdir(os.path.join(d, "d"))
            for k in (1, 2):
                with open(os.path.join(d, "d", "m-%05d-of-00002.gguf" % k), "wb") as f:
                    f.write(b"x" * 1024)
            ram = mm.ram_fields(m, d)
            self.assertEqual(ram["base"], "~2.0 KiB (2 model files cmd loads)")
            self.assertEqual(ram["kv"], "none (cmd sets no --ctx-size)")
            self.assertEqual(ram["total"], "~2.0 KiB")

    def test_cache_dtype_bytes(self):
        self.assertEqual(mm.cache_dtype_bytes(""), 2)
        self.assertEqual(mm.cache_dtype_bytes("--cache-type-k q8_0"), 1)
        self.assertEqual(mm.cache_dtype_bytes("--cache-type-k f16"), 2)
        self.assertEqual(mm.cache_dtype_bytes("--cache-type-k q4_0"), 2)  # unknown: F16's size

    def test_summary_includes_origin(self):
        m = generalist(metadata={"company": "Alibaba", "country": "CN",
                                 "max_tokens": 4096})
        self.assertIn("Alibaba CN", mm.model_summary(m))

