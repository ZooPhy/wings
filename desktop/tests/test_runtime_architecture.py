"""Exercise platform selection and upgrades through the real launcher."""
import json
import unittest
import test_launcher


class RuntimeArchitectureTests(unittest.TestCase):
    def setUp(self):
        self.launcher = test_launcher.LauncherTests()
        self.launcher.setUp()
        self.addCleanup(self.launcher.tearDown)
        self.state = self.launcher.root / 'docker-state.json'

    def data(self):
        return json.loads(self.state.read_text())

    def test_wrong_image_platform_stops_before_execution(self):
        self.launcher.env.update(MOCK_ENGINE_ARCH='arm64',
                                 MOCK_IMAGE_PLATFORM='linux/amd64')
        result = self.launcher.command()
        self.assertEqual(result.returncode, 18, result.stderr)
        self.assertFalse(any('run' in call for call in self.data()['calls']))

    def test_switch_to_arm_preserves_intel_storage_and_records_platform(self):
        self.launcher.env['MOCK_ENGINE_ARCH'] = 'amd64'
        self.assertEqual(self.launcher.command().returncode, 0)
        intel_volumes = dict(self.data()['volumes'])
        self.assertEqual(self.launcher.command('stop').returncode, 0)
        self.launcher.env['MOCK_ENGINE_ARCH'] = 'arm64'
        result = self.launcher.command()
        self.assertEqual(result.returncode, 0, result.stderr)
        state = self.data()
        self.assertEqual(len(state['volumes']), 4)
        for name, record in intel_volumes.items():
            self.assertEqual(state['volumes'][name], record)
        runs = [call for call in state['calls'] if 'run' in call and '-d' in call]
        self.assertIn('linux/arm64', runs[-1])
        mounts = [item for item in runs[-1] if 'source=wings-conda-' in item]
        self.assertEqual(len(mounts), 2)
        self.assertTrue(all('-arm64,target=' in mount for mount in mounts))
        record = json.loads((self.launcher.workspace / '.desktop/runtime-platform.json').read_text())
        self.assertEqual(record, {'controller_platform': 'linux/arm64',
                                  'tool_image_platform': 'linux/amd64'})

    def test_legacy_running_service_requires_explicit_stop(self):
        self.assertEqual(self.launcher.command().returncode, 0)
        state = self.data()
        state['container'].pop('platform')
        self.state.write_text(json.dumps(state))
        previous = len(state['calls'])
        result = self.launcher.command()
        self.assertEqual(result.returncode, 17, result.stderr)
        self.assertTrue(self.data()['container']['running'])
        self.assertFalse(any('stop' in call or 'rm' in call
                             for call in self.data()['calls'][previous:]))
