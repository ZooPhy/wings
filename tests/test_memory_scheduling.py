"""Memory accounting, scheduling policy, OOM evidence and non-destructive retries."""
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
import wings_memory as memory


def load_runner():
    spec = importlib.util.spec_from_file_location('memory_runner', ROOT / 'scripts/wings_local_runner.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def observed(total=100, available=90):
    return {'total_bytes': total * memory.GIB, 'available_bytes': available * memory.GIB,
            'cgroup_limits': [], 'oom': {'identity': 'test-container', 'oom_kill': 1}}


class AccountingTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.proc = self.root / 'proc'
        (self.proc / 'self').mkdir(parents=True)
        (self.proc / 'sys/kernel/random').mkdir(parents=True)
        (self.proc / 'sys/kernel/random/boot_id').write_text('boot-one')
        self.cg = self.root / 'cgroup'
        self.cg.mkdir()
        (self.proc / 'meminfo').write_text(f'MemTotal: {100 * 1024**2} kB\nMemAvailable: {90 * 1024**2} kB\n')
        (self.proc / 'self/cgroup').write_text('0::/\n')
        (self.proc / 'self/mountinfo').write_text(f'1 0 0:1 / {self.cg} rw - cgroup2 cgroup rw\n')
        self.limits(self.cg, 'max', 0)
        (self.cg / 'memory.events').write_text('oom 0\noom_kill 2\n')
        (self.cg / 'memory.peak').write_text(str(78 * memory.GIB))
        platform = patch.object(memory.platform, 'system', return_value='Linux')
        platform.start(); self.addCleanup(platform.stop)

    def limits(self, directory, limit, used):
        directory.mkdir(parents=True, exist_ok=True)
        (directory / 'memory.max').write_text(str(limit))
        (directory / 'memory.current').write_text(str(used))

    def test_docker_vm_available_includes_other_workloads(self):
        value = memory.snapshot(self.proc)
        self.assertEqual(value['available_bytes'], 90 * memory.GIB)
        self.assertEqual(value['oom']['oom_kill'], 2)
        self.assertEqual(value['oom']['peak_bytes'], 78 * memory.GIB)

    def test_container_limit_and_current_usage_bound_budget(self):
        self.limits(self.cg, 80 * memory.GIB, 60 * memory.GIB)
        value = memory.snapshot(self.proc)
        self.assertEqual(value['total_bytes'], 80 * memory.GIB)
        self.assertEqual(value['available_bytes'], 20 * memory.GIB)
        plan = memory.plan({'porechop_mem_mb': 12000}, value)
        self.assertEqual(plan['budget_mb'], 12 * memory.GIB // memory.MB)

    def test_nested_parent_limit_is_respected(self):
        leaf = self.cg / 'parent/worker'
        self.limits(leaf, 'max', 1 * memory.GIB)
        self.limits(leaf.parent, 50 * memory.GIB, 35 * memory.GIB)
        (self.proc / 'self/cgroup').write_text('0::/parent/worker\n')
        value = memory.snapshot(self.proc)
        self.assertEqual(value['available_bytes'], 15 * memory.GIB)
        self.assertEqual(value['total_bytes'], 50 * memory.GIB)

    def test_mount_root_maps_to_process_membership(self):
        (self.proc / 'self/cgroup').write_text('0::/docker/container\n')
        (self.proc / 'self/mountinfo').write_text(f'1 0 0:1 /docker/container {self.cg} rw - cgroup2 cgroup rw\n')
        self.limits(self.cg, 30 * memory.GIB, 10 * memory.GIB)
        self.assertEqual(memory.snapshot(self.proc)['available_bytes'], 20 * memory.GIB)

    def test_cgroup_v1_memory_limit_is_respected(self):
        (self.proc / 'self/cgroup').write_text('4:memory:/\n')
        (self.proc / 'self/mountinfo').write_text(f'1 0 0:1 / {self.cg} rw - cgroup cgroup rw,memory\n')
        (self.cg / 'memory.limit_in_bytes').write_text(str(20 * memory.GIB))
        (self.cg / 'memory.usage_in_bytes').write_text(str(15 * memory.GIB))
        self.assertEqual(memory.snapshot(self.proc)['available_bytes'], 5 * memory.GIB)

    def test_unknown_accounting_fails_closed(self):
        (self.proc / 'meminfo').write_text('MemTotal: 1000 kB\n')
        with self.assertRaisesRegex(ValueError, 'Cannot check available memory'):
            memory.snapshot(self.proc)

    def test_unresolvable_cgroup_fails_closed(self):
        (self.proc / 'self/cgroup').write_text('0::/../../other\n')
        with self.assertRaisesRegex(ValueError, 'Cannot check available memory'):
            memory.snapshot(self.proc)

    def test_native_mac_uses_available_ram(self):
        fake = Mock()
        fake.virtual_memory.return_value = Mock(total=40 * memory.GIB, available=20 * memory.GIB)
        with patch.object(memory.platform, 'system', return_value='Darwin'), patch.dict(sys.modules, {'psutil': fake}):
            value = memory.snapshot()
        self.assertEqual(value['available_bytes'], 20 * memory.GIB)
        self.assertIsNone(value['oom'])


class PolicyTests(unittest.TestCase):
    def test_budget_has_headroom_and_capacity_cap(self):
        result = memory.plan({'porechop_mem_mb': 12000}, observed())
        self.assertEqual(result['budget_mb'], 80 * memory.GIB // memory.MB)
        self.assertEqual(result['headroom_bytes'], 10 * memory.GIB)
        self.assertEqual(result['porechop_mem_mb'], result['budget_mb'])

    def test_external_pressure_and_other_runs_reduce_budget(self):
        result = memory.plan({'porechop_mem_mb': 12000}, observed(100, 40), reserved_mb=5000)
        self.assertEqual(result['budget_mb'], 30 * memory.GIB // memory.MB - 5000)

    def test_insufficient_memory_does_not_start(self):
        with self.assertRaisesRegex(ValueError, 'Not enough available memory'):
            memory.plan({'porechop_mem_mb': 12000}, observed(100, 20))

    def test_old_oom_counter_is_not_new_evidence(self):
        value = observed()
        self.assertEqual(memory.failure('exit status 137', value, value)['category'], 'possible_oom')
        self.assertIsNone(memory.failure('ordinary failure', value, value))

    def test_oom_delta_is_recorded_without_claiming_a_specific_sample(self):
        before, after = observed(), observed()
        after['oom']['oom_kill'] = 2
        result = memory.failure('exit status 137', before, after)
        self.assertEqual(result['category'], 'oom_observed')
        self.assertEqual(result['oom_kill_delta'], 1)

    def test_replaced_container_cannot_confirm_oom(self):
        before, after = observed(), observed()
        after['oom'].update(identity='new-container', oom_kill=8)
        self.assertEqual(memory.failure('exit code 137', before, after)['category'], 'possible_oom')

    def test_unrelated_error_is_not_labeled_oom(self):
        self.assertIsNone(memory.failure('exit status 1'))


class LaunchTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.runner = load_runner()
        self.runner.RUNS_ROOT = self.root
        self.run = self.root / 'fixture'
        self.run.mkdir()
        self.config = self.run / 'execution_config.yaml'
        self.config.write_text('porechop_threads: 2\nporechop_mem_mb: 12000\n')
        (self.run / 'completed.fastq').write_text('existing output')
        self.runner.write_state('fixture', {'status': 'failed', 'cores': 4, 'max_parallel_jobs': 2,
                                          'sample_count': 30, 'attempts': [{'attempt_id': 'old', 'status': 'failed'}]})
        for target, value in [('runtime_preflight', 'snakemake'), ('require_docker', None), ('require_briefing_model', None)]:
            patched = patch.object(self.runner, target, return_value=value)
            patched.start(); self.addCleanup(patched.stop)
        patched = patch.object(self.runner.wings_memory, 'snapshot', return_value=observed())
        patched.start(); self.addCleanup(patched.stop)
        patched = patch.object(self.runner, 'capture_attempt_provenance', side_effect=lambda d, *_: d / 'attempt-provenance.json')
        patched.start(); self.addCleanup(patched.stop)
        patched = patch.object(self.runner.threading, 'Thread')
        patched.start(); self.addCleanup(patched.stop)
        self.process = Mock(pid=321)
        self.process.poll.return_value = None
        self.popen = patch.object(self.runner.subprocess, 'Popen', return_value=self.process)
        self.spawn = self.popen.start(); self.addCleanup(self.popen.stop)
        self.addCleanup(self.close_log)

    def close_log(self):
        if self.spawn.call_args:
            self.spawn.call_args.kwargs['stdout'].close()

    def test_serial_retry_keeps_config_results_and_prior_attempt(self):
        original = self.config.read_bytes()
        self.runner.launch_attempt('fixture', resume=True, serial=True)
        state = self.runner.read_state('fixture')
        self.assertEqual(state['max_parallel_jobs'], 1)
        self.assertEqual(state['cores'], 4)
        self.assertEqual(self.config.read_bytes(), original)
        self.assertEqual((self.run / 'completed.fastq').read_text(), 'existing output')
        self.assertEqual(state['attempts'][0], {'attempt_id': 'old', 'status': 'failed'})
        command = self.spawn.call_args.args[0]
        self.assertIn('wings_task_slots=1', command)
        self.assertIn('mem_mb=global', command)
        self.assertIn('wings_porechop_slots=1', command)
        self.assertIn('porechop:wings_porechop_slots=1', command)
        self.assertIn(f"porechop:mem_mb={state['memory_plan']['budget_mb']}", command)
        record = self.run / 'attempts' / state['active_attempt'] / 'memory-plan.json'
        self.assertEqual(json.loads(record.read_text())['max_parallel_jobs'], 1)

    def test_admission_failure_preserves_state_and_outputs(self):
        original = self.runner.state_path('fixture').read_bytes()
        with patch.object(self.runner.wings_memory, 'snapshot', return_value=observed(100, 10)):
            with self.assertRaisesRegex(ValueError, 'Not enough available memory'):
                self.runner.launch_attempt('fixture', resume=True, serial=True)
        self.spawn.assert_not_called()
        self.assertEqual(self.runner.state_path('fixture').read_bytes(), original)
        self.assertFalse((self.run / 'attempts').exists())

    def test_active_run_cannot_be_retried(self):
        state = self.runner.read_state('fixture'); state['status'] = 'running'
        self.runner.write_state('fixture', state)
        with self.assertRaisesRegex(ValueError, 'cannot start'):
            self.runner.launch_attempt('fixture', resume=True, serial=True)
        self.spawn.assert_not_called()

    def test_other_live_launch_reservation_is_deducted(self):
        other = self.root / 'other'; other.mkdir()
        self.runner.write_state('other', {'memory_plan': {'budget_mb': 20000}})
        self.runner.PROCESSES['other'] = self.process
        self.runner.launch_attempt('fixture', resume=True)
        self.assertEqual(self.runner.read_state('fixture')['memory_plan']['other_runs_reserved_mb'], 20000)

    def test_live_launcher_after_service_restart_keeps_reservation(self):
        self.runner.write_state('other', {'status': 'running', 'memory_plan': {'budget_mb': 20000}})
        with patch.object(self.runner, 'recorded_process_alive', return_value=True):
            self.runner.launch_attempt('fixture', resume=True)
        self.assertEqual(self.runner.read_state('fixture')['memory_plan']['other_runs_reserved_mb'], 20000)

    def test_unbudgeted_legacy_launcher_blocks_new_start(self):
        self.runner.write_state('other', {'status': 'running'})
        with patch.object(self.runner, 'recorded_process_alive', return_value=None):
            with self.assertRaisesRegex(ValueError, 'without a memory budget'):
                self.runner.launch_attempt('fixture', resume=True)
        self.spawn.assert_not_called()

    def test_deleted_run_registration_does_not_block_start(self):
        self.runner.RUN_LOCATIONS['deleted'] = self.root
        self.runner.launch_attempt('fixture', resume=True)
        self.spawn.assert_called_once()

    def test_watcher_records_oom_evidence_and_ui_explains_failure(self):
        self.runner.launch_attempt('fixture', resume=True)
        state = self.runner.read_state('fixture')
        (self.run / state['launcher_log']).write_text('returned non-zero exit status 137.\nError in rule porechop:\n    jobid: 1\n')
        after = observed(); after['oom']['oom_kill'] = 2
        self.process.wait.return_value = 1
        with patch.object(self.runner.wings_memory, 'snapshot', return_value=after):
            self.runner.wait_for_process('fixture', self.process, self.spawn.call_args.kwargs['stdout'])
        state = self.runner.enriched_state('fixture')
        self.assertEqual(state['memory_failure']['category'], 'oom_observed')
        self.assertTrue(state['can_resume'])
        self.assertIn('out-of-memory', state['failures'][0]['message'])

    def test_exit137_retained_when_survivor_log_is_large(self):
        log = self.run / 'large.log'
        log.write_text('returned non-zero exit status 137.\n' + 'ordinary progress\n' * 40000)
        records, tail = self.runner.launcher_status_log(log)
        self.assertNotIn('137', tail)
        self.assertEqual(memory.failure(records)['category'], 'possible_oom')

    def test_legacy_run_can_offer_retry_without_old_oom_attribution(self):
        (self.run / 'snakemake.log').write_text('returned non-zero exit status 137.\n')
        self.assertEqual(self.runner.enriched_state('fixture')['memory_failure']['category'], 'possible_oom')


@unittest.skipUnless(shutil.which('snakemake'), 'real scheduler exercised in desktop runtime CI')
class SchedulerSmokeTests(unittest.TestCase):
    def test_memory_reservation_prevents_overlap_with_other_jobs(self):
        runner = load_runner()
        with tempfile.TemporaryDirectory(prefix='wings memory smoke ') as folder:
            root = Path(folder)
            (root / 'config.yaml').write_text('{}')
            (root / 'Snakefile').write_text('''
import os, time
from pathlib import Path
rule all:
    input: "p-a.done", "p-b.done", "other.done"
rule porechop:
    output: "p-{sample}.done"
    threads: 2
    resources: mem_mb=1
    run:
        lock = os.open("exclusive.lock", os.O_CREAT | os.O_EXCL | os.O_WRONLY)
        try:
            time.sleep(0.4)
            Path(output[0]).write_text(str(threads))
        finally:
            os.close(lock)
            Path("exclusive.lock").unlink()
rule other:
    output: "other.done"
    run:
        lock = os.open("exclusive.lock", os.O_CREAT | os.O_EXCL | os.O_WRONLY)
        try:
            time.sleep(0.4)
            Path(output[0]).touch()
        finally:
            os.close(lock)
            Path("exclusive.lock").unlink()
''')
            with patch.object(runner, 'REPO_ROOT', root):
                command = runner.workflow_command(shutil.which('snakemake'), root / 'config.yaml',
                    {'cores': 4, 'max_parallel_jobs': 2, 'memory_plan': {'budget_mb': 10000}})
            result = subprocess.run(command, cwd=root, capture_output=True, text=True, timeout=120)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertEqual((root / 'p-a.done').read_text(), '2')
            self.assertEqual((root / 'p-b.done').read_text(), '2')
            self.assertTrue((root / 'other.done').is_file())


if __name__ == '__main__':
    unittest.main()
