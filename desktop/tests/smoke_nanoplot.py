"""Run inside the real NanoPlot Conda environment on each desktop architecture."""
import gzip
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def main():
    with tempfile.TemporaryDirectory(prefix='wings nanoplot smoke ') as folder:
        directory = Path(folder)
        reads = directory / 'reads.fastq.gz'
        randomizer = random.Random(1471)
        with gzip.open(reads, 'wt') as handle:
            for index in range(200):
                length = randomizer.randrange(200, 2000)
                quality = randomizer.randrange(7, 32)
                sequence = ''.join(randomizer.choices('ACGT', k=length))
                handle.write(f'@read{index}\n{sequence}\n+\n{chr(33 + quality) * length}\n')
        output = directory / 'plots'
        result = subprocess.run([
            sys.executable, str(ROOT / 'scripts/run_nanoplot.py'), '--install-chrome', 'true', '--',
            '--fastq', str(reads), '--threads', '1', '--tsv_stats',
            '--format', 'png', '-o', str(output), '-p', 'smoke',
        ], capture_output=True, text=True, timeout=600)
        logs = result.stdout + result.stderr
        for path in output.glob('*.log'):
            logs += path.read_text(errors='replace')
        print(logs)
        if result.returncode:
            raise RuntimeError(f'NanoPlot failed with exit code {result.returncode}')
        for warning in ('Chrome setup skipped', 'could not fetch or find Chrome', 'No static plots are saved', 'DPI helper failed'):
            if warning in logs:
                raise RuntimeError(f'NanoPlot browser/export warning: {warning}')
        if 'WINGS NanoPlot browser:' not in logs:
            raise RuntimeError('NanoPlot did not use the installed browser')
        pngs = list(output.glob('*.png'))
        if not pngs or not any('Histogram' in p.name for p in pngs):
            raise RuntimeError('NanoPlot did not produce static histogram PNGs')
        for path in pngs:
            if path.stat().st_size < 100 or path.read_bytes()[:8] != b'\x89PNG\r\n\x1a\n':
                raise RuntimeError(f'Invalid PNG export: {path.name}')
        if not list(output.glob('*NanoStats*')) or not list(output.glob('*.html')):
            raise RuntimeError('NanoPlot statistics or HTML report missing')
        print(f'PASS: {os.uname().machine}, {len(pngs)} real NanoPlot PNGs, statistics and HTML')


if __name__ == '__main__':
    main()
