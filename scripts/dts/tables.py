"""Write the DTS Core tables from an unmodified checkout of oxideav-dts.

python3 scripts/dts/tables.py /path/to/oxideav-dts
Only the resulting C header is needed to build the decoder.
"""
import pathlib
import re
import subprocess
import sys

revision = '1a994eab7fa7f9b9f366c6ccc1d2ef702ddff305'
root = pathlib.Path(sys.argv[1])


def source(module):
    data = subprocess.check_output(['git', 'show', f'{revision}:src/{module}.rs'], cwd=root, text=True)
    return re.sub(r'//[^\n]*', '', data)


output = [f"""// DTS Core tables from https://github.com/OxideAV/oxideav-dts at {revision}.
// Copyright (c) 2026 Karpelès Lab Inc. MIT license. See THIRD-PARTY-NOTICES.md.
// Regenerate with scripts/dts/tables.py.
"""]


def array(module, name, ctype, count, columns):
    body = source(module).split(' ' + name + ':', 1)[1].split('= [', 1)[1].split('];', 1)[0]
    values = re.findall(r'-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?', body.replace('STEP_SIZE_INVALID', '0'))
    assert len(values) == count, name
    rows = name in ('ADPCM_VQ_TABLE', 'HFREQ_VQ_TABLE')
    shape = f'[{count // columns}][{columns}]' if rows else f'[{count}]'
    output.append(f'static const {ctype} {name}{shape} = {{')
    for i in range(0, count, columns):
        row = ', '.join(values[i:i + columns])
        output.append('    ' + ('{' + row + '}' if rows else row) + ',')
    output.append('};\n')


for family in ['LOSSY', 'LOSSLESS']:
    array('step_size', 'STEP_SIZE_' + family, 'uint32_t', 32, 8)
    array('fir_coeff', 'RA_COEFF_' + family, 'double', 512, 4)
for size in (64, 128):
    array('side_info', f'RMS_{size.bit_length()-1}BIT', 'uint32_t', size, 8)
    array('lfe_fir_coeff', f'RA_COEFF_LFE{size}', 'double', 512, 4)
array('join_scale', 'JOIN_SCALE_FACTOR', 'double', 129, 8)
array('d10_tables', 'ADPCM_VQ_TABLE', 'int16_t', 4096 * 4, 4)
array('d10_tables', 'HFREQ_VQ_TABLE', 'int8_t', 1024 * 32, 32)


def tree(entries):
    # A positive branch advances by that many nodes. A leaf holds -64 minus the symbol.
    nodes = [[None, None]]
    for value, length, code in entries:
        node = 0
        for bit in range(length - 1, -1, -1):
            side = (code >> bit) & 1
            jump = nodes[node][side]
            if not bit:
                assert jump is None and -64 <= value <= 64
                nodes[node][side] = -64 - value
            else:
                if jump is None:
                    jump = len(nodes) - node
                    nodes[node][side] = jump
                    nodes.append([None, None])
                assert 0 < jump <= 127
                node += jump
    assert all(None not in pair for pair in nodes)
    return ['{%d, %d}' % tuple(pair) for pair in nodes]


books = {}
for module in ['audio_huff', 'side_info', 'scales_huff']:
    for name, data in re.findall(r'const TABLE_(\w+): [^=]+= &\[(.*?)\];', source(module), re.S):
        entries = re.findall(r'\((-?\d+),\s*(\d+),\s*(\d+)\)', data)
        books[name] = tree([tuple(map(int, e)) for e in entries])

for name, nodes in books.items():
    output.append(f'static const int8_t book{name}[][2] = {{')
    for i in range(0, len(nodes), 8):
        output.append('    ' + ', '.join(nodes[i:i+8]) + ',')
    output.append('};')
for name, suffix, prefix in [('allocation', 12, ''), ('transition', 4, ''), ('scale', 129, 'S')]:
    letters = 'ABCD' if suffix == 4 else 'ABCDE'
    names = ', '.join(f'book{prefix}{letter}{suffix}' for letter in letters)
    output.append(f'static const Book {name}Books[] = {{{names}}};')
output.append('static const Book sampleBooks[11][8] = {\n    {NULL},')
for levels in (3, 5, 7, 9, 13, 17, 25, 33, 65, 129):
    names = [f'book{letter}{levels}' for letter in 'ABCDEFG' if f'{letter}{levels}' in books]
    assert len(names) == (1 if levels == 3 else 3 if levels < 17 else 7)
    output.append('    {' + ', '.join(names) + '},')
output.append('};\n')
pathlib.Path('third_party/oxideav_dts/VibeDTSTables.h').write_text('\n'.join(output))
