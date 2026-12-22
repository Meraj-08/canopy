"""S24. Screen areas, individual AX labels and requests have different disclosure rules."""
import re
import unicodedata

# Underscore and punctuation separate words, including in client_secret and access-token.
_WORD = r"[^\W_]"
_SECRET = re.compile(
    rf"(?<!{_WORD})(?:passwords?|passphrases?|passcodes?|secrets?|token|bearer|authorization|cvv|cvc|otp|2fa|"
    r"api[\W_]*key|private[\W_]+key|one[\W_]+time|pin[\W_]+code|"
    r"(?:security|verification|recovery|backup|login|access|authentication)[\W_]+codes?|"
    r"पासवर्ड|पासकोड|ओटीपी|सीवीवी|सुरक्षा कोड|सत्यापन कोड|रिकवरी कोड)"
    rf"(?!{_WORD})", re.I)
_CONTEXT = re.compile(r"(?<![^\W_])(?:codes?|pin|otp|कोड|पिन|ओटीपी)(?![^\W_])", re.I)
_ORDINARY = re.compile(
    r"\b(?:pin\s*code|पिन\s+कोड|zip(?:\s+code)?)\s+\d{6}\b|"
    r"\b(?:zip|postal|area)\s+code\b|\bcode\s+(?:review|of\s+conduct)\b|"
    r"\bpin\s+(?:tab|to\s+top)\b|\bcode \d{4} review\b", re.I)
_PIN_COMMAND = re.compile(r"\bpin\s+(?:board|this)\b", re.I)
_NUMBER = re.compile(r"(?<!\d)\d(?:[\s\-‐‑–—]*\d){3,7}(?!\d)")
_PIN = re.compile(r"(?<![^\W_])(?:pin|पिन)(?![^\W_])", re.I)
_PROVIDER_CODE = re.compile(r"(?<!\w)G[- ]\d{6}(?!\d)", re.I)
_VALUE = re.compile(
    r"""\s*+(?P<link>[:=]|(?:is|hai|है)(?=[:=\s]|$)\s*+[:=]?)?\s*+(?P<value>"[^"]+"|'[^']+'|“[^”]+”|[^\s,;]+)""", re.I)


def _fold(line: str) -> str:
    return unicodedata.normalize("NFKC", "".join(c for c in line if unicodedata.category(c) != "Cf"))


def _ordinary_removed(line: str) -> str:
    return _ORDINARY.sub(lambda m: " " * len(m[0]), line)


def split_marker(lines: list[str]) -> bool:
    # Recognize ordinary phrases before joining AX fragments. Otherwise a
    # postal code followed by a new line of prose loses its word boundary.
    return bool(sensitive_lines(["".join(_ordinary_removed(_fold(line)) for line in lines)]))


def bare_prompt(lines: list[str], index: int) -> bool:
    line = _fold(lines[index]).strip().casefold()
    if line == "forgot password?":
        return True
    if line != "password":
        return False
    # Unrecognized text may be a passphrase, even when it contains spaces.
    following = lines[index + 1].strip().casefold() if index + 1 < len(lines) else ""
    return following in ("", "sign in", "sign out", "log in", "forgot password?", "manage your account")


def sensitive_lines(lines: list[str]) -> set[int]:
    """Detect on original, unclipped areas. Include both halves of adjacent code pairs."""
    folded = [_fold(line) for line in lines]
    marked = set()
    sources = [_ordinary_removed(line) for line in folded]
    for i, line in enumerate(folded):
        ordinary_removed = sources[i]
        # AX can split either a word (Pass / word) or a phrase
        # (verification / code). Preserve boundaries with surrounding text.
        if i and sources[i - 1].strip() and ordinary_removed.strip():
            left, right = sources[i - 1].rstrip(), ordinary_removed.lstrip()
            for separator in ("", " "):
                pair = left + separator + right
                if any(m.start() < len(left) and m.end() > len(left) + len(separator)
                       for pattern in (_SECRET, _PIN) for m in pattern.finditer(pair)):
                    marked.update((i - 1, i))
                    if i >= 2 and _NUMBER.search(folded[i - 2]):
                        marked.add(i - 2)
                    break
        if _SECRET.search(ordinary_removed) or _PIN.search(ordinary_removed) or _PROVIDER_CODE.search(line):
            marked.add(i)
        if _CONTEXT.search(ordinary_removed):
            for j in range(max(0, i - 1), min(i + 2, len(lines))):
                if _NUMBER.search(folded[j]):
                    marked.update((i, j))
    return marked


def label_has_value(text: str) -> bool:
    """A single AX label can also carry a credential in an unquoted caption."""
    line = _ordinary_removed(_fold(text).strip())
    match = _SECRET.search(line)
    if not match:
        return False
    trailing = line[match.end():].strip(" :=#")
    return bool(trailing) or bool(_NUMBER.search(line[:match.start()]))


def mask_values(text: str) -> tuple[str, int]:
    """Best-effort display masking only. A hit always forbids storage and dispatch."""
    lines = text.splitlines(keepends=True)
    folded_lines = [_fold(line) for line in lines]
    sources = [_PIN_COMMAND.sub(lambda m: " " * len(m[0]), _ordinary_removed(line)) for line in folded_lines]
    contexts = [bool(_CONTEXT.search(line)) for line in sources]
    hits = 0
    out = []
    following = 0
    for i, line in enumerate(lines):
        folded = folded_lines[i]
        spans = [match.span() for match in _PROVIDER_CODE.finditer(folded)]
        if not folded.strip():
            following = 0
        if following:
            spans.append((len(folded) - len(folded.lstrip()), len(folded.rstrip())))
            following -= 1
        if any(contexts[max(0, i - 1):i + 2]):
            spans.extend(m.span() for m in _NUMBER.finditer(folded))
        source = sources[i]
        for keyword in (_SECRET, _CONTEXT):
            for word in keyword.finditer(source):
                if keyword is _SECRET and not folded[:word.start()].strip() and folded[word.end():].strip(" :=#\t\r\n").casefold() in ("", "(current)"):
                    following = 5 if word[0].casefold().endswith(("codes", "passwords", "secret")) else 1
                value = _VALUE.match(folded, word.end())
                if not value:
                    continue
                token = value["value"]
                if (value["link"] or token.startswith(('"', "'", "“"))
                        or (keyword is _SECRET and (any(c.isdigit() for c in token) or token.startswith("<")))):
                    spans.append(value.span("value"))
        if spans:
            # Folded indices cannot safely be applied to the original after normalization.
            cursor = 0
            for start, end in sorted(spans):
                if start >= cursor:
                    out.extend((folded[cursor:start], "[REDACTED_SECRET]"))
                    hits += 1
                cursor = max(cursor, end)
            out.append(folded[cursor:])
        else:
            out.append(line)
    return "".join(out), hits
