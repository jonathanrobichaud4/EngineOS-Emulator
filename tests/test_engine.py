"""engine/emu.sh's commands that don't need a firmware: decks, drives, identify, info.

Run as root (the deck commands need it, like on WSL or in the VM), in a scratch data folder.
"""
import hashlib
import io
import json
import os
import subprocess
import tarfile
import tempfile
import unittest

from helpers import ROOT, emu


def enginex_img(bundle):
    """EngineX's Update .img: a 128-byte header (magic, SHA-256, model, version), then the bundle."""
    head = "ENGINEX_DATA_BUNDLE_IMG_V1\n%s\nSCLIVE4\n5.4.0.4\n" % hashlib.sha256(bundle).hexdigest()
    return head.encode().ljust(128, b"\0") + bundle


def elf(machine):
    """The start of an ELF file for this CPU (e_machine: 40 is 32-bit ARM, 183 64-bit)."""
    return b"\x7fELF" + bytes(12) + b"\x03\0" + bytes([machine, 0])


@unittest.skipUnless(os.geteuid() == 0, "needs root (sudo tests/run.sh)")
class Decks(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.d = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()

    def profiles(self):
        return [line.split("\t") for line in emu("profiles", data=self.d).splitlines()]

    def test_lifecycle(self):
        self.assertEqual(self.profiles(), [])
        emu("profile", "new", "stock", data=self.d)
        emu("profile", "new", "p4", "jc11s", data=self.d)
        self.assertEqual(self.profiles(), [["p4", "no", "", "JC11S", "no"], ["stock", "no", "", "JP21", "no"]])
        emu("profile", "rename", "p4", "prime", data=self.d)
        emu("profile", "model", "prime", "JC11", data=self.d)
        self.assertEqual(emu("profile", "model", "prime", data=self.d).strip(), "JC11")
        emu("profile", "delete", "stock", data=self.d)
        self.assertEqual([p[0] for p in self.profiles()], ["prime"])
        info = json.loads(emu("--profile", "prime", "info", "--json", data=self.d))
        self.assertEqual((info["product"], info["product_name"], info["setup"], info["running"]), ("JC11", "Prime 4", False, False))
        self.assertEqual([m["code"] for m in info["models"]], ["JP21", "JC11S", "JC11"])

    def test_refuses(self):
        emu("profile", "new", "a", data=self.d)
        for args in (["profile", "new", "a"], ["profile", "new", "b c"], ["profile", "new", "b", "XX99"],
                     ["profile", "rename", "nope", "x"], ["product", "XX99"]):
            with self.subTest(args):
                with self.assertRaises(AssertionError):
                    emu(*args, data=self.d)

    def test_drives(self):
        music = os.path.join(self.d, "Music")
        os.mkdir(music)
        emu("drive", "add", music, data=self.d)
        emu("drive", "add", self.d, "--sd", "--label", "CARD", data=self.d)
        with self.assertRaises(AssertionError):
            emu("drive", "type", "Music", "sd", data=self.d)  # one SD slot
        emu("drive", "rename", "Music", "TUNES", data=self.d)
        drives = json.loads(emu("drive", "list", "--json", data=self.d))
        self.assertEqual([(x["label"], x["kind"], x["ok"]) for x in drives], [("TUNES", "usb", True), ("CARD", "sd", True)])
        emu("drive", "remove", "CARD", data=self.d)
        emu("drive", "type", "TUNES", "sd", data=self.d)
        self.assertEqual(json.loads(emu("info", "--json", data=self.d))["drives"][0]["kind"], "sd")

    def test_network(self):
        emu("profile", "new", "p4", "JC11S", data=self.d)
        self.assertEqual(emu("--profile", "p4", "network", "name", data=self.d).strip(), "PRIME4PLUS")  # the model's
        emu("--profile", "p4", "network", "name", "BOOTH-LEFT", data=self.d)
        info = json.loads(emu("--profile", "p4", "info", "--json", data=self.d))
        self.assertEqual((info["network"]["name"], info["network"]["mode"]), ("BOOTH-LEFT", "lan"))
        emu("network", "local", data=self.d)
        self.assertEqual(json.loads(emu("info", "--json", data=self.d))["network"]["mode"], "local")
        emu("network", "on", data=self.d)
        self.assertEqual(json.loads(emu("info", "--json", data=self.d))["network"]["mode"], "lan")
        with self.assertRaises(AssertionError):
            emu("--profile", "p4", "network", "name", "has space", data=self.d)

    def test_identify(self):
        def make(name, data):
            p = os.path.join(self.d, name)
            with open(p, "wb") as f:
                f.write(data)
            return p

        def tgz(name, members):
            p = os.path.join(self.d, name)
            with tarfile.open(p, "w:gz") as t:
                for m in members:
                    ti = tarfile.TarInfo(m)
                    ti.size = 2
                    t.addfile(ti, io.BytesIO(b"{}"))
            return p

        cases = {make("fw.img", b"AZ0x" + bytes(60)): "firmware", make("p4.img", b"AZ01" + bytes(60)): "firmware",
                 make("ex.img", enginex_img(b"x")): "enginex", make("other.img", b"hsqs" + bytes(60)): "unknown",
                 make("up.exe", b"MZ" + bytes(60)): "firmware",
                 make("up.zip", b"PK\x03\x04" + bytes(60)): "firmware", make("x.txt", b"hi"): "unknown",
                 tgz("mod.tar.gz", ["m/mod.json", "m/main.qml"]): "mod", tgz("bundle.tar.gz", ["b/install.sh"]): "enginex"}
        for path, want in cases.items():
            with self.subTest(os.path.basename(path)):
                self.assertEqual(emu("identify", path, data=self.d).strip(), want)


@unittest.skipUnless(os.geteuid() == 0, "needs root (sudo tests/run.sh)")
class EngineX(unittest.TestCase):
    """What `setup` and `install` refuse, and with what reason, before they touch the deck."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.d = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()

    def make(self, name, data):
        p = os.path.join(self.d, name)
        with open(p, "wb") as f:
            f.write(data)
        return p

    def refused(self, why, *args):
        with self.assertRaises(AssertionError) as e:
            emu(*args, data=self.d)
        self.assertIn(why, str(e.exception))
        self.assertFalse(os.path.exists(os.path.join(self.d, "rootfs/data/enginex")))

    def test_setup_mixups(self):
        img, fw = self.make("ex.img", enginex_img(b"x")), self.make("fw.img", b"AZ0x" + bytes(60))
        self.refused("is EngineX, not Engine OS firmware", "setup", img)
        self.refused("isn't EngineX", "setup", fw, fw)
        self.refused("no such bundle", "setup", fw, os.path.join(self.d, "nope.img"))

    def sh(self, script, *args):
        """Runs bash with the emulator's functions loaded and a deck whose Engine is 5.4.0."""
        r = os.path.join(self.d, "rootfs")
        os.makedirs(os.path.join(r, "usr/Engine"), exist_ok=True)
        os.makedirs(os.path.join(r, "data/enginex"), exist_ok=True)
        with open(os.path.join(r, "usr/Engine/Engine"), "wb") as f:
            f.write(elf(40) + b"\0\x015.4.0.37ba517494\0")
        code = f'set -euo pipefail; ENGINE={ROOT}/engine; PROFILE=; for l in common firmware run; do . "$ENGINE/lib/$l.sh"; done; '
        env = dict(os.environ, EMU_DATA=self.d, EMU_ROOTFS="")
        env.pop("EMU_HOOK", None)
        p = subprocess.run(["bash", "-c", code + script, "sh", *args], capture_output=True, text=True, env=env)
        return p.returncode, p.stdout + p.stderr

    def bundle(self, name, version="5.4.0.4", model="SCLIVE4", machine=40):
        b = os.path.join(self.d, name)
        os.makedirs(os.path.join(b, "lib"))
        for path, data in (("version.txt", version.encode()), ("model", model.encode()), ("lib/libengine-ui-hook.so", elf(machine))):
            with open(os.path.join(b, path), "wb") as f:
                f.write(data)
        return b

    def test_check_bundle(self):
        self.assertEqual(self.sh('check_bundle "$1"', self.bundle("ok")), (0, ""))
        for name, kw, why in (("old", {"version": "5.3.0.5"}, "made for Engine OS 5.3.0, and this deck has 5.4.0"),
                              ("g2", {"model": "PRIME4G2"}, "is for the PRIME4G2"), ("cpu", {"machine": 183}, "another processor")):
            with self.subTest(name):
                code, out = self.sh('check_bundle "$1"', self.bundle(name, **kw))
                self.assertEqual(code, 1)
                self.assertIn(why, out)
        # a Prime 4+ takes its own EngineX and, as before, the SC LIVE 4's
        for model in ("PRIME4PLUS", "SCLIVE4"):
            self.assertEqual(self.sh('PRODUCT=JC11S; check_bundle "$1"', self.bundle("p4" + model, model=model)), (0, ""))

    def test_env_file(self):
        show = 'hook=; hook_env=(); enginex_env; echo "$hook"; printf "%s\n" "${hook_env[@]}"'
        self.assertEqual(self.sh(show), (0, "/data/enginex/bundle/lib/libengine-ui-hook.so\n\n"))
        with open(os.path.join(self.d, "rootfs/data/enginex/ui-scale.env"), "w") as f:
            f.write('# a comment\nENGINEX_UI_SCALE=1.1\nENGINEX_UI_HOOK="/data/mod.so"\nLD_PRELOAD=/x.so\nnot a line\nA=$(id) b')
        self.assertEqual(self.sh(show), (0, "/data/mod.so\nENGINEX_UI_SCALE=1.1\nA=$(id) b\n"))


class Cli(unittest.TestCase):
    def test_models(self):
        self.assertEqual(emu("models").split("\n")[0], "JP21\tSC LIVE 4")

    def test_graphics_is_opengl_only(self):
        # Older apps run `graphics auto|software` before starting a deck; it has to keep working.
        self.assertIn("OpenGL", emu("graphics", "software"))

    def test_help(self):
        out = emu(check=False)
        self.assertIn("sudo ./emu.sh setup FIRMWARE.img", out)


if __name__ == "__main__":
    unittest.main()
