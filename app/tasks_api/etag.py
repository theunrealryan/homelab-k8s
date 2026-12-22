import re

ANY = "*"

LIST = re.compile(r'\s*(?:W/)?"[^"]*"\s*(?:,\s*(?:W/)?"[^"]*"\s*)*')
ENTRY = re.compile(r'(W/)?"([^"]*)"')
VERSION = re.compile(r"[1-9][0-9]{0,17}")


def format_etag(version):
    return f'"{version}"'


def parse(header, allow_weak):
    if header.strip() == ANY:
        return ANY
    if not LIST.fullmatch(header):
        return frozenset()
    return frozenset(
        int(tag)
        for weak, tag in ENTRY.findall(header)
        if (allow_weak or not weak) and VERSION.fullmatch(tag)
    )
