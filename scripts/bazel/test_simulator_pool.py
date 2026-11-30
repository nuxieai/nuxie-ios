import contextlib
import copy
import fcntl
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import tempfile
import subprocess
import unittest
from unittest.mock import patch
from types import SimpleNamespace

from simulator_pool import ENGLISH_AND_JAPANESE_ROMAJI, MAX_SEEDS, Pool, device_in_use, main, process_identity, wait_quiet


def global_preferences(device):
    return Path(device['dataPath']) / 'Library' / 'Preferences' / '.GlobalPreferences.plist'


class CoreSimulator:
    def __init__(self, data_root):
        self.runtime = 'com.apple.CoreSimulator.SimRuntime.iOS-27-0'
        # Each device's data folder, and its global preferences as each boot found them.
        self.data_root = data_root; self.preferences_at_boot = {}
        self.devices = {'personal': {'udid': 'personal', 'name': 'My iPhone', 'state': 'Booted', 'runtime': self.runtime, 'data': {'personal': True}}}
        self.calls = []; self.count = 0; self.fail_boot = False
        # Xcode's own device set for parallel testing (simctl --set testing).
        self.testing = {}

    def clone_for_testing(self, udid, name):
        self.testing[udid] = {'udid': udid, 'name': name, 'state': 'Booted', 'runtime': self.runtime}

    def __call__(self, args):
        self.calls.append(args)
        if args[:2] == ['--set', 'testing']:
            if args[2:] == ['list', '-j', 'devices']:
                return json.dumps({'devices': {self.runtime: list(self.testing.values())}})
            if args[2] == 'delete':
                del self.testing[args[3]]
                return ''
            raise AssertionError(args)
        if args == ['list', '-j']:
            return json.dumps({'runtimes': [{'identifier': self.runtime, 'version': '27.0', 'buildversion': '27A1', 'isAvailable': True}],
                               'devices': {self.runtime: list(self.devices.values())}})
        if args[0] in ('create', 'clone'):
            self.count += 1; identifier = 'device-' + str(self.count)
            name = args[1] if args[0] == 'create' else args[2]
            data = {} if args[0] == 'create' else copy.deepcopy(self.devices[args[1]]['data'])
            self.devices[identifier] = {'udid': identifier, 'name': name, 'state': 'Shutdown', 'runtime': self.runtime, 'data': data,
                                        'dataPath': str(self.data_root / identifier)}
            if args[0] == 'clone' and Path(self.devices[args[1]]['dataPath']).exists():
                shutil.copytree(self.devices[args[1]]['dataPath'], self.devices[identifier]['dataPath'])
            return identifier
        if args[0] == 'bootstatus':
            preferences = global_preferences(self.devices[args[1]])
            self.preferences_at_boot[args[1]] = plistlib.loads(preferences.read_bytes()) if preferences.exists() else None
            self.devices[args[1]]['state'] = 'Booted'
            if self.fail_boot:
                raise RuntimeError('simulator boot failed')
        elif args[0] == 'shutdown':
            self.devices[args[1]]['state'] = 'Shutdown'
        elif args[0] == 'delete':
            del self.devices[args[1]]
        else:
            raise AssertionError(args)
        return ''


class SimulatorPoolTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(); self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name); self.sim = CoreSimulator(self.root / 'devices')
        self.owners = {101: 'first-birth', 102: 'second-birth'}; self.busy = set(); self.quiet = []
        self.pool = Pool(self.root, control=self.sim, identity=self.owners.get,
                         quiet=self.quiet.append, in_use=lambda d: d in self.busy, developer=lambda: 'xcode-a')

    def test_repeated_tests_clone_the_prepared_blank_and_keep_user_data_isolated(self):
        first = self.pool.create('27.0', 'iPhone 17 Pro', 101)
        self.sim.devices[first]['data']['token'] = 'first-test-only'
        second = self.pool.create('27.0', 'iPhone 17 Pro', 102)
        self.assertNotEqual(first, second)
        self.assertEqual(self.sim.devices[second]['data'], {})
        self.assertEqual(len([c for c in self.sim.calls if c[0] == 'create']), 1)
        self.assertEqual(len([c for c in self.sim.calls if c[0] == 'clone']), 2)
        self.assertTrue(self.pool.cleanup(first, 101))
        self.assertNotIn(first, self.sim.devices)
        self.assertEqual(self.sim.devices[second]['state'], 'Booted')
        self.assertEqual(self.sim.devices['personal']['data'], {'personal': True})
        seeds = [d for d in self.sim.devices.values() if d['name'].startswith('NuxieSDKBlank-')]
        self.assertEqual([d['state'] for d in seeds], ['Shutdown'])
        self.assertEqual(len(self.quiet), 3)

    def test_a_clone_boots_with_the_keyboards_asked_for_and_keeps_its_other_preferences(self):
        first = self.pool.create('27.0', 'iPhone 17 Pro', 101)
        self.pool.cleanup(first, 101)
        seed = next(d for d in self.sim.devices.values() if d['name'].startswith('NuxieSDKBlank-'))
        global_preferences(seed).parent.mkdir(parents=True)
        global_preferences(seed).write_bytes(plistlib.dumps({'AppleLanguages': ['en']}, fmt=plistlib.FMT_BINARY))
        typing = self.pool.create('27.0', 'iPhone 17 Pro', 102, keyboards=ENGLISH_AND_JAPANESE_ROMAJI)
        self.assertEqual(self.sim.preferences_at_boot[typing], {
            'AppleLanguages': ['en'],
            'AppleKeyboards': ['en_US@sw=QWERTY;hw=Automatic', 'ja_JP-Romaji@sw=QWERTY-Japanese;hw=Automatic'],
            'AppleKeyboardsExpanded': 1})
        plain = self.pool.create('27.0', 'iPhone 17 Pro', 101)
        self.assertEqual(self.sim.preferences_at_boot[plain], {'AppleLanguages': ['en']})
        self.assertNotIn('AppleKeyboards', plistlib.loads(global_preferences(seed).read_bytes()))

    def test_keyboards_are_not_written_to_a_device_that_is_not_shut_down(self):
        booted = self.pool.create('27.0', 'iPhone 17 Pro', 101)
        record = {'name': self.sim.devices[booted]['name'], 'runtime': self.sim.runtime, 'udid': booted}
        with self.assertRaisesRegex(RuntimeError, 'shut-down clone'):
            self.pool.write_keyboards(record, ENGLISH_AND_JAPANESE_ROMAJI)
        self.assertFalse(global_preferences(self.sim.devices[booted]).exists())

    def test_cancelled_owner_is_reclaimed_without_touching_a_live_or_personal_device(self):
        first = self.pool.create('27.0', 'iPhone 17 Pro', 101)
        second = self.pool.create('27.0', 'iPhone 17 Pro', 102)
        del self.owners[101]
        with self.pool.lock(): self.pool.reap()
        self.assertNotIn(first, self.sim.devices)
        self.assertIn(second, self.sim.devices); self.assertIn('personal', self.sim.devices)

    def test_pid_reuse_does_not_make_an_orphan_live_again(self):
        first = self.pool.create('27.0', 'iPhone 17 Pro', 101)
        self.owners[101] = 'new-process-birth'
        with self.pool.lock(): self.pool.reap()
        self.assertNotIn(first, self.sim.devices)

    def test_orphan_with_xctest_still_running_is_preserved(self):
        first = self.pool.create('27.0', 'iPhone 17 Pro', 101)
        del self.owners[101]; self.busy.add(first)
        with self.pool.lock(): self.pool.reap()
        self.assertIn(first, self.sim.devices)
        self.busy.clear()
        with self.pool.lock(): self.pool.reap()
        self.assertNotIn(first, self.sim.devices)

    def test_failed_boot_reaps_only_its_own_new_device(self):
        self.sim.fail_boot = True
        with self.assertRaisesRegex(RuntimeError, 'boot failed'):
            self.pool.create('27.0', 'iPhone 17 Pro', 101)
        self.assertEqual(list(self.sim.devices), ['personal'])
        self.assertEqual(list((self.root / 'seeds').iterdir()), [])

    def test_failed_clone_boot_does_not_destroy_the_prepared_seed(self):
        first = self.pool.create('27.0', 'iPhone 17 Pro', 101)
        self.pool.cleanup(first, 101); self.sim.fail_boot = True
        with self.assertRaisesRegex(RuntimeError, 'boot failed'):
            self.pool.create('27.0', 'iPhone 17 Pro', 102)
        self.assertEqual(len(self.sim.devices), 2)
        self.assertEqual(list((self.root / 'leases').iterdir()), [])

    def test_another_owner_cannot_cleanup_the_device(self):
        first = self.pool.create('27.0', 'iPhone 17 Pro', 101)
        with self.assertRaisesRegex(ValueError, 'another test runner'):
            self.pool.cleanup(first, 102)
        self.assertIn(first, self.sim.devices)
        with self.assertRaisesRegex(ValueError, 'not owned'):
            self.pool.cleanup('personal', 101)

    def test_changed_xcode_or_viewport_has_a_distinct_prepared_blank(self):
        self.pool.create('27.0', 'iPhone 17 Pro', 101)
        self.pool.create('27.0', 'iPhone 16e', 101)
        self.pool.developer = lambda: 'xcode-b'
        self.pool.create('27.0', 'iPhone 17 Pro', 101)
        self.assertEqual(len([c for c in self.sim.calls if c[0] == 'create']), 3)

    def test_seed_cache_is_bounded_and_does_not_remove_test_clones(self):
        clones = [self.pool.create('27.0', 'viewport-' + str(n), 101) for n in range(MAX_SEEDS + 2)]
        self.assertEqual(len(list((self.root / 'seeds').glob('*.json'))), MAX_SEEDS)
        self.assertTrue(all(c in self.sim.devices for c in clones))
        self.assertIn('personal', self.sim.devices)

    def test_surviving_simulator_xctest_is_in_use_after_host_runner_ends(self):
        rows = {10: (1, 0, "launchd_sim /Users/levi/Library/Developer/CoreSimulator/Devices/owned/data/var/run/launchd_bootstrap.plist"),
                11: (10, 0, "/Xcode/usr/bin/xctest /bundle/Tests.xctest"),
                20: (1, 0, "launchd_sim /Users/levi/Library/Developer/CoreSimulator/Devices/personal/data/var/run/launchd_bootstrap.plist")}
        with patch('simulator_pool.process_sample', return_value=rows):
            self.assertTrue(device_in_use('owned'))
            self.assertFalse(device_in_use('personal'))
        rows[11] = (10, 0, "/bundle/UITests-Runner.app/UITests-Runner")
        with patch('simulator_pool.process_sample', return_value=rows):
            self.assertTrue(device_in_use('owned'))
        rows = {30: (1, 0, "launchd_sim /Users/levi/Library/Developer/XCTestDevices/clone/data/var/run/launchd_bootstrap.plist"),
                31: (30, 0, "/bundle/UITests-Runner.app/UITests-Runner")}
        with patch('simulator_pool.process_sample', return_value=rows):
            self.assertTrue(device_in_use('clone'))
            self.assertFalse(device_in_use('owned'))

    def test_xcode_testing_clones_of_the_lease_are_deleted_and_no_other_device(self):
        first = self.pool.create('27.0', 'iPhone 17 Pro', 101)
        second = self.pool.create('27.0', 'iPhone 17 Pro', 102)
        mine, other = self.sim.devices[first]['name'], self.sim.devices[second]['name']
        self.sim.clone_for_testing('clone-1', 'Clone 1 of ' + mine)
        self.sim.clone_for_testing('clone-2', 'Clone 2 of ' + mine)
        self.sim.clone_for_testing('other-clone', 'Clone 1 of ' + other)
        self.sim.clone_for_testing('unrelated', 'Clone 1 of My iPhone')
        self.sim.clone_for_testing('named-alike', mine)
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            self.assertTrue(self.pool.cleanup(first, 101))
        self.assertIn('Simulator deleted %s (%s)' % (mine, first), stderr.getvalue())
        self.assertIn('Xcode testing clones of %s: 2 found' % mine, stderr.getvalue())
        self.assertIn('Xcode testing clone deleted: Clone 1 of %s (clone-1)' % mine, stderr.getvalue())
        self.assertIn('Xcode testing clone deleted: Clone 2 of %s (clone-2)' % mine, stderr.getvalue())
        self.assertNotIn(other, stderr.getvalue())
        self.assertEqual(sorted(self.sim.testing), ['named-alike', 'other-clone', 'unrelated'])
        self.assertIn(second, self.sim.devices); self.assertIn('personal', self.sim.devices)
        deletes = [c for c in self.sim.calls if 'delete' in c]
        self.assertEqual(sorted(deletes), sorted([['delete', first], ['--set', 'testing', 'delete', 'clone-1'],
                                                  ['--set', 'testing', 'delete', 'clone-2']]))

    def test_a_testing_clone_still_in_use_keeps_the_lease_for_a_later_reap(self):
        first = self.pool.create('27.0', 'iPhone 17 Pro', 101)
        self.sim.clone_for_testing('clone-1', 'Clone 1 of ' + self.sim.devices[first]['name'])
        self.sim.clone_for_testing('clone-2', 'Clone 2 of ' + self.sim.devices[first]['name'])
        self.busy.add('clone-1')
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            self.assertFalse(self.pool.cleanup(first, 101))
        self.assertRegex(stderr.getvalue(), r'Xcode testing clone .*\(clone-1\) is still in use; kept')
        self.assertRegex(stderr.getvalue(), r'Xcode testing clone deleted: .*\(clone-2\)')
        self.assertEqual(sorted(self.sim.testing), ['clone-1'])
        self.assertEqual(len(list((self.root / 'leases').glob('*.json'))), 1)
        del self.owners[101]
        with self.pool.lock(): self.pool.reap()
        self.assertEqual(sorted(self.sim.testing), ['clone-1'])
        self.busy.clear()
        with self.pool.lock(): self.pool.reap()
        self.assertEqual(self.sim.testing, {})
        self.assertEqual(list((self.root / 'leases').glob('*.json')), [])

    def test_in_flight_simulator_clone_is_preserved_without_a_recorded_udid(self):
        path = self.root / 'leases' / 'preparing.json'
        record = {'name': 'NuxieSDKTest-in-flight', 'runtime': self.sim.runtime,
                  'ownerPid': 999, 'ownerBirth': 'gone'}
        self.pool.write(path, record); self.busy.add(record['name'])
        with self.pool.lock(): self.pool.reap()
        self.assertTrue(path.exists())
        self.busy.clear()
        with self.pool.lock(): self.pool.reap()
        self.assertFalse(path.exists())

    def test_transient_process_timeout_restarts_the_quiet_window(self):
        clock = [0.0]; samples = [0]
        def sample(_):
            samples[0] += 1
            if samples[0] == 3:
                clock[0] += 6
                raise subprocess.TimeoutExpired('ps', 5)
            return {10: 1.0}
        with patch('simulator_pool.cpu_sample', side_effect=sample), \
                patch('simulator_pool.time.monotonic', side_effect=lambda: clock[0]), \
                patch('simulator_pool.time.sleep', side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds)):
            wait_quiet('owned', timeout=30)
        self.assertEqual(samples[0], 9)

    def drive_quiet_wait(self, cpu, timeout=30):
        """Run wait_quiet on a fake clock, one second per sleep, with the
        device's total CPU seconds at each sample taken from `cpu`."""
        clock = [0.0]; samples = iter(cpu); stderr = io.StringIO()
        with patch('simulator_pool.cpu_sample', side_effect=lambda _: {10: next(samples)}), \
                patch('simulator_pool.time.monotonic', side_effect=lambda: clock[0]), \
                patch('simulator_pool.time.sleep', side_effect=lambda seconds: clock.__setitem__(0, clock[0] + seconds)), \
                contextlib.redirect_stderr(stderr):
            try:
                wait_quiet('owned', timeout=timeout)
            except TimeoutError as error:
                return stderr.getvalue(), error
        return stderr.getvalue(), None

    def test_the_quiet_wait_reports_its_samples_when_it_settles(self):
        # Two seconds at two cores, then five quiet seconds.
        err, error = self.drive_quiet_wait([0, 2, 4, 4, 4, 4, 4, 4])
        self.assertIsNone(error)
        self.assertIn('Simulator quiet wait: 7 samples, 2 busy, last busy 2.0s in, highest 2.00 cores', err)

    def test_the_quiet_wait_reports_its_samples_when_it_gives_up(self):
        err, error = self.drive_quiet_wait([n * 1.5 for n in range(100)], timeout=10)
        self.assertRegex(str(error), 'did not settle')
        self.assertIn('Simulator quiet wait: 9 samples, 9 busy, last busy 9.0s in, highest 1.50 cores', err)

    def test_cleanup_failure_keeps_the_original_preparation_error(self):
        self.sim.fail_boot = True
        with patch.object(self.pool, 'remove', side_effect=RuntimeError('observation unavailable')):
            with self.assertRaisesRegex(RuntimeError, 'simulator boot failed'):
                self.pool.create('27.0', 'iPhone 17 Pro', 101)
        self.assertEqual(len(list((self.root / 'seeds').glob('*.json'))), 1)

    def test_control_state_is_shared_across_isolated_test_home_directories(self):
        homes = self.root / 'account'; homes.mkdir()
        options = dict(control=self.sim, identity=self.owners.get, quiet=self.quiet.append,
                       in_use=lambda d: d in self.busy, developer=lambda: 'xcode-a')
        with patch('simulator_pool.pwd.getpwuid', return_value=SimpleNamespace(pw_dir=str(homes))):
            with patch.dict('os.environ', {'HOME': str(self.root / 'first-test-home')}):
                first = Pool(**options); identifier = first.create('27.0', 'iPhone 17 Pro', 101)
            with patch.dict('os.environ', {'HOME': str(self.root / 'second-test-home')}):
                second = Pool(**options)
                self.assertEqual(first.root, second.root)
                self.assertTrue(second.cleanup(identifier, 101))
        self.assertFalse((self.root / 'first-test-home').exists())
        self.assertFalse((self.root / 'second-test-home').exists())

    def test_live_owner_identity_is_independent_of_request_timezone(self):
        with patch.dict(os.environ, {'TZ': 'UTC'}):
            first = process_identity(os.getpid())
        with patch.dict(os.environ, {'TZ': 'Asia/Tokyo'}):
            second = process_identity(os.getpid())
        self.assertIsNotNone(first)
        self.assertEqual(first, second)

    def run_main(self, operation, **environment):
        stdout, stderr = io.StringIO(), io.StringIO()
        with patch('simulator_pool.Pool', return_value=self.pool), patch.dict(os.environ, environment), \
                contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            main(operation)
        return stdout.getvalue(), stderr.getvalue()

    def test_step_times_go_to_stderr_and_stdout_carries_only_the_udid(self):
        out, err = self.run_main('create', SIMULATOR_RUNNER_PID='101', SIMULATOR_OS_VERSION='27.0',
                                 SIMULATOR_DEVICE_TYPE='iPhone 17 Pro')
        udid = out.strip()
        self.assertEqual(out, udid + '\n')
        self.assertEqual(self.sim.devices[udid]['state'], 'Booted')
        for step in ('lock wait', 'reap', 'seed', 'clone', 'bootstatus', 'quiet wait'):
            self.assertRegex(err, r'Simulator step %s took \d+\.\ds' % step)
        name = self.sim.devices[udid]['name']
        out, err = self.run_main('cleanup', SIMULATOR_RUNNER_PID='101', SIMULATOR_UDID=udid)
        self.assertEqual(out, '')
        self.assertNotIn(udid, self.sim.devices)
        self.assertIn('Simulator deleted %s (%s)' % (name, udid), err)
        self.assertIn('Xcode testing clones of %s: 0 found' % name, err)
        for step in ('lock wait', 'in-use check', 'delete'):
            self.assertRegex(err, r'Simulator step %s took \d+\.\ds' % step)

    def test_step_times_are_printed_when_the_device_does_not_settle(self):
        def never_quiet(_):
            raise TimeoutError('simulator first-boot services did not settle within 180s')
        self.pool.quiet = never_quiet
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr), self.assertRaisesRegex(TimeoutError, 'did not settle'):
            self.pool.create('27.0', 'iPhone 17 Pro', 101)
        err = stderr.getvalue()
        for step in ('lock wait', 'bootstatus', 'quiet wait'):
            self.assertRegex(err, r'Simulator step %s took \d+\.\ds' % step)
        self.assertLess(err.index('Simulator step bootstatus'), err.index('Simulator step quiet wait'))

    def prepare(self, **clones):
        return self.run_main('create', SIMULATOR_RUNNER_PID='101', SIMULATOR_OS_VERSION='27.0',
                             SIMULATOR_DEVICE_TYPE='iPhone 17 Pro', **clones)

    def test_a_device_whose_tests_run_on_xcode_clones_is_not_waited_quiet(self):
        out, err = self.prepare(SIMULATOR_TESTS_ON_XCODE_CLONES='1')
        udid = out.strip()
        seed = next(d['udid'] for d in self.sim.devices.values() if d['name'].startswith('NuxieSDKBlank-'))
        # The blank seed still settles once; the device the run prepares does not.
        self.assertEqual(self.quiet, [seed])
        self.assertIn(['bootstatus', udid, '-b'], self.sim.calls)
        self.assertEqual(self.sim.devices[udid]['state'], 'Booted')
        self.assertIn("Simulator quiet wait skipped: the tests run on Xcode's clones of this device", err)

    def test_a_device_the_tests_run_on_is_waited_quiet(self):
        for clones in ({'SIMULATOR_TESTS_ON_XCODE_CLONES': '0'}, {}):
            with self.subTest(clones=clones):
                self.quiet.clear()
                with patch.dict(os.environ):
                    os.environ.pop('SIMULATOR_TESTS_ON_XCODE_CLONES', None)
                    out, err = self.prepare(**clones)
                self.assertEqual(self.quiet[-1], out.strip())
                self.assertNotIn('quiet wait skipped', err)
                self.assertRegex(err, r'Simulator step quiet wait took \d+\.\ds')

    def test_a_device_the_tests_run_on_still_reports_a_settle_failure(self):
        self.prepare(SIMULATOR_TESTS_ON_XCODE_CLONES='0')
        def never_quiet(_):
            raise TimeoutError('simulator first-boot services did not settle within 180s')
        self.pool.quiet = never_quiet
        stderr = io.StringIO()
        with patch('simulator_pool.Pool', return_value=self.pool), \
                patch.dict(os.environ, {'SIMULATOR_RUNNER_PID': '101', 'SIMULATOR_OS_VERSION': '27.0',
                                        'SIMULATOR_DEVICE_TYPE': 'iPhone 17 Pro', 'SIMULATOR_TESTS_ON_XCODE_CLONES': '0'}), \
                contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(stderr), \
                self.assertRaisesRegex(TimeoutError, 'did not settle'):
            main('create')
        for step in ('lock wait', 'clone', 'bootstatus', 'quiet wait'):
            self.assertRegex(stderr.getvalue(), r'Simulator step %s took \d+\.\ds' % step)

    def test_lock_wait_is_printed_when_the_queue_limit_is_passed(self):
        holder = os.open(self.root / 'boot.lock', os.O_RDWR | os.O_CREAT, 0o600)
        self.addCleanup(os.close, holder)
        fcntl.flock(holder, fcntl.LOCK_EX)
        clock = [0.0]
        stderr = io.StringIO()
        with patch('simulator_pool.time.monotonic', side_effect=lambda: clock[0]), \
                patch('simulator_pool.time.sleep', side_effect=lambda seconds: clock.__setitem__(0, clock[0] + 100)), \
                contextlib.redirect_stderr(stderr), self.assertRaisesRegex(TimeoutError, 'exceeded 600s'):
            with self.pool.lock():
                pass
        self.assertRegex(stderr.getvalue(), r'Simulator step lock wait took 700\.0s')

    def test_pool_and_receipts_cannot_be_symlinks(self):
        with tempfile.TemporaryDirectory() as target:
            link = self.root / 'linked'; link.symlink_to(target, target_is_directory=True)
            with self.assertRaisesRegex(ValueError, 'private owned'):
                Pool(link)
        self.pool.create('27.0', 'iPhone 17 Pro', 101)
        receipt = next((self.root / 'leases').glob('*.json'))
        external = self.root / 'external.json'; receipt.rename(external); receipt.symlink_to(external)
        with self.assertRaisesRegex(ValueError, 'private owned'):
            with self.pool.lock(): self.pool.reap()


if __name__ == '__main__':
    unittest.main()
