#!/usr/bin/env python3
"""Compact pg_dump's object headers and inter-statement whitespace."""
import argparse
from pathlib import Path
import re

from generate_canonical_source_contract import statements

OBJECT_HEADER = re.compile(r'^--\n(-- Name: [^\n]+; Type: [^\n]+; Schema: [^\n]+; Owner: [^\n]+)\n--\n\n')


def compact(sql):
    chunks = []
    for statement in statements(sql):
        text = OBJECT_HEADER.sub(r'\1\n', statement.lstrip('\n'), count=1)
        separator = '\n\n' if text.startswith('--') else '\n'
        chunks.append(separator + text)
    return ''.join(chunks).strip('\n') + '\n'


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('schema', type=Path)
    args = parser.parse_args()
    print(compact(args.schema.read_text()), end='')
