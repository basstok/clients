#!/usr/bin/env python3
"""Generate immutable English tables from the selected libphonenumber archive.

No download, phone parsing or runtime dependency. CMake admits the upstream
archive by dependencies.json SHA-256 before invoking this generator.
"""

import argparse
import hashlib
from itertools import islice
import json
from pathlib import Path
import re

MAX_FILES = 512
MAX_FILE_BYTES = 16 * 1024 * 1024
MAX_TOTAL_BYTES = 32 * 1024 * 1024
MAX_ROWS = 1_000_000
MAX_LABEL_BYTES = 1024
MAX_PREFIX = 2**32 - 1


def require(condition, message):
    if not condition:
        raise ValueError(message)


def read_tables(resources):
    tables, hashes = {}, {}
    total_bytes = 0
    total_rows = 0
    for kind in ('geocoding', 'carrier'):
        directory = resources / kind / 'en'
        require(not any(p.is_symlink() for p in (resources, resources / kind, directory)),
                'Symlink metadata directory')
        require(directory.is_dir(), 'Missing English metadata directory')
        files = sorted(islice(directory.iterdir(), MAX_FILES + 1))
        require(0 < len(files) <= MAX_FILES, 'Metadata file count out of bounds')
        rows = {}
        for path in files:
            require(not path.is_symlink() and path.is_file() and
                    re.fullmatch(r'[1-9][0-9]{0,2}\.txt', path.name), 'Unexpected metadata file')
            require(path.stat().st_size <= MAX_FILE_BYTES, 'Metadata file too large')
            with path.open('rb') as source:
                raw = source.read(MAX_FILE_BYTES + 1)
            total_bytes += len(raw)
            require(len(raw) <= MAX_FILE_BYTES and total_bytes <= MAX_TOTAL_BYTES,
                    'Metadata input too large')
            hashes[str(path.relative_to(resources))] = hashlib.sha256(raw).hexdigest()
            # split only on LF: other embedded control characters are invalid.
            for line in raw.decode('utf-8').split('\n'):
                if line.endswith('\r'):
                    line = line[:-1]
                if not line.strip() or line.lstrip().startswith('#'):
                    continue
                require(line.count('|') == 1, 'Malformed prefix record')
                prefix, label = line.split('|')
                require(re.fullmatch(r'[1-9][0-9]{0,9}', prefix) and
                        prefix.startswith(path.stem) and int(prefix) <= MAX_PREFIX,
                        'Invalid or misplaced prefix')
                require(len(label.encode('utf-8')) <= MAX_LABEL_BYTES and label == label.strip() and
                        all(ord(c) >= 32 and not 127 <= ord(c) <= 159 for c in label),
                        'Invalid metadata label')
                key = int(prefix)
                require(key not in rows, 'Duplicate prefix')
                rows[key] = label
                total_rows += 1
                require(total_rows <= MAX_ROWS, 'Metadata row count out of bounds')
            require(rows, 'Empty metadata dataset')
        tables[kind] = sorted(rows.items())
    return tables, hashes


def cpp_literal(value):
    # Fixed-width octal keeps UTF-8 exact, including adjacent ASCII digits.
    return '"' + ''.join(chr(c) if 32 <= c < 127 and c not in (34, 92, 63)
                         else f'\\{c:03o}' for c in value) + '"'


def generate(resources, output, receipt):
    tables, hashes = read_tables(resources)
    labels = sorted({label for rows in tables.values() for _, label in rows})
    pool, offsets = bytearray(), {}
    for label in labels:
        offsets[label] = len(pool)
        pool.extend(label.encode('utf-8') + b'\0')
    require(len(pool) <= 2**32 - 1, 'Description pool out of bounds')
    lines = ['// Generated from libphonenumber English range metadata. Do not edit.',
             '// Copyright The Libphonenumber Authors; Apache-2.0 (upstream LICENSE).',
             '#include "metadata_tables.h"', '', 'namespace basstok::numbering {',
             'const char descriptions[] =']
    # Each source literal remains short; the complete pool has one extra NUL.
    for begin in range(0, len(pool), 1024):
        lines.append(cpp_literal(pool[begin:begin + 1024]))
    lines += [';', 'namespace {']
    for kind, rows in tables.items():
        for suffix, values in (('prefixes', [key for key, _ in rows]),
                               ('labels', [offsets[label] for _, label in rows])):
            lines.append(f'constexpr std::uint32_t {kind}_{suffix}[] = {{')
            for begin in range(0, len(values), 16):
                lines.append(','.join(map(str, values[begin:begin + 16])) + ',')
            lines.append('};')
    lines += ['}', 'const PrefixTable areas{geocoding_prefixes, geocoding_labels,',
              '  sizeof(geocoding_prefixes) / sizeof(geocoding_prefixes[0])};',
              'const PrefixTable carriers{carrier_prefixes, carrier_labels,',
              '  sizeof(carrier_prefixes) / sizeof(carrier_prefixes[0])};', '}', '']
    generated = '\n'.join(lines).encode('utf-8')
    manifest = {'format': 1, 'language': 'en', 'inputs': hashes,
                'generator_sha256': hashlib.sha256(Path(__file__).read_bytes()).hexdigest(),
                'rows': {kind: len(rows) for kind, rows in tables.items()},
                'pool_bytes': len(pool),
                'table_bytes': 8 * sum(len(rows) for rows in tables.values()) + len(pool) + 1,
                'generated_bytes': len(generated),
                'generated_sha256': hashlib.sha256(generated).hexdigest()}
    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_bytes(generated)
    receipt.parent.mkdir(parents=True, exist_ok=True)
    receipt.write_text(json.dumps(manifest, sort_keys=True, indent=2) + '\n', encoding='utf-8')
    return manifest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--resources', required=True, type=Path)
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--receipt', required=True, type=Path)
    args = parser.parse_args()
    generate(args.resources, args.output, args.receipt)


if __name__ == '__main__':
    main()
