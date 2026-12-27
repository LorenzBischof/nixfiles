"""Write the words Kokoro's lexicon lacks, for sherpa-onnx to load after it.

sherpa-onnx 2 looks each word up in the lexicon and silently drops one it
lacks. The model's lexicon-us-en.txt holds misaki's dictionaries, whose
inflected forms misaki derives when it reads: "finishes", "opened", "gets",
"that's" are missing, so they went unsaid. This derives them the way misaki
does (misaki/en.py: stem_s, stem_ed, stem_ing) for each word of WORDS the
lexicon lacks, and the plural of every lexicon word, then adds RESPELLINGS
(its header has the format) and their plurals, which win over the lexicon.

Usage: kokoro-lexicon LEXICON WORDS RESPELLINGS OUT
"""

import re
import sys

STRESS = "ˈˌ"
US_TAUS = frozenset("AIOWYiuæɑəɛɪɹʊʌ")


def load(path):
    lexicon = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            word, *phones = line.split()
            if phones:
                lexicon.setdefault(word.lower(), "".join(phones))
    return lexicon


def plural_of(word):
    """The plural's spelling: "boxes", "cities", "repos"."""
    if re.search(r"(s|x|z|ch|sh)$", word):
        return word + "es"
    if re.search(r"[^aeiou]y$", word):
        return word[:-1] + "ies"
    return word + "s"


def plural(stem):
    if stem[-1] in "ptkfθ":
        return stem + "s"
    if stem[-1] in "szʃʒʧʤ":
        return stem + "ᵻz"
    return stem + "z"


def past(stem):
    if stem[-1] in "pkfθʃsʧ":
        return stem + "t"
    if stem[-1] == "d":
        return stem + "ᵻd"
    if stem[-1] != "t":
        return stem + "d"
    if len(stem) < 2:
        return stem + "ɪd"
    if stem[-2] in US_TAUS:
        return stem[:-1] + "ɾᵻd"
    return stem + "ᵻd"


def gerund(stem):
    if len(stem) > 1 and stem[-1] == "t" and stem[-2] in US_TAUS:
        return stem[:-1] + "ɾɪŋ"
    return stem + "ɪŋ"


def inflected(word, lexicon):
    """The word's phonemes from its stem's, or None; misaki's order."""
    if len(word) >= 3 and word.endswith("s"):
        if not word.endswith("ss") and word[:-1] in lexicon:
            return plural(lexicon[word[:-1]])
        if (
            word.endswith("'s")
            or (len(word) > 4 and word.endswith("es") and not word.endswith("ies"))
        ) and word[:-2] in lexicon:
            return plural(lexicon[word[:-2]])
        if len(word) > 4 and word.endswith("ies") and word[:-3] + "y" in lexicon:
            return plural(lexicon[word[:-3] + "y"])
    if len(word) >= 4 and word.endswith("d"):
        if not word.endswith("dd") and word[:-1] in lexicon:
            return past(lexicon[word[:-1]])
        if (
            len(word) > 4
            and word.endswith("ed")
            and not word.endswith("eed")
            and word[:-2] in lexicon
        ):
            return past(lexicon[word[:-2]])
        # "stopped": misaki's stem_ed lacks the doubled consonant stem_ing has.
        if re.search(r"([bdgklmnprtvz])\1ed$", word) and word[:-3] in lexicon:
            return past(lexicon[word[:-3]])
    if len(word) >= 5 and word.endswith("ing"):
        if len(word) > 5 and word[:-3] in lexicon:
            return gerund(lexicon[word[:-3]])
        if word[:-3] + "e" in lexicon:
            return gerund(lexicon[word[:-3] + "e"])
        if (
            len(word) > 5
            and re.search(r"([bcdgklmnprstvxz])\1ing$|cking$", word)
            and word[:-4] in lexicon
        ):
            return gerund(lexicon[word[:-4]])
    return None


def respelled(spelling, lexicon):
    """A respelling's phonemes: its words' in turn, with one primary stress,
    the first, as in a compound ("nix files")."""
    if spelling.startswith("/") and spelling.endswith("/"):
        return spelling[1:-1].replace(" ", "")
    parts = []
    for word in spelling.lower().split():
        phones = lexicon.get(word) or inflected(word, lexicon)
        if phones is None:
            raise SystemExit(f"respelling {spelling!r}: {word!r} is not in the lexicon")
        parts.append(phones if not parts else phones.replace("ˈ", "ˌ"))
    phones = "".join(parts)
    # "why fie": "why" has only a secondary stress, which a word can't.
    return phones if "ˈ" in phones else phones.replace("ˌ", "ˈ", 1)


def main(lexicon_path, words_path, respellings_path, out_path):
    lexicon = load(lexicon_path)
    extra = {}
    with open(words_path, encoding="latin-1") as f:  # as SCOWL is
        for word in f:
            word = word.strip().lower()
            if word and word not in lexicon and word not in extra:
                phones = inflected(word, lexicon)
                if phones is not None:
                    extra[word] = phones
    # Plurals of every word, not only those WORDS lists: "repos", "subagents".
    for word, phones in lexicon.items():
        if word.isalpha() and plural_of(word) not in lexicon:
            extra.setdefault(plural_of(word), plural(phones))
    for letter in "abcdefghijklmnopqrstuvwxyz":  # "PR's" said "P R's"
        extra.setdefault(letter + "'s", plural(lexicon[letter]))
    known = {**lexicon, **extra}
    respellings = {}
    with open(respellings_path, encoding="utf-8") as f:
        for number, line in enumerate(f, 1):
            line = line.split("#", 1)[0].strip()
            if not line:
                continue
            word, sep, spelling = line.partition(":")
            if not sep or not word.strip() or not spelling.strip():
                raise SystemExit(f"{respellings_path}:{number}: not 'word: respelling'")
            respellings[word.strip().lower()] = respelled(spelling.strip(), known)
    for word, phones in respellings.items():  # "worktrees", "IDs" too
        if word.isalpha():
            extra[plural_of(word)] = plural(phones)
    extra.update(respellings)
    with open(out_path, "w", encoding="utf-8") as f:
        for word, phones in extra.items():
            f.write(f"{word} {' '.join(phones)}\n")


if __name__ == "__main__":
    main(*sys.argv[1:])
