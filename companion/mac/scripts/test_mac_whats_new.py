#!/usr/bin/env python3
"""Regression tests against the production Mac release notes preparation path."""
import copy
from contextlib import ExitStack
import json
import pathlib
import plistlib
import subprocess
import tempfile
import unittest
from unittest import mock

import mac_whats_new as wn


class MacWhatsNewTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo = pathlib.Path(self.temp.name)
        self.git('init', '-q')
        self.git('config', 'user.name', 'Release test')
        self.git('config', 'user.email', 'test@example.invalid')
        (self.repo / '.gitignore').write_text('build/\n')
        (self.repo / 'feature.swift').write_text('old source')
        self.git('add', '.')
        self.git('commit', '-qm', 'public baseline')
        self.before = self.git('rev-parse', 'HEAD')
        (self.repo / 'feature.swift').write_text('new source')
        self.git('commit', '-qam', 'new feature')
        self.source = self.git('rev-parse', 'HEAD')
        self.baseline = dict(product='Violet Agent', bundle_id='com.immortal.violet.agent',
                             version='1.3.6', build='14', source_commit=self.before,
                             published_at='2026-12-12T11:50:43Z', evidence='verified release metadata URL')
        self.build = self.repo / 'build'
        self.build.mkdir()
        self.receipt = self.build / 'baseline.json'
        self.receipt.write_text(json.dumps(self.baseline))
        self.app = self.build / 'Test.app'
        self.resources = self.app / 'Contents/Resources'
        self.resources.mkdir(parents=True)
        (self.app / 'Contents/Info.plist').write_bytes(plistlib.dumps(dict(CFBundleShortVersionString='1.3.7',CFBundleVersion='15', VioletSourceCommit=self.source)))
        self.notes = dict(schema=1, product='mac', version='1.3.7', build='15', date='12 December',
                          source_commit=self.source,
                          baseline={k:self.baseline[k] for k in ('version','build','source_commit','evidence')},
                          features=[dict(title='New feature',line='Open the new feature in Settings.',mark='settings')])
        (self.resources / 'whats-new-settings.png').write_bytes((wn.REPO / 'companion/mac/VioletAgent/WhatsNewArt/whats-new-settings.png').read_bytes())

    def git(self, *args):
        return subprocess.check_output(['git', *args], cwd=self.repo, text=True).strip()

    def prepare(self, **kwargs):
        return wn.prepare(self.app, baseline_path=self.receipt, verify_live=False, repo=self.repo, **kwargs)

    def test_real_source_dirty_and_untracked_refused(self):
        self.assertEqual(wn.source_identity(self.repo), self.source)
        (self.repo / 'feature.swift').write_text('dirty')
        with self.assertRaisesRegex(ValueError, 'dirty'):
            wn.source_identity(self.repo)
        self.git('checkout', '--', 'feature.swift')
        (self.repo / 'untracked.swift').write_text('untracked')
        with self.assertRaisesRegex(ValueError, 'dirty'):
            wn.source_identity(self.repo)

    def test_baseline_rejects_os_metadata_stale_build_and_nonancestor(self):
        for patch in [dict(bundle_id='os'), dict(build='15'), dict(version='1.3.7'), dict(source_commit='0'*40),dict(evidence='')]:
            with self.subTest(patch=patch):
                self.receipt.write_text(json.dumps(self.baseline | patch))
                with self.assertRaises((ValueError, subprocess.CalledProcessError)):
                    wn.load_baseline(self.receipt,'1.3.7','15',self.source,repo=self.repo)

    def test_live_release_drift_blocks_default_baseline(self):
        from io import BytesIO
        with mock.patch.object(wn.urllib.request, 'urlopen', return_value=BytesIO(json.dumps(self.baseline | dict(version='1.3.8')).encode())) as fetch:
            with self.assertRaisesRegex(ValueError,'Public Mac release changed'):
                wn.load_baseline(self.receipt,'1.3.7','15',self.source,repo=self.repo,verify_live=True)
            request = fetch.call_args.args[0]
            self.assertEqual(request.full_url, wn.LATEST)
            self.assertEqual(request.get_header('User-agent'), 'Violet-Agent-Mac-Release/1.0')

    def test_release_model_override_and_safe_failure(self):
        with mock.patch.dict(wn.os.environ, {'VIOLET_MAC_WHATS_NEW_CODEX_MODEL': 'release-model'}), \
             mock.patch.object(wn, 'run_llm_cli', side_effect=subprocess.CalledProcessError(
                 1, ['codex', 'private draft'], stderr='ERROR: unsupported model')) as run:
            with self.assertRaisesRegex(ValueError, 'unsupported model') as failure:
                wn.generate('1.3.7', '15', '12 December', self.source, self.notes['baseline'],
                            provider='codex', repo=self.repo)
            self.assertEqual(run.call_args.kwargs['codex_model'], 'release-model')
            self.assertNotIn('private draft', str(failure.exception))

    def test_actual_two_pass_generation_and_claude_failure_fallback(self):
        response = json.dumps({'features': self.notes['features']})
        with mock.patch.object(wn,'run_llm_cli',side_effect=[RuntimeError('Codex unavailable'),response,response]) as runner:
            data = wn.generate('1.3.7','15','12 December',self.source,self.notes['baseline'],repo=self.repo)
            self.assertEqual(data,self.notes)
            self.assertEqual([c.args[0] for c in runner.call_args_list],['codex','claude','claude'])
            self.assertIn(self.before,runner.call_args_list[-1].args[1])
            self.assertIn('adversarial second-pass',runner.call_args_list[-1].args[1])
        with mock.patch.object(wn,'run_llm_cli',side_effect=RuntimeError('offline')):
            with self.assertRaisesRegex(ValueError,'No provider'):
                wn.generate('1.3.7','15','12 December',self.source,self.notes['baseline'],repo=self.repo)

    def test_invalid_fact_check_receives_one_bounded_recheck(self):
        valid = json.dumps({'features': self.notes['features']})
        bad = json.dumps({'features': [dict(self.notes['features'][0], line='x' * 78 + '.')]})
        when = wn.datetime.datetime(2026, 12, 12)
        with mock.patch.object(wn, 'run_llm_cli', side_effect=[valid, bad, valid]) as run, mock.patch.object(wn.datetime, 'datetime') as clock:
            clock.now.return_value = when
            self.assertEqual(self.prepare(), self.notes)
            self.assertIn('validation_errors', run.call_args.args[1])
            self.assertIn('1..75', run.call_args.args[1])
        with mock.patch.object(wn, 'run_llm_cli', return_value=bad) as run:
            with self.assertRaisesRegex(ValueError, 'No provider'):
                wn.generate('1.3.7', '15', '12 December', self.source, self.notes['baseline'],
                            provider='codex', repo=self.repo)
            self.assertEqual(run.call_count, 3)

    def test_empty_generation_is_saved_and_packaged_without_padding(self):
        with mock.patch.object(wn,'run_llm_cli',return_value='{"features": []}'):
            notes = self.prepare()
        self.assertEqual(notes['features'],[])
        self.assertEqual(wn.read_bundle(self.app)['features'],[])
        with mock.patch.object(wn,'run_llm_cli',side_effect=AssertionError('must remain offline')):
            self.assertEqual(self.prepare(),notes)

    def test_review_override_exact_source_version_and_build(self):
        override = self.build / 'review.json'
        override.write_text(json.dumps(self.notes))
        with mock.patch.object(wn,'run_llm_cli',side_effect=AssertionError('override must be offline')):
            self.prepare(override=override)
        self.assertEqual(wn.read_bundle(self.app,source=self.source), self.notes)
        for patch in [dict(version='1.3.6'), dict(build='14'), dict(source_commit=self.before),dict(baseline={})]:
            override.write_text(json.dumps(self.notes | patch))
            with self.assertRaisesRegex(ValueError,'Stale or invalid'):
                self.prepare(override=override)

    def test_bundle_missing_invalid_stale_assets_and_notes(self):
        with self.assertRaises(FileNotFoundError):
            wn.read_bundle(self.app)
        target = self.resources / 'whats-new.json'
        target.write_text('{')
        with self.assertRaises(ValueError):
            wn.read_bundle(self.app)
        target.write_text(json.dumps(self.notes))
        self.assertEqual(wn.read_bundle(self.app),self.notes)
        (self.resources / 'whats-new-settings.png').unlink()
        with self.assertRaisesRegex(ValueError,'illustration'):
            wn.read_bundle(self.app)

    def test_compilation_stamp_rejects_changed_source_and_wrong_app(self):
        wn.stamp_build(self.app,self.source,repo=self.repo)
        (self.repo / 'feature.swift').write_text('changed during compile')
        with self.assertRaisesRegex(ValueError,'dirty'):
            wn.stamp_build(self.app,self.source,repo=self.repo)
        self.git('checkout','--','feature.swift')
        with self.assertRaisesRegex(ValueError,'Source changed'):
            wn.stamp_build(self.app,self.before,repo=self.repo)
        info_path = self.app / 'Contents/Info.plist'
        info = plistlib.loads(info_path.read_bytes())
        info.pop('VioletSourceCommit')
        info_path.write_bytes(plistlib.dumps(info))
        with self.assertRaisesRegex(ValueError,'source stamp'):
            self.prepare()

    def test_signing_rechecks_provenance_and_public_baseline(self):
        target = self.resources / 'whats-new.json'
        target.write_text(json.dumps(self.notes))
        with mock.patch.dict(wn.os.environ,{'VIOLET_MAC_WHATS_NEW_BASELINE':str(self.receipt)}):
            self.assertEqual(wn.verify_for_signing(self.app,self.source,repo=self.repo),self.notes)
            self.receipt.write_text(json.dumps(self.baseline | dict(evidence='another verified receipt')))
            with self.assertRaisesRegex(ValueError,'baseline changed'):
                wn.verify_for_signing(self.app,self.source,repo=self.repo)
        (self.resources / 'whats-new-settings.png').write_bytes(b'corrupt PNG')
        with self.assertRaisesRegex(ValueError,'illustration'):
            wn.read_bundle(self.app)

    def test_generator_source_changes_between_passes_are_rejected(self):
        def mutate(provider, prompt, **kwargs):
            (self.repo / 'feature.swift').write_text('changed')
            return json.dumps({'features':self.notes['features']})
        with mock.patch.object(wn,'run_llm_cli',side_effect=mutate):
            with self.assertRaisesRegex(ValueError,'No provider'):
                wn.generate('1.3.7','15','12 December',self.source,self.notes['baseline'],repo=self.repo)

    def test_real_assembler_prepares_release_and_keeps_preview_offline(self):
        import assemble_release_app as assembly
        override = self.build / 'review.json'
        override.write_text(json.dumps(self.notes))
        output = self.build / 'Out.app'
        kwargs = dict(built_app=self.app,out_app=output,repo_root=self.repo,
                      sparkle_stage=self.build, public_ed_key='test',cli_archives=self.build,
                      shield_stage=self.build,emulator_cache=None,emulator_image_dir=None,
                      bundle_emulator_flag=False,bundle_toolchain_flag=False,skip_codesign=True)
        with ExitStack() as stack:
            stack.enter_context(mock.patch.object(assembly.companion_accounts,'bundle'))
            stack.enter_context(mock.patch.object(assembly.shield_models,'bundle_assets',return_value=0))
            stack.enter_context(mock.patch.object(assembly.bundle_runtime,'bundle_runtime'))
            stack.enter_context(mock.patch.object(assembly.sparkle_framework,'cmd_embed',return_value=0))
            stack.enter_context(mock.patch.object(assembly.sparkle_framework,'validate_app_bundle',return_value=[]))
            stack.enter_context(mock.patch.dict(wn.os.environ,{'VIOLET_MAC_WHATS_NEW_BASELINE':str(self.receipt),'VIOLET_MAC_WHATS_NEW_NOTES':str(override)}))
            stack.enter_context(mock.patch.object(wn,'run_llm_cli',side_effect=AssertionError('must remain offline')))
            assembly.assemble_app(**kwargs)
            self.assertEqual(wn.read_bundle(output,source=self.source),self.notes)
            override.write_text('{"invalid":true}')
            with self.assertRaisesRegex(ValueError,'Stale or invalid'):
                assembly.assemble_app(**kwargs)
            # Actual preview entry path bypasses generation and baseline lookups entirely.
            assembly.assemble_app(**kwargs,preview_profile='IsolatedTest',preview_bundle_id='test.whatsnew')
            self.assertFalse((output / 'Contents/Resources/whats-new.json').exists())

    def test_validator_does_not_coerce_invalid_types_or_overflow(self):
        for patch in [dict(features=None),dict(features=[{}]),dict(features=[self.notes['features'][0]]*4), dict(build=15),dict(date={}),dict(schema=True),dict(version='١.٣.٧'),dict(date=' 12 December')]:
            self.assertTrue(wn.validate_notes(self.notes | patch))
        for patch in [dict(title='One two three four five'),dict(line='x'*76),dict(mark=[]),dict(phones='both'),dict(line='Sentence one. Sentence two.'),dict(title='Two\x00 words'),dict(line='No punctuation'),dict(title=' New feature'),dict(line='Open Settings. ')]:
            notes = copy.deepcopy(self.notes)
            notes['features'][0].update(patch)
            self.assertTrue(wn.validate_notes(notes))
        duplicate = dict(self.notes['features'][0], title='new feature')
        self.assertTrue(wn.validate_notes(self.notes | dict(features=self.notes['features']+[duplicate])))
        self.assertTrue(wn.validate_notes(self.notes | dict(extra='x'*65536)))
        self.assertFalse(wn.validate_notes(self.notes | dict(features=[])))


if __name__ == '__main__':
    unittest.main()
