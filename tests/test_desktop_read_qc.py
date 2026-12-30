"""Exercise generated run allocations and NanoPlot browser selection."""
import importlib.util
import os
from pathlib import Path
import sys
import tempfile
from types import ModuleType
import unittest
from unittest.mock import Mock, patch

import yaml

ROOT = Path(__file__).resolve().parents[1]


def load(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / 'scripts' / f'{name}.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class ThreadAllocationTests(unittest.TestCase):
    def setUp(self):
        self.runner = load('wings_local_runner')
        self.storage = tempfile.TemporaryDirectory(prefix='wings qc ')
        self.addCleanup(self.storage.cleanup)
        self.root = Path(self.storage.name)
        (self.root / 'config').mkdir()
        (self.root / 'config/config.example.yaml').write_text('{}')
        self.run = self.root / 'run'
        (self.run / 'inputs/reads').mkdir(parents=True)

    def generate(self, state, samples=30):
        for number in range(samples):
            (self.run / f'inputs/reads/sample{number}.fastq.gz').touch()
        (self.run / 'inputs/metadata.tsv').write_text('sample_id\n' + ''.join(f'sample{i}\n' for i in range(samples)))
        with patch.object(self.runner, 'REPO_ROOT', self.root), \
             patch.object(self.runner, 'run_dir', return_value=self.run), \
             patch.object(self.runner, 'read_state', return_value=state), \
             patch.object(self.runner, 'validate_setup_metadata', return_value={'ok': True}):
            path, count = self.runner.build_config('fixture')
        self.assertEqual(count, samples)
        command = self.runner.workflow_command('snakemake', path, state)
        return yaml.safe_load(path.read_text()), command

    def test_four_cores_two_tasks_allocate_two_threads_per_sample(self):
        config, command = self.generate({'cores': 4, 'max_parallel_jobs': 2})
        self.assertEqual(config['porechop_threads'], 2)
        self.assertEqual(command[command.index('--cores') + 1], '4')
        self.assertEqual(command[command.index('--resources') + 1], 'wings_task_slots=2')

    def test_serial_run_uses_cpu_budget(self):
        config, _ = self.generate({'cores': 4, 'max_parallel_jobs': 1})
        self.assertEqual(config['porechop_threads'], 4)

    def test_tasks_exceeding_cores_keep_one_thread(self):
        config, _ = self.generate({'cores': 2, 'max_parallel_jobs': 8})
        self.assertEqual(config['porechop_threads'], 1)

    def test_one_sample_can_use_full_budget(self):
        config, _ = self.generate({'cores': 4, 'max_parallel_jobs': 2}, samples=1)
        self.assertEqual(config['porechop_threads'], 4)

    def test_legacy_state_defaults_remain_serial(self):
        config, _ = self.generate({})
        self.assertEqual(config['porechop_threads'], 1)

    def test_local_porechop_override_is_preserved(self):
        (self.root / 'config.yaml').write_text('porechop_threads: 3\n')
        config, _ = self.generate({'cores': 4, 'max_parallel_jobs': 2})
        self.assertEqual(config['porechop_threads'], 3)


class NanoPlotBrowserTests(unittest.TestCase):
    def setUp(self):
        self.runner = load('run_nanoplot')
        self.storage = tempfile.TemporaryDirectory(prefix='wings browser ')
        self.addCleanup(self.storage.cleanup)
        self.browser = Path(self.storage.name) / 'chromium'
        self.browser.write_text('#!/bin/sh\nexit 0\n')
        self.browser.chmod(0o755)
        self.pio = ModuleType('plotly.io')
        self.downloader = Mock(side_effect=AssertionError('Unexpected Chrome download'))
        self.pio.get_chrome = self.downloader
        plotly = ModuleType('plotly'); plotly.io = self.pio
        self.tool = ModuleType('nanoplot.NanoPlot')
        self.modules = {'plotly': plotly, 'plotly.io': self.pio, 'nanoplot.NanoPlot': self.tool}

    def test_installed_browser_bypasses_downloader_and_preserves_arguments(self):
        arguments = ['--fastq', '/reads with spaces/sample.fastq.gz', '--threads', '2']
        def main():
            self.assertEqual(self.pio.get_chrome(), self.browser)
            self.assertEqual(os.environ['BROWSER_PATH'], str(self.browser))
            self.assertEqual(sys.argv, ['NanoPlot', *arguments])
            return 0
        self.tool.main = main
        argv = sys.argv
        with patch.dict(sys.modules, self.modules), patch.dict(os.environ, {'BROWSER_PATH': str(self.browser)}):
            self.assertEqual(self.runner.run(arguments), 0)
            self.assertEqual(os.environ['BROWSER_PATH'], str(self.browser))
        self.assertIs(sys.argv, argv)
        self.assertIs(self.pio.get_chrome, self.downloader)
        self.downloader.assert_not_called()

    def test_path_chromium_is_selected_and_state_restored_on_tool_failure(self):
        def main():
            self.assertEqual(self.pio.get_chrome(), self.browser)
            raise RuntimeError('tool failed')
        self.tool.main = main
        with patch.dict(sys.modules, self.modules), patch.dict(os.environ, {}, clear=True), \
             patch.object(self.runner.shutil, 'which', return_value=str(self.browser)):
            with self.assertRaisesRegex(RuntimeError, 'tool failed'):
                self.runner.run([])
            self.assertNotIn('BROWSER_PATH', os.environ)
        self.assertIs(self.pio.get_chrome, self.downloader)

    def test_invalid_explicit_browser_fails_before_nanoplot(self):
        with patch.dict(os.environ, {'BROWSER_PATH': '/missing/chromium'}):
            with self.assertRaisesRegex(ValueError, 'not an executable'):
                self.runner.run([])

    def test_no_browser_and_install_disabled_preserves_existing_fallback(self):
        self.tool.main = Mock(return_value=0)
        with patch.dict(sys.modules, self.modules), patch.object(self.runner, 'installed_browser', return_value=None):
            self.assertEqual(self.runner.run([], install_chrome=False), 0)
        self.tool.main.assert_called_once_with()
        self.downloader.assert_not_called()

    def test_cli_forwards_arguments_after_separator(self):
        with patch.object(self.runner, 'run', return_value=0) as run:
            self.assertEqual(self.runner.main(['--install-chrome', 'false', '--', '--threads', '2']), 0)
        run.assert_called_once_with(['--threads', '2'], install_chrome=False)


if __name__ == '__main__':
    unittest.main()
