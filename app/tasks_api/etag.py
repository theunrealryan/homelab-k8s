import re

ANY = "*"
BLANK = " \t"

ENTRY = re.compile(r'(W/)?"([^"]*)"')
VERSION = re.compile(r"[1-9][0-9]{0,17}")


def format_etag(version):
    return f'"{version}"'


def skip(text, pos, chars):
    while pos < len(text) and text[pos] in chars:
        pos += 1
    return pos


def entries(header):
    found = []
    pos = 0
    while True:
        pos = skip(header, pos, BLANK + ",")
        if pos == len(header):
            return found
        match = ENTRY.match(header, pos)
        if match is None:
            return None
        found.append(match.groups())
        pos = skip(header, match.end(), BLANK)
        if pos < len(header) and header[pos] != ",":
            return None


def parse(header, allow_weak):
    if header.strip(BLANK) == ANY:
        return ANY
    return frozenset(
        int(tag)
        for weak, tag in entries(header) or []
        if (allow_weak or not weak) and VERSION.fullmatch(tag)
    )
