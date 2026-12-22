import re

ANY = "*"
BLANK = " \t"

ENTRY = re.compile(r'(W/)?"([^"]*)"')
VERSION = re.compile(r"[1-9][0-9]{0,17}")


def format_etag(version):
    return f'"{version}"'


def skip_blank(text, pos):
    while pos < len(text) and text[pos] in BLANK:
        pos += 1
    return pos


def entries(header):
    found = []
    pos = 0
    while True:
        match = ENTRY.match(header, skip_blank(header, pos))
        if match is None:
            return None
        found.append(match.groups())
        pos = skip_blank(header, match.end())
        if pos == len(header):
            return found
        if header[pos] != ",":
            return None
        pos += 1


def parse(header, allow_weak):
    if header.strip(BLANK) == ANY:
        return ANY
    return frozenset(
        int(tag)
        for weak, tag in entries(header) or []
        if (allow_weak or not weak) and VERSION.fullmatch(tag)
    )
