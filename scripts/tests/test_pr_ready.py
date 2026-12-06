"""Exercise the PR gate against the GitHub CLI responses it consumes."""

import contextlib
import io
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pr_ready


class ReadyTest(unittest.TestCase):
    def setUp(self):
        self.pr = dict(url='https://github.com/smg-project/smg/pull/42', headRefOid='abc',
                       state='OPEN', isDraft=False, reviewDecision='APPROVED', mergeStateStatus='CLEAN')
        self.page = dict(headRefOid='abc', reviewThreads=dict(nodes=[], pageInfo=dict(hasNextPage=False)))
        self.pages = [dict(data=dict(repository=dict(pullRequest=self.page)))]
        self.check = dict(workflow='PR tests', name='tooling', bucket='pass', state='SUCCESS', link='job-url')
        self.checks = [self.check]
        self.run = dict(headSha='abc', status='completed', conclusion='success', url='run-url',
                        jobs=[dict(name='image', conclusion='success',
                                   steps=[dict(name='build', conclusion='success')])])
        self.heads = []
        self.discussion = []

    def gh(self, *args):
        if args[:2] == ('pr', 'view'):
            return self.heads.pop(0) if self.heads else self.pr.copy()
        if args[:2] == ('pr', 'checks'):
            return self.checks
        if args[:2] == ('api', 'graphql'):
            self.assertIn('--paginate', args)
            self.assertIn('--slurp', args)
            return self.pages
        if args[0] == 'api':
            return [self.discussion] if '/issues/' in args[-1] else [[]]
        if args[:2] == ('run', 'view'):
            self.assertIn('github.com/smg-project/smg', args)
            return self.run
        self.fail(args)

    def verify(self, names=('PR tests / tooling',), runs=(), command=(), ack=None):
        with patch.object(pr_ready, 'gh', self.gh), contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()):
            return pr_ready.verify('42', names, runs, command, ack)

    def test_clean_head_with_matching_functional_checks(self):
        self.assertTrue(self.verify(runs=[(123, 'image / build')]))
        self.checks = []
        self.assertTrue(self.verify(names=[], runs=[(123, 'image / build')]))

    def test_edited_discussion_requires_a_fresh_read(self):
        self.discussion = [dict(html_url='comment-url', body='Fix the tag')]
        self.assertFalse(self.verify())
        with patch.object(pr_ready, 'gh', self.gh):
            _, digest = pr_ready.discussion('github.com', 'smg-project', 'smg', '42', 'abc')
        self.assertTrue(self.verify(ack=digest))
        self.discussion[0]['body'] = 'The image is missing arm64'
        self.assertFalse(self.verify(ack=digest))

    def test_unresolved_outdated_thread_on_later_page(self):
        self.pages.append(dict(data=dict(repository=dict(pullRequest=dict(
            headRefOid='abc', reviewThreads=dict(pageInfo=dict(hasNextPage=False), nodes=[dict(
                isResolved=False, isOutdated=True, comments=dict(nodes=[dict(url='thread-url')]))]))))))
        self.assertFalse(self.verify())

    def test_pending_failed_or_missing_evidence_never_passes(self):
        for bucket in ('fail', 'cancel', 'pending', 'skipping', 'unknown'):
            with self.subTest(bucket=bucket):
                self.checks = [self.check, dict(self.check, name='build', bucket=bucket)]
                self.assertFalse(self.verify(names=('build',)))
        self.checks = [dict(self.check, state='NEUTRAL')]
        self.assertFalse(self.verify())
        self.checks = []
        self.assertFalse(self.verify())
        self.checks = [self.check, dict(self.check, workflow='other')]
        self.assertFalse(self.verify(names=['tooling']))
        self.assertTrue(self.verify(names=['PR tests / tooling']))

    def test_qualified_check_takes_precedence_over_another_jobs_short_name(self):
        self.checks = [
            dict(self.check, workflow='Build', name='unit', bucket='skipping', state='SKIPPED'),
            dict(self.check, workflow='Other', name='Build / unit'),
        ]
        self.assertFalse(self.verify(names=['Build / unit']))
        self.assertTrue(self.verify(names=['Other / Build / unit']))
        self.checks.pop(0)
        self.assertTrue(self.verify(names=['Build / unit']))

    def test_classic_status_does_not_hide_a_skipped_actions_job(self):
        status = dict(self.check, workflow='', name='tooling')
        job = dict(self.check, workflow='Build', name='tooling', bucket='skipping', state='SKIPPED')
        self.checks = [status, job]
        self.assertFalse(self.verify(names=['tooling']))
        self.assertFalse(self.verify(names=['Build / tooling']))
        self.checks = [dict(status, name='Build / tooling'), job]
        self.assertFalse(self.verify(names=['Build / tooling']))
        self.checks = [status]
        self.assertTrue(self.verify(names=['tooling']))

    def test_reviews_conflicts_and_changing_heads(self):
        for changes in [dict(reviewDecision='CHANGES_REQUESTED'), dict(reviewDecision='REVIEW_REQUIRED'),
                        dict(mergeStateStatus='BLOCKED'), dict(mergeStateStatus='DIRTY'), dict(isDraft=True)]:
            with self.subTest(changes=changes):
                self.heads = [dict(self.pr, **changes)] * 2
                self.assertFalse(self.verify())
        self.heads = [self.pr, dict(self.pr, headRefOid='new')]
        self.assertFalse(self.verify())

    def test_missing_page_or_changed_head_during_pagination(self):
        self.page['reviewThreads']['pageInfo']['hasNextPage'] = True
        with self.assertRaisesRegex(ValueError, 'incomplete'):
            self.verify()
        self.page['headRefOid'] = 'new'
        with self.assertRaisesRegex(ValueError, 'head changed'):
            self.verify()

    def test_manual_run_must_finish_real_work_on_this_head(self):
        original = self.run
        for changes in [dict(headSha='old'), dict(status='in_progress'), dict(conclusion='failure'),
                        dict(jobs=[]), dict(jobs=[dict(name='image', conclusion='skipped', steps=[])]),
                        dict(jobs=[dict(name='image', conclusion='success',
                                        steps=[dict(name='setup', conclusion='success'),
                                               dict(name='build', conclusion='skipped')])])]:
            with self.subTest(changes=changes):
                self.run = dict(original, **changes)
                self.assertFalse(self.verify(names=(), runs=[(123, 'image / build')]))

    def test_local_test_must_run_successfully_on_clean_matching_head(self):
        for head, dirty, code, expected in [('abc', '', 0, True), ('abc', '', 1, False),
                                           ('abc', ' M file', 0, False), ('old', '', 0, False)]:
            with self.subTest(head=head, dirty=dirty, code=code), \
                    patch.object(pr_ready.subprocess, 'check_output', side_effect=[head, dirty]), \
                    patch.object(pr_ready.subprocess, 'run') as execute:
                execute.return_value.returncode = code
                self.assertEqual(self.verify(names=(), command=['verify']), expected)
                self.assertEqual(execute.called, head == 'abc' and not dirty)
