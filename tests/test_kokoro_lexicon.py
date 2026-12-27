"""kokoro-lexicon.py: the inflected forms and respellings Kokoro's lexicon lacks."""

import importlib.util
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "modules/home/ai/kokoro-lexicon.py"
spec = importlib.util.spec_from_file_location("kokoro_lexicon", SCRIPT)
lexicon = importlib.util.module_from_spec(spec)
spec.loader.exec_module(lexicon)

BASE = {
    "finish": "fˈɪnəʃ",
    "wait": "wˈAt",
    "want": "wˈɑnt",
    "stop": "stˈɑp",
    "make": "mˈAk",
    "city": "sˈɪɾi",
    "nix": "nˈɪks",
    "file": "fˈIl",
    "why": "wˌI",
    "fie": "fˈI",
}


class InflectionTests(unittest.TestCase):
    def test_suffixes_follow_misaki(self):
        for word, phones in (
            ("finishes", "fˈɪnəʃᵻz"),
            ("waited", "wˈAɾᵻd"),
            ("wanted", "wˈɑntᵻd"),
            ("stopped", "stˈɑpt"),
            ("stopping", "stˈɑpɪŋ"),
            ("making", "mˈAkɪŋ"),
            ("cities", "sˈɪɾiz"),
            ("file's", "fˈIlz"),
        ):
            self.assertEqual(lexicon.inflected(word, BASE), phones, word)

    def test_unknown_stem(self):
        self.assertIsNone(lexicon.inflected("frobbed", BASE))

    def test_respelling_keeps_one_primary_stress(self):
        self.assertEqual(lexicon.respelled("nix files", BASE), "nˈɪksfˌIlz")
        self.assertEqual(lexicon.respelled("why fie", BASE), "wˈIfˌI")
        self.assertEqual(lexicon.respelled("/kˌubəɹnˈɛtiz/", BASE), "kˌubəɹnˈɛtiz")

    def test_main_writes_what_the_lexicon_lacks(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / "lexicon.txt").write_text(
                "".join(f"{w} {' '.join(p)}\n" for w, p in BASE.items())
                + "".join(f"{c} {c}\n" for c in "abcdefghijklmnopqrstuvwxyz"),
                encoding="utf-8",
            )
            (tmp / "words").write_text(
                "finish\nfinishes\nwaited\nfrobbed\n", encoding="latin-1"
            )
            (tmp / "respellings").write_text(
                "# comment\nnixfiles: nix files\n", encoding="utf-8"
            )
            lexicon.main(
                tmp / "lexicon.txt", tmp / "words", tmp / "respellings", tmp / "out"
            )
            out = dict(
                line.split(" ", 1)
                for line in (tmp / "out").read_text(encoding="utf-8").splitlines()
            )
        self.assertEqual(out["finishes"], "f ˈ ɪ n ə ʃ ᵻ z")
        self.assertEqual(out["waited"], "w ˈ A ɾ ᵻ d")
        self.assertEqual(out["files"], "f ˈ I l z")  # every word's plural
        self.assertEqual(out["nixfiles"], "n ˈ ɪ k s f ˌ I l z")
        self.assertNotIn("finish", out)
        self.assertNotIn("frobbed", out)


if __name__ == "__main__":
    unittest.main()
