#!/usr/bin/env python3
"""Render/check the README overview directly from committed comparison JSON."""
import json
from pathlib import Path
import statistics
import sys

START = "<!-- benchmark-table:start -->"
END = "<!-- benchmark-table:end -->"
BUNDLE = "gateway/bench/published/2026-10-26-rust/"


def render(files):
    runs = [json.loads(data) for name, data in sorted(files.items())
            if name.startswith(BUNDLE) and name.endswith('.json') and '/rejected/' not in name]
    if len(runs) != 2:
        raise ValueError("README requires both Rust-inclusive buffered profiles")
    lines = ["| Profile | Direct upstream | Kosmoy Zig | LiteLLM Python | LiteLLM Rust* | Bifrost |",
             "| --- | ---: | ---: | ---: | ---: | ---: |"]
    differences = []
    for run in runs:
        if run.get('valid') is not True or set(run['columns']) != {'direct', 'gateway', 'litellm', 'litellm-rust', 'bifrost'}:
            raise ValueError("README requires valid complete public comparisons")
        settings = run['settings']
        name = ('Delayed streaming' if settings['KOSMOY_BENCH_STREAM'] == 'true' else
                'Large buffered (16 KiB)' if int(settings['KOSMOY_BENCH_PROMPT_BYTES']) > 8192 else 'Small buffered')
        rates = [statistics.median(s['requests_per_second'] for s in run['columns'][column]['rounds'])
                 for column in ('direct', 'gateway', 'litellm', 'litellm-rust', 'bifrost')]
        lines.append('| ' + name + ' | ' + ' | '.join(f'{rate:,.2f}' for rate in rates) + ' |')
        changes = [f'{(rates[1] / base - 1) * 100:+,.1f}%' if base > 0 else 'n/a'
                   for base in (rates[0], rates[2], rates[3], rates[4])]
        differences.append('| ' + name + ' | ' + ' | '.join(changes) + ' |')
    lines += ['', '**Zig throughput difference relative to each named baseline:**', '',
              '| Profile | vs direct upstream | vs LiteLLM Python | vs LiteLLM Rust* | vs Bifrost |',
              '| --- | ---: | ---: | ---: | ---: |', *differences]
    return '\n' + '\n'.join(lines) + '\n'


def verify(files):
    text = files['README.md'].decode()
    actual = text.split(START, 1)[1].split(END, 1)[0]
    if actual != render(files):
        raise ValueError('README benchmark table differs from committed raw evidence')


if __name__ == '__main__':
    root = Path(__file__).resolve().parent.parent
    files = {str(p.relative_to(root)): p.read_bytes() for p in (root / BUNDLE).rglob('*') if p.is_file()}
    files['README.md'] = (root / 'README.md').read_bytes()
    if '--check' in sys.argv:
        verify(files)
        print('README benchmark table matches raw results')
    else:
        print(render(files), end='')
