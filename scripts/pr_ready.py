#!/usr/bin/env python3
"""Verify the live review, CI and selected functional checks of one GitHub PR."""

import argparse
import hashlib
import json
import shlex
import subprocess
import sys
from urllib.parse import urlsplit


THREADS = """query($owner: String!, $repo: String!, $number: Int!, $endCursor: String) {
  repository(owner: $owner, name: $repo) { pullRequest(number: $number) {
    headRefOid
    reviewThreads(first: 100, after: $endCursor) {
      pageInfo { hasNextPage endCursor }
      nodes { isResolved comments(first: 1) { nodes { url } } }
    }
  } }
}"""
FIELDS = 'url,headRefOid,state,isDraft,reviewDecision,mergeStateStatus'


def gh(*args):
    result = subprocess.run(['gh', *args], capture_output=True, text=True, check=False)
    if result.returncode:
        if args[:2] == ('pr', 'checks') and result.stderr.strip().startswith('no checks reported on the '):
            return []
        raise ValueError(result.stderr.strip() or f'gh {args[0]} exited {result.returncode}')
    return json.loads(result.stdout)


def discussion(host, owner, repo, number, head):
    entries = []
    for endpoint in (f'issues/{number}/comments', f'pulls/{number}/reviews'):
        pages = gh('api', '--hostname', host, '--paginate', '--slurp',
                   f'repos/{owner}/{repo}/{endpoint}?per_page=100')
        for page in pages:
            for item in page:
                if item['body'] and item['body'].strip():
                    entries.append((item['html_url'], item['body']))
    canonical = json.dumps([head, sorted(entries)], ensure_ascii=False).encode()
    return sorted(link for link, _ in entries), hashlib.sha256(canonical).hexdigest()[:16]


def open_threads(host, owner, repo, number, head):
    pages = gh('api', 'graphql', '--hostname', host, '--paginate', '--slurp',
               '-f', 'query=' + THREADS, '-f', 'owner=' + owner, '-f', 'repo=' + repo,
               '-F', 'number=' + number)
    if not pages:
        raise ValueError('No review thread response from GitHub')
    result = []
    for page in pages:
        current = page['data']['repository']['pullRequest']
        if current['headRefOid'] != head:
            raise ValueError('PR head changed during review. Run the gate again.')
        threads = current['reviewThreads']
        result.extend(thread['comments']['nodes'][0]['url'] for thread in threads['nodes']
                      if not thread['isResolved'])
    if threads['pageInfo']['hasNextPage']:
        raise ValueError('GitHub returned an incomplete list of review threads')
    return result


def verify(target, check_names, runs, test_command, acknowledged=None):
    pr = gh('pr', 'view', target, '--json', FIELDS)
    url, head = pr['url'], pr['headRefOid']
    print(f'{url} at {head}', flush=True)
    location = urlsplit(url)
    owner, repo, _, number = location.path.strip('/').split('/')
    problems = []
    if pr['state'] != 'OPEN' or pr['isDraft']:
        problems.append('PR is a draft or is no longer open')
    if pr['reviewDecision'] in ('CHANGES_REQUESTED', 'REVIEW_REQUIRED'):
        problems.append(f"Reviewer decision: {pr['reviewDecision']}")
    if pr['mergeStateStatus'] not in ('CLEAN', 'HAS_HOOKS'):
        problems.append(f"GitHub merge status: {pr['mergeStateStatus']}")

    source = (location.hostname, owner, repo, number, head)
    problems.extend('Unresolved thread: ' + url for url in open_threads(*source))
    links, digest = discussion(*source)
    if links and digest != acknowledged:
        problems.extend(links)
        problems.append('Read these discussion comments and reviews, address findings, then pass '
                        f'--ack-discussion {digest}')

    check_args = ('pr', 'checks', url, '--json', 'workflow,name,bucket,state,link')
    checks = gh(*check_args)
    passed = []
    qualified_names = {}
    short_names = {}
    for check in checks:
        label = check['name']
        short_names.setdefault(label, []).append(check)
        if check['workflow']:
            label = f"{check['workflow']} / {check['name']}"
            qualified_names.setdefault(label, []).append(check)
        if check['bucket'] == 'pass' and check['state'] == 'SUCCESS':
            passed.append(check)
        elif check['bucket'] not in ('pass', 'skipping'):
            problems.append(f"{check['bucket']}: {label} {check['link']}")
    if not passed and not (runs or test_command):
        problems.append('No passing CI checks on this revision')
    for name in check_names:
        matches = qualified_names.get(name, short_names.get(name, []))
        if len(matches) > 1:
            problems.append(f'Ambiguous CI job name: {name}. Select a unique workflow / job or a run and step.')
        elif not matches or matches[0] not in passed:
            problems.append('Selected check did not pass: ' + name)
        else:
            print('Verified check:', name, matches[0]['link'])

    for run_id, required_step in runs:
        if not str(run_id).isdecimal():
            raise ValueError(f'Invalid Actions run ID: {run_id}')
        run = gh('run', 'view', str(run_id), '--repo', f'{location.hostname}/{owner}/{repo}',
                 '--json', 'headSha,status,conclusion,url,jobs')
        successful_steps = {f"{job['name']} / {step['name']}" for job in run['jobs']
                            if job['conclusion'] == 'success' for step in job['steps']
                            if step['conclusion'] == 'success'}
        if (run['headSha'] != head or run['status'] != 'completed'
                or run['conclusion'] != 'success' or required_step not in successful_steps):
            problems.append(f"Unverified {required_step} in {run['url']}: {run['status']} "
                            f"{run['conclusion']} at {run['headSha']}")
        else:
            print('Verified build:', run['url'])
    if test_command:
        sha = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
        if sha != head or subprocess.check_output(['git', 'status', '--porcelain'], text=True):
            problems.append('The local test requires a clean checkout of this PR head')
        elif subprocess.run(test_command, check=False).returncode:
            problems.append('The selected local test failed')
        else:
            print('Passed on', head, shlex.join(test_command))
    if not problems and (open_threads(*source) or discussion(*source) != (links, digest)
                         or gh(*check_args) != checks):
        problems.append('Review threads, discussion or CI changed during verification. Run the gate again.')
    if gh('pr', 'view', url, '--json', FIELDS) != pr:
        problems.append('PR head or review/merge status changed. Run the gate again.')
    for problem in problems:
        print(problem, file=sys.stderr)
    if not problems:
        print('PASS: review threads, CI and the selected verification are clear.')
    return not problems


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('pr', help='PR number in the current checkout, or its full URL')
    parser.add_argument('--check', action='append', default=[], help='CI job name or workflow / job name')
    parser.add_argument('--ack-discussion', help='current discussion digest, after addressing its findings')
    parser.add_argument('--run', action='append', nargs=2, metavar=('ID', 'JOB / STEP'), default=[],
                        help='a functional Actions run and the exact job / step that must have passed')
    parser.add_argument('--test', nargs=argparse.REMAINDER, help='local verification command, including arguments')
    args = parser.parse_args()
    if not (args.check or args.run or args.test):
        parser.error('select a check, a build run, or a local test that exercises the change')
    try:
        return 0 if verify(args.pr, args.check, args.run, args.test, args.ack_discussion) else 1
    except (OSError, ValueError, KeyError, IndexError, TypeError, subprocess.CalledProcessError) as error:
        print(f'Could not verify the PR: {error}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
