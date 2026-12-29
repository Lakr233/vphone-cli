const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');
const {
    VERDICT_LABELS, LIMIT_LABEL, LIMIT_MARKER, inputId, contextId, baseRefDigest, diffDigest, marker, metaMarker,
    parseReviewMeta, botReviews, hasReview, hasSameHeadReview, hasCompetingReview, isReleaseBranchPull,
    listActiveReviewTargets, isAlreadyActive, checkLimit, cooldownReason, renderLimitNotice,
    discoverReviews, prepareReview, validateResult, verdict, changedLines, readDiff, readContextDiff,
    renderReview, publishReview, markReviewError,
} = require('./pr-review.cjs');

const HEAD = 'a'.repeat(40);
const BASE = 'b'.repeat(40);
const DIFF = `diff --git a/web/src/lib/sessionListSearch.ts b/web/src/lib/sessionListSearch.ts
--- a/web/src/lib/sessionListSearch.ts
+++ b/web/src/lib/sessionListSearch.ts
@@ -244 +245 @@
-        sessions: group.sessions,
+        sessions: sortSessionsBySearchRelevance(group.sessions, index),
`;

function pull() {
    return {
        number: 1842,
        title: 'Rank session search by relevance',
        body: 'Searching Home buries title hits below recent /home/ path matches.',
        head: { sha: HEAD }, base: { sha: BASE, ref: 'main' },
        user: { login: 'contributor' }, state: 'open', draft: false, labels: [],
        html_url: 'https://github.com/Lakr233/vphone-cli/pull/1842',
    };
}

function assessment(status = 'pass') {
    return {
        status,
        summary: status === 'not_reviewed' ? 'Waiting for the preceding stage.' : 'The problem and proposed behavior are clear.',
        evidence: status === 'not_reviewed' ? [] : ['PR description and existing session list behavior.'],
        suggestions: status === 'needs_changes' ? ['Use the existing capability to meet this use case.'] : [],
    };
}

const SOUND = ['pass', 'needs_evidence'];

function result(requirement = 'pass', approach = 'pass') {
    if (requirement !== 'pass') approach = 'not_reviewed';
    return {
        language: 'en',
        requirement: assessment(requirement),
        approach: assessment(approach),
        code: {
            status: SOUND.includes(approach) ? 'reviewed' : 'not_reviewed',
            summary: SOUND.includes(approach) ? 'Reviewed the complete PR diff.' : 'Waiting for the preceding stage.',
            findings: [],
        },
        questions: [requirement, approach].some(status => ['needs_clarification', 'needs_evidence'].includes(status))
            ? ['Which user-visible behavior is intended?'] : [],
        testing: ['A dedicated regression test would improve coverage.'],
    };
}

function finding(overrides = {}) {
    return {
        severity: 'Minor', title: 'Keep the project pin divider coherent',
        body: 'Searching home interleaves pinned and ordinary rows, producing two pin dividers.',
        path: 'web/src/lib/sessionListSearch.ts', line: 245, side: 'RIGHT',
        suggestion: 'Hide the pin divider during relevance sorting and add a component regression test.',
        ...overrides,
    };
}

function review(overrides = {}) {
    return {
        id: 1, body: 'Previous review\n\n*vphone Bot*', commit_id: HEAD, state: 'COMMENTED',
        user: { type: 'Bot', login: 'github-actions[bot]' }, submitted_at: '2026-09-13T00:00:00Z',
        ...overrides,
    };
}

function harness(t) {
    const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'vphone-pr-review-test-'));
    t.after(() => fs.rmSync(temporary, { recursive: true, force: true }));
    const state = {
        pull: pull(), reviews: [], posts: [], outputs: {}, diffReads: 0, getCalls: 0,
        createdLabels: [], warnings: [], existingLabels: new Set(),
    };
    const labelNames = () => state.pull.labels.map(label => label.name);
    const env = {
        GITHUB_WORKSPACE: path.resolve(__dirname, '../..'),
        RUNNER_TEMP: temporary,
        REVIEW_COOLDOWN_MINUTES: '0',
    };
    const context = { repo: { owner: 'Lakr233', repo: 'vphone-cli' }, payload: { pull_request: { number: 1842 } } };
    const core = {
        info: () => {},
        warning: message => { state.warnings.push(message); },
        setOutput: (key, value) => { state.outputs[key] = value; },
        summary: { addRaw: () => ({ write: async () => {} }) },
    };
    const github = {
        rest: { issues: {
            removeLabel: async ({ issue_number, name }) => {
                assert.equal(issue_number, 1842);
                if (state.labelError) throw state.labelError;
                if (!labelNames().includes(name)) throw Object.assign(new Error('Label does not exist'), { status: 404 });
                state.pull.labels = state.pull.labels.filter(label => label.name !== name);
            },
            createLabel: async label => {
                if (state.labelError) throw state.labelError;
                if (state.existingLabels.has(label.name)) throw Object.assign(new Error('already_exists'), { status: 422 });
                state.existingLabels.add(label.name);
                state.createdLabels.push(label);
            },
            addLabels: async ({ issue_number, labels }) => {
                assert.equal(issue_number, 1842);
                if (state.labelError) throw state.labelError;
                for (const name of labels) {
                    if (!labelNames().includes(name)) state.pull.labels.push({ name });
                }
            },
        }, pulls: {
            get: async params => {
                if (params?.mediaType?.format === 'diff') {
                    state.pullDiffCalls = (state.pullDiffCalls || 0) + 1;
                    if (state.pullDiffError) throw state.pullDiffError;
                    return { data: state.pullDiff ?? DIFF };
                }
                state.getCalls++;
                state.onGet?.();
                return { data: structuredClone(state.pull) };
            },
            listReviews: () => {},
            createReview: async payload => {
                state.posts.push(payload);
                if (state.publishError) throw state.publishError;
                return { data: { html_url: 'https://github.com/Lakr233/vphone-cli/pull/1842#pullrequestreview-1' } };
            },
        } },
        paginate: async (method, params) => {
            assert.equal(method, github.rest.pulls.listReviews);
            assert.equal(params.per_page, 100);
            return structuredClone(state.reviews);
        },
    };
    return {
        state, env,
        prepare: async options => {
            const snapshot = await prepareReview({ github, context, core, env, ...options });
            env.REVIEW_CONTEXT_PATH = state.outputs.context_path;
            return snapshot;
        },
        publish: async value => {
            env.REVIEW_RESULT = typeof value === 'string' ? value : JSON.stringify(value);
            return publishReview({ github, context, core, env, getDiff: () => {
                state.diffReads++;
                return DIFF;
            } });
        },
        markError: () => markReviewError({ github, context, core, env }),
        labels: labelNames,
    };
}

for (const [requirement, approach] of [
    ['needs_changes', 'not_reviewed'], ['needs_clarification', 'not_reviewed'],
    ['pass', 'needs_changes'], ['pass', 'needs_clarification'],
]) {
    test(`publishes advisory ${requirement}/${approach} without reviewing code`, async t => {
        const h = harness(t);
        await h.prepare();
        await h.publish(result(requirement, approach));
        assert.equal(h.state.outputs.published, 'true');
        assert.equal(h.state.diffReads, 1);
        assert.equal(h.state.posts.length, 1);
        assert.equal(h.state.posts[0].event, 'COMMENT');
        assert.deepEqual(h.state.posts[0].comments, []);
        assert.match(h.state.posts[0].body, /Code — Not reviewed/);
        assert.doesNotMatch(h.state.posts[0].body, /No reportable code issues/);
        assert.equal(parseReviewMeta(h.state.posts[0]).diff, diffDigest(DIFF));
    });
}

test('#1842: optional IDF/phrase advice allows the divider regression to be reported', async t => {
    const h = harness(t);
    await h.prepare();
    const value = result();
    value.approach.suggestions = ['Demonstrate IDF benefit with two qualifying sessions.', 'Consider an exact-phrase bonus.'];
    value.code.findings = [finding()];
    await h.publish(value);
    const [posted] = h.state.posts;
    assert.equal(posted.commit_id, HEAD);
    assert.equal(posted.event, 'COMMENT');
    assert.equal(posted.comments.length, 1);
    assert.equal(posted.comments[0].line, 245);
    assert.match(posted.comments[0].body, /two pin dividers/);
    assert.match(posted.body, /Demonstrate IDF benefit/);
    assert.ok(posted.body.indexOf('Requirement — Pass') < posted.body.indexOf('Approach — Pass'));
    assert.ok(posted.body.indexOf('Approach — Pass') < posted.body.indexOf('Code — Reviewed'));
    assert.equal(h.state.posts.length, 1);
});

test('a clear bug fix without an issue can complete all stages with no code findings', async t => {
    const h = harness(t);
    await h.prepare();
    await h.publish(result());
    assert.match(h.state.posts[0].body, /No reportable code issues found/);
    assert.match(h.state.posts[0].body, /Not run \(automation/);
    assert.deepEqual(h.state.posts[0].comments, []);
});

test('renders Chinese status labels and questions, preserving the bot signature', async t => {
    const h = harness(t);
    await h.prepare();
    const value = result('needs_clarification');
    value.language = 'zh';
    value.requirement.summary = '目标使用场景尚不明确。';
    value.requirement.evidence = [];
    value.approach.summary = value.code.summary = '需要先明确需求。';
    value.questions = ['需要支持哪种用户操作？'];
    value.testing = [];
    await h.publish(value);
    const body = h.state.posts[0].body;
    assert.match(body, /评审模式: 首次评审/);
    assert.match(body, /需求合理性 — 需要澄清/);
    assert.match(body, /实现方向 — 未评审/);
    assert.match(body, /代码实现 — 未评审/);
    assert.match(body, /需要支持哪种用户操作/);
    assert.ok(body.endsWith('*vphone Bot*'));
    assert.doesNotMatch(body, /未发现可报告的代码缺陷/);
});

test('sorts inline findings by severity and supports removed-line anchors in one review', async t => {
    const h = harness(t);
    await h.prepare();
    const value = result();
    value.code.findings = [finding(), finding({ severity: 'Major', side: 'LEFT', line: 244 })];
    await h.publish(value);
    assert.equal(h.state.posts.length, 1);
    assert.equal(h.state.posts[0].comments.length, 2);
    assert.match(h.state.posts[0].comments[0].body, /^\*\*\[Major\]/);
    assert.equal(h.state.posts[0].comments[0].side, 'LEFT');
});

test('skips same-commit description edits after needs_changes automatically and allows manual context re-review', async t => {
    const h = harness(t);
    const initial = await h.prepare();
    assert.equal(initial.mode, 'initial');
    h.state.reviews = [review({ body: renderReview(result('needs_changes'), initial).body })];
    assert.equal((await h.prepare()).skipped, true);
    assert.equal(h.state.outputs.should_review, 'false');

    // Editing the description without pushing new commits must not trigger automatic re-review after needs_changes.
    h.state.pull.body += '\nThe target is the metadata search, not full-text search.';
    const autoSkip = await h.prepare();
    assert.equal(autoSkip.skipped, true);
    assert.match(autoSkip.reason, /no new commits/);
    assert.equal(h.state.outputs.should_review, 'false');

    // Manual dispatch can still trigger a context-only follow-up review on the same commit.
    h.env.MANUAL_RUN = 'true';
    const revised = await h.prepare();
    assert.equal(revised.mode, 'follow_up_context');
    assert.notEqual(revised.input_id, initial.input_id);
    assert.equal(revised.pull.head_sha, initial.pull.head_sha);
    assert.equal(revised.previous_review.id, 1);
    assert.equal(revised.previous_review.submitted_at, '2026-09-13T00:00:00Z');
    assert.equal(h.state.outputs.should_review, 'true');
    await h.publish(result());
    assert.match(h.state.posts[0].body, /follow-up after context changes/);
});

for (const [labelName, makeResult] of [
    ['needs_evidence', () => result('pass', 'needs_evidence')],
    ['needs_clarification', () => result('needs_clarification')],
]) {
    test(`allows same-commit description follow-up after ${labelName}, bounded by same-head cooldown starting round 2`, async t => {
        const h = harness(t);
        const initial = await h.prepare();
        const firstReview = review({
            id: 1,
            commit_id: HEAD,
            submitted_at: '2026-09-13T09:50:00Z',
            body: renderReview(makeResult(), initial, { diffId: diffDigest(DIFF) }).body,
        });
        h.state.reviews = [firstReview];

        // Unchanged description still skips (both same head and identical-diff rebase).
        assert.equal((await h.prepare()).skipped, true);
        h.state.pull.head.sha = 'c'.repeat(40);
        const unchangedRebase = await h.prepare();
        assert.equal(unchangedRebase.skipped, true);
        assert.match(unchangedRebase.reason, /unchanged/);
        h.state.pull.head.sha = HEAD;

        // Editing description unlocks automatic follow-up, but same-head cooldown applies starting round 2.
        h.state.pull.body += '\nAdded device run output and screenshot.';
        h.env.REVIEW_COOLDOWN_MINUTES = '30';
        const withinCooldownMs = Date.parse('2026-09-13T10:00:00Z');
        const cooled = await h.prepare({ nowMs: withinCooldownMs });
        assert.equal(cooled.skipped, true);
        assert.match(cooled.reason, /cooldown \(20m remaining\)/);

        const dh = discoverHarness([h.state.pull], { [h.state.pull.number]: h.state.reviews });
        const discCooled = await dh.discover({ REVIEW_COOLDOWN_MINUTES: '30' }, { nowMs: withinCooldownMs });
        assert.deepEqual(discCooled.prs, []);
        assert.match(discCooled.skipped[0].reason, /cooldown/);

        // After cooldown expires, both discoverReviews and prepareReview + publishReview proceed.
        const readyMs = Date.parse('2026-09-13T10:21:00Z');
        const discReady = await dh.discover({ REVIEW_COOLDOWN_MINUTES: '30' }, { nowMs: readyMs });
        assert.deepEqual(discReady.prs, [h.state.pull.number]);

        const revised = await h.prepare({ nowMs: readyMs });
        assert.equal(revised.mode, 'follow_up_context');
        assert.equal(revised.previous_review.id, 1);
        assert.equal(h.state.outputs.should_review, 'true');
        await h.publish(result());
        assert.equal(h.state.outputs.published, 'true');
        assert.match(h.state.posts[0].body, /follow-up after context changes/);

        // Identical-diff rebase combined with a description edit also proceeds when awaiting context.
        h.state.pull.head.sha = 'c'.repeat(40);
        const rebased = await h.prepare({ nowMs: withinCooldownMs });
        assert.equal(rebased.mode, 'follow_up_commits');
        assert.equal(h.state.outputs.should_review, 'true');

        // Legacy review without embedded ctx metadata stays skipped on the same commit.
        h.state.pull.head.sha = HEAD;
        h.state.reviews = [review({
            id: 2,
            commit_id: HEAD,
            submitted_at: '2026-09-13T09:00:00Z',
            body: labelName === 'needs_evidence'
                ? '**📷 Needs a device run or a screenshot**\n\n**Requirement — Pass**\n\n**Approach — Needs evidence**\n\n*vphone Bot*'
                : '**❓ Needs clarification**\n\n**Requirement — Needs clarification**\n\n**Approach — Not reviewed**\n\n*vphone Bot*',
        })];
        const legacySkip = await h.prepare({ nowMs: readyMs });
        assert.equal(legacySkip.skipped, true);
        assert.match(legacySkip.reason, /no new commits/);
    });
}

test('fingerprint includes title, body, head and target, excluding base-tip movement and policy edits', () => {
    const value = { head_sha: HEAD, base_sha: BASE, base_ref: 'main', title: 'Title', body: '' };
    const original = inputId(value);
    for (const key of ['head_sha', 'base_ref', 'title', 'body']) {
        assert.notEqual(inputId({ ...value, [key]: `${value[key]}changed` }), original);
    }
    assert.equal(inputId({ ...value, base_sha: 'c'.repeat(40) }), original);
});

test('requires a submitted review from an allowed bot and an exact generated footer', () => {
    const snapshot = { pull: { head_sha: HEAD }, input_id: 'f'.repeat(64) };
    const body = `Reviewed\n\n${marker(snapshot.input_id)}\n*vphone Bot*`;
    const valid = review({ body });
    const candidates = [
        valid,
        review({ id: 2, body, user: { type: 'User', login: 'github-actions[bot]' } }),
        review({ id: 3, body, user: { type: 'Bot', login: 'untrusted[bot]' } }),
        review({ id: 4, body, state: 'PENDING' }),
    ];
    assert.deepEqual(botReviews(candidates).map(item => item.id), [1]);
    assert.equal(hasReview(botReviews(candidates), snapshot), true);
    assert.equal(hasReview([review({ body: `${body}\nAn embedded quote, not the review footer.` })], snapshot), false);
    assert.equal(hasReview([review({ body, commit_id: BASE })], snapshot), false);
    assert.equal(botReviews([candidates[2]], 'github-actions[bot], untrusted[bot]').length, 1);
});

for (const field of ['head', 'target']) {
    test(`does not publish when ${field} changes during analysis`, async t => {
        const h = harness(t);
        await h.prepare();
        if (field === 'head') h.state.pull.head.sha = 'c'.repeat(40);
        if (field === 'target') h.state.pull.base.ref = 'release';
        assert.equal((await h.publish(result())).skipped, true);
        assert.equal(h.state.posts.length, 0);
        assert.equal(h.state.outputs.published, 'false');
    });
}

for (const field of ['body', 'title']) {
    test(`still publishes when only ${field} changes during analysis`, async t => {
        const h = harness(t);
        await h.prepare();
        h.state.pull[field] += ' edited mid-review';
        await h.publish(result());
        assert.equal(h.state.posts.length, 1);
        assert.equal(h.state.outputs.published, 'true');
    });
}

test('checks freshness again immediately before the write', async t => {
    const h = harness(t);
    await h.prepare();
    h.state.onGet = () => {
        if (h.state.getCalls === 3) h.state.pull.head.sha = 'c'.repeat(40);
    };
    assert.equal((await h.publish(result())).skipped, true);
    assert.equal(h.state.posts.length, 0);
});

test('publication rechecks duplicates after the model finishes, including same-head reviews with edited body', async t => {
    const h = harness(t);
    const snapshot = await h.prepare();
    h.state.reviews = [review({ body: renderReview(result(), snapshot).body })];
    assert.equal((await h.publish(result())).skipped, true);
    assert.equal(h.state.posts.length, 0);

    // Even if another run reviewed the same commit with a different PR body after prepare, do not double-post.
    const otherSnapshot = {
        ...snapshot,
        pull: { ...snapshot.pull, body: `${snapshot.pull.body}\nextra` },
    };
    otherSnapshot.input_id = inputId(otherSnapshot.pull);
    h.state.reviews = [review({ id: 2, body: renderReview(result('pass', 'needs_evidence'), otherSnapshot).body })];
    assert.equal(hasSameHeadReview(h.state.reviews, snapshot), true);
    assert.equal((await h.publish(result())).skipped, true);
    assert.equal(h.state.posts.length, 0);

    // Force-push revert A -> B -> A with UNCHANGED title/body must be discovered, prepared,
    // and published because the old review of A predates snapshot.previous_review (B).
    const commitA = HEAD;
    const commitB = 'd'.repeat(40);
    const unchangedBody = h.state.pull.body;
    const snapA = {
        mode: 'initial',
        pull: { head_sha: commitA, base_ref: 'main', title: h.state.pull.title, body: unchangedBody },
        input_id: inputId({ head_sha: commitA, base_ref: 'main', title: h.state.pull.title, body: unchangedBody }),
    };
    const snapB = {
        mode: 'follow_up_commits',
        pull: { head_sha: commitB, base_ref: 'main', title: h.state.pull.title, body: unchangedBody },
        input_id: inputId({ head_sha: commitB, base_ref: 'main', title: h.state.pull.title, body: unchangedBody }),
    };
    h.state.reviews = [
        review({
            id: 2,
            commit_id: commitB,
            submitted_at: '2026-09-13T02:00:00Z',
            body: renderReview(result('pass', 'needs_evidence'), snapB, { diffId: '0000000000000000' }).body,
        }),
        review({
            id: 1,
            commit_id: commitA,
            submitted_at: '2026-09-13T01:00:00Z',
            body: renderReview(result('pass', 'needs_evidence'), snapA, { diffId: diffDigest(DIFF) }).body,
        }),
    ];
    h.state.pull.head.sha = commitA;
    h.state.pull.body = unchangedBody;

    const dhRevert = discoverHarness([h.state.pull], { [h.state.pull.number]: h.state.reviews });
    assert.deepEqual((await dhRevert.discover()).prs, [h.state.pull.number]);

    const reverted = await h.prepare();
    assert.equal(reverted.mode, 'follow_up_commits');
    assert.equal(reverted.previous_review.id, 2);
    await h.publish(result());
    assert.equal(h.state.posts.length, 1);
    assert.equal(h.state.outputs.published, 'true');

    // A competing concurrent review arriving after prepare during A -> B -> A still blocks duplicate publication.
    const reverted2 = await h.prepare();
    h.state.reviews = [
        review({
            id: 3,
            commit_id: commitA,
            submitted_at: '2026-09-13T03:00:00Z',
            body: renderReview(result(), reverted2, { diffId: diffDigest(DIFF) }).body,
        }),
        ...h.state.reviews,
    ];
    assert.equal((await h.publish(result())).skipped, true);
    assert.equal(h.state.posts.length, 1);
});

for (const change of [
    value => { value.state = 'closed'; },
    value => { value.draft = true; },
    value => { value.labels = [{ name: 'bot-skip' }]; },
]) {
    test('honors current PR eligibility during preparation and publication', async t => {
        const h = harness(t);
        await h.prepare();
        change(h.state.pull);
        assert.equal((await h.publish(result())).skipped, true);
        assert.equal((await h.prepare()).skipped, true);
        assert.equal(h.state.posts.length, 0);
    });
}

for (const [name, makeInvalid] of [
    ['non-JSON output', () => '```json\n{}\n```'],
    ['missing fields', () => '{}'],
    ['continuing after rejected requirement', () => {
        const value = result(); value.requirement = assessment('needs_changes'); return value;
    }],
    ['continuing after rejected approach', () => {
        const value = result(); value.approach = assessment('needs_changes'); return value;
    }],
    ['skipping code after both stages pass', () => {
        const value = result(); value.code.status = 'not_reviewed'; return value;
    }],
    ['findings in skipped code stage', () => {
        const value = result('needs_changes'); value.code.findings = [finding()]; return value;
    }],
    ['advice in skipped approach', () => {
        const value = result('needs_changes'); value.approach.suggestions = ['Unreviewed design advice']; return value;
    }],
    ['clarification without questions', () => {
        const value = result('needs_clarification'); value.questions = []; return value;
    }],
    ['rejection without evidence', () => {
        const value = result('needs_changes'); value.requirement.evidence = []; return value;
    }],
    ['too many questions', () => {
        const value = result('needs_clarification'); value.questions = Array(5).fill('Question?'); return value;
    }],
    ['finding outside the diff', () => {
        const value = result(); value.code.findings = [finding({ line: 1 })]; return value;
    }],
]) {
    test(`rejects ${name} without posting`, async t => {
        const h = harness(t);
        await h.prepare();
        await assert.rejects(h.publish(makeInvalid()));
        assert.equal(h.state.posts.length, 0);
        assert.equal(h.state.outputs.published, 'false');
    });
}

test('an API failure propagates without retrying the atomic write', async t => {
    const h = harness(t);
    await h.prepare();
    h.state.publishError = new Error('GitHub permission denied');
    await assert.rejects(h.publish(result()), /GitHub permission denied/);
    assert.equal(h.state.posts.length, 1);
    assert.equal(h.state.outputs.published, 'false');
});

test('rejects a modified review snapshot', async t => {
    const h = harness(t);
    const snapshot = await h.prepare();
    snapshot.pull.title = 'Changed without updating the fingerprint';
    fs.writeFileSync(h.env.REVIEW_CONTEXT_PATH, JSON.stringify(snapshot));
    await assert.rejects(h.publish(result()), /Invalid or modified review context/);
    assert.equal(h.state.posts.length, 0);
});

test('prompt JSON examples satisfy the publisher contract', () => {
    const prompt = fs.readFileSync(path.resolve(__dirname, '../prompts/auto-code-review.md'), 'utf8');
    const examples = [...prompt.matchAll(/```json\n([\s\S]*?)\n```/g)].map(match => JSON.parse(match[1]));
    assert.equal(examples.length, 2);
    validateResult(JSON.stringify(examples[0]));
    examples[0].code.findings = [examples[1]];
    validateResult(JSON.stringify(examples[0]));
});

test('reads the fixed head against its merge base, including spaces, Unicode, renames and deletions', t => {
    const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'vphone-review-diff-test-'));
    t.after(() => fs.rmSync(temporary, { recursive: true, force: true }));
    const git = (...args) => execFileSync('git', args, { cwd: temporary, encoding: 'utf8' });
    const commit = () => git('-c', 'user.name=Review test', '-c', 'user.email=review@example.invalid',
        '-c', 'commit.gpgSign=false', '-c', 'core.hooksPath=/dev/null', 'commit', '--quiet', '-m', 'Fixture');
    git('init', '--quiet');
    for (const name of ['space name.ts', '中文.ts', 'old.ts', 'deleted.ts']) {
        fs.writeFileSync(path.join(temporary, name), `file: ${name}\ntwo\nthree\nfour\nfive\n`);
    }
    git('add', '.');
    commit();
    const base = git('rev-parse', 'HEAD').trim();
    fs.renameSync(path.join(temporary, 'old.ts'), path.join(temporary, 'new.ts'));
    fs.unlinkSync(path.join(temporary, 'deleted.ts'));
    for (const name of ['space name.ts', '中文.ts', 'new.ts']) {
        // Diff-like source content must not be mistaken for a file header.
        fs.writeFileSync(path.join(temporary, name), `file: ${name === 'new.ts' ? 'old.ts' : name}\n++ source text\nthree\nfour\nfive\n`);
    }
    git('add', '.');
    commit();
    const head = git('rev-parse', 'HEAD').trim();
    git('checkout', '--quiet', '--detach', base);
    fs.writeFileSync(path.join(temporary, 'base-only.ts'), 'A change on the target branch only.\n');
    git('add', '.');
    commit();
    const diff = readDiff({ pull: { base_sha: git('rev-parse', 'HEAD').trim(), head_sha: head } }, temporary);
    const files = changedLines(diff);
    for (const name of ['space name.ts', '中文.ts', 'new.ts']) {
        assert.deepEqual(files.get(name), { LEFT: [[2, 2]], RIGHT: [[2, 2]] }, name);
    }
    assert.deepEqual(files.get('deleted.ts'), { LEFT: [[1, 5]], RIGHT: [] });
    assert.equal(files.has('base-only.ts'), false);
});

const label = key => VERDICT_LABELS[key].name;

test('verdict passes with Minor/Nit findings and blocks on Blocker/Major or a non-passing stage', () => {
    const withFindings = (...severities) => {
        const value = result();
        value.code.findings = severities.map(severity => finding({ severity }));
        return value;
    };
    assert.equal(verdict(result()), 'pass');
    assert.equal(verdict(withFindings('Minor', 'Nit')), 'pass');
    assert.equal(verdict(withFindings('Nit', 'Major')), 'needs_changes');
    assert.equal(verdict(withFindings('Blocker')), 'needs_changes');
    assert.equal(verdict(result('needs_changes')), 'needs_changes');
    assert.equal(verdict(result('needs_clarification')), 'needs_clarification');
    assert.equal(verdict(result('pass', 'needs_changes')), 'needs_changes');
    assert.equal(verdict(result('pass', 'needs_clarification')), 'needs_clarification');
    assert.equal(verdict(result('pass', 'needs_evidence')), 'needs_evidence');
    const evidenceWithMajor = result('pass', 'needs_evidence');
    evidenceWithMajor.code.findings = [finding({ severity: 'Major' })];
    assert.equal(verdict(evidenceWithMajor), 'needs_changes');
});

test('missing evidence is the approach\'s alone, keeps the code reviewed and names what to show', () => {
    const value = result('pass', 'needs_evidence');
    assert.doesNotThrow(() => validateResult(JSON.stringify(value)));
    assert.throws(() => validateResult(JSON.stringify({ ...value, questions: [] })), /concrete request/);
    const skipped = { ...value, code: { status: 'not_reviewed', summary: 'Skipped.', findings: [] } };
    assert.throws(() => validateResult(JSON.stringify(skipped)), /approach is sound/);
    const requirement = result();
    requirement.requirement.status = 'needs_evidence';
    assert.throws(() => validateResult(JSON.stringify(requirement)), /requirement.status is invalid/);
});

test('leads the review with the verdict and finding counts', async t => {
    const h = harness(t);
    const snapshot = await h.prepare();
    const value = result();
    value.code.findings = [finding(), finding({ severity: 'Nit' }), finding()];
    assert.ok(renderReview(value, snapshot).body.startsWith('**✅ All stages passed** (2 Minor, 1 Nit)\n\nReview mode: initial'));
    assert.ok(renderReview(result(), snapshot).body.startsWith('**✅ All stages passed**\n\n'));
    value.code.findings.push(finding({ severity: 'Major' }));
    value.language = 'zh';
    assert.ok(renderReview(value, snapshot).body.startsWith('**⚠️ 需要调整**（1 Major，2 Minor，1 Nit）\n\n评审模式'));
    assert.ok(renderReview(result('needs_clarification'), snapshot).body.startsWith('**❓ Needs clarification**\n\n'));
    const evidence = renderReview(result('pass', 'needs_evidence'), snapshot).body;
    assert.ok(evidence.startsWith('**📷 Needs a device run or a screenshot**\n\n'));
    assert.ok(evidence.includes('**Approach — Needs evidence**'));
});

for (const [severity, key] of [[null, 'needs_clarification'], ['Minor', 'needs_clarification'], ['Major', 'needs_changes']]) {
    test(`reviews code beside an open approach question (${severity || 'no finding'} -> ${key})`, async t => {
        const h = harness(t);
        await h.prepare();
        const value = result('pass', 'needs_clarification');
        value.code = {
            status: 'reviewed',
            summary: 'Reviewed the complete PR diff.',
            findings: severity ? [finding({ severity })] : [],
        };
        await h.publish(value);
        assert.equal(h.state.outputs.verdict, key);
    });
}

test('rejects code reviewed after a skipped approach', () => {
    const value = result('needs_clarification');
    value.code.status = 'reviewed';
    assert.throws(() => validateResult(JSON.stringify(value)), /rejected or skipped stage/);
});

test('publishes a request for a screenshot that cites no evidence of its own', async t => {
    const h = harness(t);
    await h.prepare();
    const value = result('pass', 'needs_evidence');
    value.approach.evidence = [];
    value.questions = ['Please add a screenshot of the new Settings row on a device.'];
    await h.publish(value);
    assert.equal(h.state.outputs.published, 'true');
    assert.equal(h.state.outputs.verdict, 'needs_evidence');
});

for (const [requirement, approach, severity, key] of [
    ['pass', 'pass', 'Minor', 'pass'],
    ['pass', 'pass', 'Major', 'needs_changes'],
    ['needs_changes', 'not_reviewed', null, 'needs_changes'],
    ['pass', 'needs_clarification', null, 'needs_clarification'],
    ['pass', 'needs_evidence', 'Minor', 'needs_evidence'],
]) {
    test(`labels a published ${key} review (${requirement}/${approach}${severity ? `/${severity}` : ''})`, async t => {
        const h = harness(t);
        await h.prepare();
        const value = result(requirement, approach);
        if (severity) value.code.findings = [finding({ severity })];
        await h.publish(value);
        assert.equal(h.state.outputs.verdict, key);
        assert.deepEqual(h.labels(), [label(key)]);
        assert.deepEqual(h.state.createdLabels.map(created => created.name), [label(key)]);
        assert.deepEqual(h.state.warnings, []);
    });
}

test('a new review clears only the previous verdict label, then sets the new one', async t => {
    const h = harness(t);
    h.state.pull.labels = [{ name: label('pass') }, { name: 'cold-review-clean' }, { name: label('error') }];
    h.state.existingLabels = new Set(Object.values(VERDICT_LABELS).map(item => item.name));
    h.env.RETRY_ERROR = 'true';
    await h.prepare();
    assert.deepEqual(h.labels(), ['cold-review-clean']);
    const value = result();
    value.code.findings = [finding({ severity: 'Blocker' })];
    await h.publish(value);
    assert.deepEqual(h.labels(), ['cold-review-clean', label('needs_changes')]);
    assert.deepEqual(h.state.createdLabels, []);
});

test('already reviewed inputs keep their verdict label', async t => {
    const h = harness(t);
    const snapshot = await h.prepare();
    h.state.reviews = [review({ body: renderReview(result(), snapshot).body })];
    h.state.pull.labels = [{ name: label('pass') }];
    assert.equal((await h.prepare()).skipped, true);
    assert.deepEqual(h.labels(), [label('pass')]);
});

test('invalid output and stale inputs leave no verdict label', async t => {
    const h = harness(t);
    h.state.pull.labels = [{ name: label('pass') }];
    await h.prepare();
    await assert.rejects(h.publish('{}'));
    h.state.pull.head.sha = 'c'.repeat(40);
    assert.equal((await h.publish(result())).skipped, true);
    assert.deepEqual(h.labels(), []);
});

test('a label API failure warns without failing the published review', async t => {
    const h = harness(t);
    await h.prepare();
    h.state.labelError = Object.assign(new Error('Resource not accessible by integration'), { status: 403 });
    await h.publish(result());
    assert.equal(h.state.outputs.published, 'true');
    assert.equal(h.state.posts.length, 1);
    assert.match(h.state.warnings[0], /Resource not accessible/);
});

test('a failed review is labeled even if only description changed, but skipped when head or target changed', async t => {
    const h = harness(t);
    h.state.pull.labels = [{ name: label('pass') }];
    await h.prepare();
    h.state.pull.body += ' minor edit';
    assert.deepEqual(await h.markError(), { labeled: label('error') });
    assert.deepEqual(h.labels(), [label('error')]);

    h.state.pull.labels = [];
    h.state.pull.head.sha = 'c'.repeat(40);
    assert.equal((await h.markError()).skipped, true);
    assert.deepEqual(h.labels(), []);
});

test('an error label set after discovery stops a sweep, not a run by hand for the pull request', async t => {
    const h = harness(t);
    h.state.pull.labels = [{ name: label('error') }];
    const skipped = await h.prepare();
    assert.equal(skipped.skipped, true);
    assert.match(skipped.reason, /auto-code-review:error/);
    assert.equal(h.state.outputs.should_review, 'false');
    assert.deepEqual(h.labels(), [label('error')]);

    h.env.RETRY_ERROR = 'true';
    await h.prepare();
    assert.equal(h.state.outputs.should_review, 'true');
    assert.deepEqual(h.labels(), []);
});

function discoverHarness(pulls, reviewsByPr = {}, diffsByPr = {}, extra = {}) {
    const state = {
        outputs: {}, infos: [], getCalls: [], diffCalls: [], reviewCalls: [], listCalls: 0, listParams: [],
    };
    const env = { GITHUB_WORKSPACE: path.resolve(__dirname, '../..'), REVIEW_COOLDOWN_MINUTES: '0' };
    const context = {
        repo: { owner: 'Lakr233', repo: 'vphone-cli' },
        payload: {},
        ...extra.context,
    };
    const core = {
        info: message => { state.infos.push(message); },
        setOutput: (key, value) => { state.outputs[key] = value; },
    };
    const github = {
        rest: {
            actions: extra.actions,
            pulls: {
                list: () => {},
                listReviews: () => {},
                get: async ({ pull_number, mediaType }) => {
                    if (mediaType?.format === 'diff') {
                        state.diffCalls.push(pull_number);
                        if (diffsByPr[pull_number] instanceof Error) throw diffsByPr[pull_number];
                        return { data: diffsByPr[pull_number] ?? DIFF };
                    }
                    state.getCalls.push(pull_number);
                    const found = pulls.find(item => item.number === pull_number);
                    if (!found) throw Object.assign(new Error('Not Found'), { status: 404 });
                    return { data: structuredClone(found) };
                },
            },
        },
        paginate: async (method, params) => {
            if (method === github.rest.pulls.list) {
                state.listCalls++;
                state.listParams.push(params);
                assert.equal(params.state, 'open');
                if (params.head) {
                    const [owner, ref] = params.head.split(':');
                    return structuredClone(pulls.filter(item =>
                        item.head?.repo?.full_name?.startsWith(`${owner}/`) && item.head?.ref === ref,
                    ));
                }
                assert.equal(params.sort, 'updated');
                assert.equal(params.direction, 'desc');
                return structuredClone(pulls);
            }
            if (method === github.rest.pulls.listReviews) {
                state.reviewCalls.push(params.pull_number);
                return structuredClone(reviewsByPr[params.pull_number] || []);
            }
            throw new Error('Unexpected paginate method');
        },
    };
    return {
        state, env,
        discover: (extraEnv, options = {}) => discoverReviews({
            github, context, core, env: { ...env, ...extraEnv }, ...options,
        }),
    };
}

test('discoverReviews sweeps eligible PRs, skips ineligible/error/reviewed ones, and enforces cap', async t => {
    const hPrepare = harness(t);
    const reviewedPull = { ...pull(), number: 100 };
    hPrepare.state.pull = structuredClone(reviewedPull);
    const snapshot = await hPrepare.prepare();
    const reviewedBody = renderReview(result(), snapshot).body;

    const pulls = [
        { ...pull(), number: 101, draft: true },
        { ...pull(), number: 102, user: { login: 'dependabot[bot]', type: 'Bot' } },
        { ...pull(), number: 103, user: { login: 'custom-ci[bot]' } },
        { ...pull(), number: 104, labels: [{ name: 'bot-skip' }] },
        { ...pull(), number: 105, labels: [{ name: label('error') }] },
        reviewedPull,
        { ...pull(), number: 106 },
        { ...pull(), number: 107 },
        { ...pull(), number: 108 },
    ];
    const h = discoverHarness(pulls, { 100: [review({ body: reviewedBody })] });
    const found = await h.discover({ MAX_REVIEWS_PER_SWEEP: '2' });

    assert.deepEqual(found.prs, [106, 107]);
    assert.equal(h.state.outputs.prs, '[106,107]');
    // Ineligible PRs and PRs beyond the cap must not query listReviews.
    assert.deepEqual(h.state.reviewCalls, [100, 106, 107]);
});

test('discoverReviews outputs an empty array when no open PRs need review', async t => {
    const h = discoverHarness([{ ...pull(), number: 201, labels: [{ name: label('error') }] }]);
    const found = await h.discover();
    assert.deepEqual(found.prs, []);
    assert.equal(h.state.outputs.prs, '[]');
    assert.deepEqual(h.state.reviewCalls, []);
});

test('discoverReviews manual PR_NUMBER retries auto-code-review:error and rejects invalid input', async () => {
    const pulls = [
        { ...pull(), number: 301, labels: [{ name: label('error') }] },
        { ...pull(), number: 302, labels: [{ name: 'bot-skip' }] },
    ];
    const h = discoverHarness(pulls);
    const retry = await h.discover({ PR_NUMBER: '301' });
    assert.deepEqual(retry.prs, [301]);
    assert.equal(h.state.outputs.prs, '[301]');
    assert.equal(h.state.listCalls, 0);
    assert.deepEqual(h.state.getCalls, [301]);

    const skipped = await h.discover({ PR_NUMBER: '302' });
    assert.deepEqual(skipped.prs, []);
    assert.equal(h.state.outputs.prs, '[]');

    await assert.rejects(h.discover({ PR_NUMBER: 'abc' }), /Invalid PR number/);
    await assert.rejects(h.discover({ PR_NUMBER: '0' }), /Invalid PR number/);
});

test('prepare, publish, and markError resolve PR number from env.PR_NUMBER without pull_request payload', async t => {
    const h = harness(t);
    h.env.PR_NUMBER = '1842';
    const noPayloadContext = { repo: { owner: 'Lakr233', repo: 'vphone-cli' }, payload: {} };
    const github = {
        rest: {
            issues: {
                removeLabel: async () => {},
                createLabel: async () => {},
                addLabels: async ({ labels }) => {
                    for (const name of labels) h.state.pull.labels.push({ name });
                },
            },
            pulls: {
                get: async ({ pull_number }) => {
                    assert.equal(pull_number, 1842);
                    return { data: structuredClone(h.state.pull) };
                },
                listReviews: () => {},
                createReview: async payload => {
                    h.state.posts.push(payload);
                    return { data: { html_url: 'https://github.com/Lakr233/vphone-cli/pull/1842#pullrequestreview-1' } };
                },
            },
        },
        paginate: async () => [],
    };
    const core = {
        info: () => {},
        warning: () => {},
        setOutput: (key, value) => { h.state.outputs[key] = value; },
        summary: { addRaw: () => ({ write: async () => {} }) },
    };

    await prepareReview({ github, context: noPayloadContext, core, env: h.env });
    h.env.REVIEW_CONTEXT_PATH = h.state.outputs.context_path;
    assert.equal(h.state.outputs.should_review, 'true');

    h.env.REVIEW_RESULT = JSON.stringify(result());
    await publishReview({ github, context: noPayloadContext, core, env: h.env, getDiff: () => DIFF });
    assert.equal(h.state.outputs.published, 'true');

    h.state.pull.labels = [];
    assert.deepEqual(
        await markReviewError({ github, context: noPayloadContext, core, env: h.env }),
        { labeled: label('error') },
    );
});

test('prepareReview and publishReview skip bot-authored PRs', async t => {
    const h = harness(t);
    await h.prepare();
    h.state.pull.user = { login: 'dependabot[bot]', type: 'Bot' };
    assert.equal((await h.publish(result())).skipped, true);
    assert.equal((await h.prepare()).skipped, true);
    assert.equal(h.state.posts.length, 0);
});

test('legacy review without verdict is context, not a duplicate', async t => {
    const h = harness(t);
    h.state.reviews = [review()];
    const snapshot = await h.prepare();
    assert.equal(snapshot.mode, 'follow_up_context');
    assert.equal(snapshot.previous_review.body, h.state.reviews[0].body);
    assert.equal(h.state.outputs.should_review, 'true');
    h.state.pull.head.sha = 'c'.repeat(40);
    assert.equal((await h.prepare()).mode, 'follow_up_commits');
});

test('diffDigest ignores index blob SHAs and hunk line shifts, distinguishes section/content changes, and disables dedup for binary diffs', () => {
    const baseDiff = `diff --git a/app/AndroidManifest.xml b/app/AndroidManifest.xml
index 1111111..2222222 100644
--- a/app/AndroidManifest.xml
+++ b/app/AndroidManifest.xml
@@ -126,5 +126,6 @@ function intentSend() {
                 <data android:mimeType="application/octet-stream" />
                 <data android:mimeType="application/zip" />
+                <data android:mimeType="application/x-ipa" />
                 <data android:mimeType="*/*" />
             </intent-filter>
`;
    const amendedDiff = baseDiff.replace('index 1111111..2222222', 'index 9999999..aaaaaaa');
    // Rebase/Update-branch shifting hunk line numbers inside the same function/context.
    const shiftedLineNumbers = baseDiff.replace('@@ -126,5 +126,6 @@', '@@ -138,5 +138,6 @@');
    // Moving the edit to a different enclosing section header changes the digest.
    const movedToAnotherFunction = baseDiff.replace('function intentSend()', 'function intentView()');
    const modified = baseDiff.replace('application/x-ipa', 'application/x-ios');
    const binaryDiff = `diff --git a/app/res/icon.png b/app/res/icon.png
index 1111111..2222222 100644
Binary files a/app/res/icon.png and b/app/res/icon.png differ
`;
    assert.equal(diffDigest(baseDiff), diffDigest(amendedDiff));
    assert.equal(diffDigest(baseDiff), diffDigest(shiftedLineNumbers));
    assert.notEqual(diffDigest(baseDiff), diffDigest(movedToAnotherFunction));
    assert.notEqual(diffDigest(baseDiff), diffDigest(modified));
    assert.equal(diffDigest(binaryDiff), null);
});

test('readContextDiff returns unified=3 context lines invariant across unrelated rebases and line shifts, sensitive to context edits', t => {
    const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'vphone-review-ctx-diff-'));
    t.after(() => fs.rmSync(temporary, { recursive: true, force: true }));
    const git = (...args) => execFileSync('git', args, { cwd: temporary, encoding: 'utf8' });
    const commit = msg => git('-c', 'user.name=Review test', '-c', 'user.email=review@example.invalid',
        '-c', 'commit.gpgSign=false', '-c', 'core.hooksPath=/dev/null', 'commit', '--quiet', '-m', msg);
    git('init', '--quiet');
    const lines = Array.from({ length: 20 }, (_, i) => `line ${i + 1}`);
    fs.writeFileSync(path.join(temporary, 'file.txt'), `${lines.join('\n')}\n`);
    git('add', '.');
    commit('base');
    const base = git('rev-parse', 'HEAD').trim();

    const edited = [...lines];
    edited[14] = 'line 15 changed';
    fs.writeFileSync(path.join(temporary, 'file.txt'), `${edited.join('\n')}\n`);
    git('add', '.');
    commit('pr');
    const head1 = git('rev-parse', 'HEAD').trim();
    const diff1 = readContextDiff({ pull: { base_sha: base, head_sha: head1 } }, temporary);
    assert.match(diff1, /\n line 14\n-line 15\n\+line 15 changed\n line 16\n/);

    // Rebase onto a base commit that only touches an unrelated file -> same diffDigest.
    git('checkout', '--quiet', '--detach', base);
    fs.writeFileSync(path.join(temporary, 'other.txt'), 'unrelated base change\n');
    git('add', '.');
    commit('unrelated base move');
    const baseUnrelated = git('rev-parse', 'HEAD').trim();

    fs.writeFileSync(path.join(temporary, 'file.txt'), `${edited.join('\n')}\n`);
    git('add', '.');
    commit('pr rebased');
    const head2 = git('rev-parse', 'HEAD').trim();
    const diff2 = readContextDiff({ pull: { base_sha: baseUnrelated, head_sha: head2 } }, temporary);
    assert.equal(diffDigest(diff1), diffDigest(diff2));

    // Base inserts lines far above the PR hunk -> line numbers shift, surrounding context unchanged -> same diffDigest.
    git('checkout', '--quiet', '--detach', base);
    const shifted = ['top 1', 'top 2', 'top 3', ...lines];
    fs.writeFileSync(path.join(temporary, 'file.txt'), `${shifted.join('\n')}\n`);
    git('add', '.');
    commit('base shifted file');
    const baseShifted = git('rev-parse', 'HEAD').trim();

    const rebasedShifted = [...shifted];
    rebasedShifted[17] = 'line 15 changed';
    fs.writeFileSync(path.join(temporary, 'file.txt'), `${rebasedShifted.join('\n')}\n`);
    git('add', '.');
    commit('pr shifted');
    const head3 = git('rev-parse', 'HEAD').trim();
    const diff3 = readContextDiff({ pull: { base_sha: baseShifted, head_sha: head3 } }, temporary);
    assert.equal(diffDigest(diff1), diffDigest(diff3));

    // Base changes an adjacent context line right beside the PR hunk -> diffDigest changes so it is re-reviewed.
    git('checkout', '--quiet', '--detach', base);
    const adjacent = [...lines];
    adjacent[13] = 'line 14 changed upstream';
    fs.writeFileSync(path.join(temporary, 'file.txt'), `${adjacent.join('\n')}\n`);
    git('add', '.');
    commit('base adjacent context change');
    const baseAdjacent = git('rev-parse', 'HEAD').trim();

    const rebasedAdjacent = [...adjacent];
    rebasedAdjacent[14] = 'line 15 changed';
    fs.writeFileSync(path.join(temporary, 'file.txt'), `${rebasedAdjacent.join('\n')}\n`);
    git('add', '.');
    commit('pr adjacent');
    const head4 = git('rev-parse', 'HEAD').trim();
    const diff4 = readContextDiff({ pull: { base_sha: baseAdjacent, head_sha: head4 } }, temporary);
    assert.notEqual(diffDigest(diff1), diffDigest(diff4));
});

test('parseReviewMeta reads embedded metadata and falls back to legacy EN/ZH markdown', async t => {
    const h = harness(t);
    const snapshot = await h.prepare();
    const rendered = renderReview(result('pass', 'needs_evidence'), snapshot, { diffId: 'deadbeef01234567' });
    const meta = parseReviewMeta({ body: rendered.body });
    assert.equal(meta.verdict, 'needs_evidence');
    assert.equal(meta.req, 'pass');
    assert.equal(meta.app, 'needs_evidence');
    assert.equal(meta.base_ref, 'main');
    assert.equal(meta.ctx, contextId(snapshot.pull));
    assert.equal(meta.diff, 'deadbeef01234567');

    const legacyEn = parseReviewMeta({
        body: '**⚠️ Needs changes** (1 Major)\n\n**Requirement — Pass**\n\n**Approach — Needs changes**\n\n*vphone Bot*',
    });
    assert.deepEqual(legacyEn, {
        verdict: 'needs_changes', req: 'pass', app: 'needs_changes', base_ref: null, ctx: null, diff: null,
    });

    const legacyZh = parseReviewMeta({
        body: '**✅ 全部通过**\n\n**需求合理性 — 通过**\n\n**实现方向 — 通过**\n\n*vphone Bot*',
    });
    assert.deepEqual(legacyZh, {
        verdict: 'pass', req: 'pass', app: 'pass', base_ref: null, ctx: null, diff: null,
    });
});

test('already-passed PR skips description edits, legacy same-head, and identical-diff rebases, but reviews moved edits, real changes or retargets', async t => {
    const h = harness(t);
    const contextualDiff = `diff --git a/web/src/lib/sessionListSearch.ts b/web/src/lib/sessionListSearch.ts
index 1111111..2222222 100644
--- a/web/src/lib/sessionListSearch.ts
+++ b/web/src/lib/sessionListSearch.ts
@@ -243,3 +244,3 @@ function rankA() {
 context();
-        sessions: group.sessions,
+        sessions: sortSessionsBySearchRelevance(group.sessions, index),
 after();
`;
    const initial = await h.prepare();
    const passBody = renderReview(result(), initial, { diffId: diffDigest(contextualDiff) }).body;
    h.state.reviews = [review({ body: passBody, commit_id: HEAD })];
    h.state.pull.labels = [{ name: label('pass') }];

    // Editing title/body on an already-passed PR skips without clearing auto-code-review:pass.
    h.state.pull.body += '\nUpdated checklist.';
    const descSkip = await h.prepare();
    assert.equal(descSkip.skipped, true);
    assert.match(descSkip.reason, /already passed/);
    assert.deepEqual(h.labels(), [label('pass')]);

    // Legacy pass review (no metadata tag) on the same head also skips.
    h.state.reviews = [review({
        body: '**✅ All stages passed**\n\n**Requirement — Pass**\n\n**Approach — Pass**\n\n*vphone Bot*',
        commit_id: HEAD,
    })];
    assert.equal((await h.prepare()).skipped, true);

    // Pure rebase on unrelated base changes (new head SHA, same hunk positions) skips.
    h.state.reviews = [review({ body: passBody, commit_id: HEAD })];
    h.state.pull.head.sha = 'c'.repeat(40);
    h.state.pullDiff = contextualDiff
        .replace('index 1111111..2222222', 'index 1234567..89abcde');
    const rebaseSkip = await h.prepare();
    assert.equal(rebaseSkip.skipped, true);
    assert.match(rebaseSkip.reason, /identical diff/);

    const dh = discoverHarness([h.state.pull], { [h.state.pull.number]: h.state.reviews }, { [h.state.pull.number]: h.state.pullDiff });
    const disc = await dh.discover();
    assert.deepEqual(disc.prs, []);
    assert.match(disc.skipped[0].reason, /identical diff/);

    // Rebase shifting hunk line offsets in the same function still skips.
    h.state.pullDiff = contextualDiff.replace('@@ -243,3 +244,3 @@', '@@ -300,3 +301,3 @@');
    const shiftedSkip = await h.prepare();
    assert.equal(shiftedSkip.skipped, true);
    assert.match(shiftedSkip.reason, /identical diff/);

    // Moving the edit to a different function triggers review.
    h.state.pullDiff = contextualDiff.replace('function rankA()', 'function rankB()');
    const moved = await h.prepare();
    assert.equal(moved.mode, 'follow_up_commits');
    assert.equal(h.state.outputs.should_review, 'true');

    // Real code change on the new head triggers a follow-up review.
    h.state.pullDiff = contextualDiff.replace('sortSessionsBySearchRelevance', 'rankSessions');
    const changed = await h.prepare();
    assert.equal(changed.mode, 'follow_up_commits');
    assert.equal(h.state.outputs.should_review, 'true');

    // Retargeting base_ref on the same head also triggers a review.
    h.state.pull.head.sha = HEAD;
    h.state.pull.base.ref = 'release';
    const retargeted = await h.prepare();
    assert.equal(retargeted.mode, 'follow_up_context');
});

test('non-passing PR skips unchanged diff even after description edit, but reviews real changes, diff fetch failure, or manual dispatch', async t => {
    const h = harness(t);
    const initial = await h.prepare();
    const failBody = renderReview(result('pass', 'pass'), initial, { diffId: diffDigest(DIFF) }).body
        .replace('✅ All stages passed', '⚠️ Needs changes (1 Major)')
        .replace('"verdict":"pass"', '"verdict":"needs_changes"');
    h.state.reviews = [review({ body: failBody, commit_id: HEAD })];

    // Amend commit message / rebase with identical diff -> skip.
    h.state.pull.head.sha = 'c'.repeat(40);
    const amendSkip = await h.prepare();
    assert.equal(amendSkip.skipped, true);
    assert.match(amendSkip.reason, /unchanged/);

    // Editing the description with an unchanged diff also skips automatically.
    h.state.pull.body += '\nAdded device screenshot.';
    const editedSkip = await h.prepare();
    assert.equal(editedSkip.skipped, true);
    assert.match(editedSkip.reason, /unchanged/);

    // Oversized diff (HTTP 406) falls back conservatively without skipping.
    h.state.pullDiffError = Object.assign(new Error('Diff too large'), { status: 406 });
    const fallback = await h.prepare();
    assert.equal(fallback.mode, 'follow_up_commits');
    delete h.state.pullDiffError;

    // Real code diff change triggers review.
    h.state.pullDiff = DIFF.replace('sortSessionsBySearchRelevance', 'rankSessions');
    const realChange = await h.prepare();
    assert.equal(realChange.mode, 'follow_up_commits');
});

test('publishReview pauses automatically on the 5th non-passing round and attaches auto-code-review:limit', async t => {
    const h = harness(t);
    h.state.reviews = [1, 2, 3, 4].map(id => review({
        id,
        commit_id: String(id).repeat(40),
        submitted_at: `2026-09-13T0${id}:00:00Z`,
        body: '**⚠️ Needs changes** (1 Major)\n\n**Requirement — Pass**\n\n**Approach — Pass**\n\n*vphone Bot*',
    }));
    await h.prepare();
    const value = result();
    value.code.findings = [finding({ severity: 'Major' })];
    await h.publish(value);

    assert.equal(h.state.outputs.published, 'true');
    assert.equal(h.state.outputs.verdict, 'needs_changes');
    assert.match(h.state.posts[0].body, /Automatic reviews paused \(`auto-code-review:limit`\)/);
    assert.match(h.state.posts[0].body, /5 non-passing automated review rounds/);
    assert.deepEqual(h.labels().sort(), [label('needs_changes'), LIMIT_LABEL.name].sort());
});

test('publishReview pauses early on the 3rd consecutive requirement/approach rejection (ZH notice)', async t => {
    const h = harness(t);
    h.state.reviews = [1, 2].map(id => review({
        id,
        commit_id: String(id).repeat(40),
        submitted_at: `2026-09-13T0${id}:00:00Z`,
        body: '**⚠️ 需要调整**\n\n**需求合理性 — 需要调整**\n\n**实现方向 — 未评审**\n\n*vphone Bot*',
    }));
    await h.prepare();
    const value = result('needs_changes');
    value.language = 'zh';
    value.requirement.summary = '范围不合适。';
    value.requirement.evidence = ['与现有方案重叠。'];
    value.requirement.suggestions = ['请拆分最小改动。'];
    value.approach.summary = value.code.summary = '等待前序阶段通过。';
    await h.publish(value);

    assert.match(h.state.posts[0].body, /自动评审已暂停（`auto-code-review:limit`）/);
    assert.match(h.state.posts[0].body, /连续 3 轮/);
    assert.deepEqual(h.labels().sort(), [label('needs_changes'), LIMIT_LABEL.name].sort());
});

test('non-consecutive stage 1/2 rejections do not trip the consecutive limit', () => {
    const mk = (verdictKey, req, app) => ({ meta: { verdict: verdictKey, req, app } });
    const history = [
        mk('needs_changes', 'pass', 'needs_changes'),
        mk('needs_changes', 'pass', 'needs_changes'),
        mk('pass', 'pass', 'pass'),
        mk('needs_changes', 'needs_changes', 'not_reviewed'),
    ];
    assert.equal(checkLimit(history, { maxRounds: 5, maxStage12: 3 }), null);
});

test('legacy over-limit PR is paused once by prepareReview without running Codex, and manual run overrides and clears limit on pass', async t => {
    const h = harness(t);
    h.state.pull.labels = [{ name: label('needs_changes') }];
    h.state.reviews = [1, 2, 3, 4, 5].map(id => review({
        id,
        commit_id: String(id).repeat(40),
        submitted_at: `2026-09-13T0${id}:00:00Z`,
        body: '**⚠️ Needs changes** (1 Major)\n\n**Requirement — Pass**\n\n**Approach — Pass**\n\n*vphone Bot*',
    }));
    // New commit arrives on a legacy PR that has not yet been labeled auto-code-review:limit.
    const paused = await h.prepare();
    assert.equal(paused.skipped, true);
    assert.equal(paused.limited, true);
    assert.equal(h.state.outputs.should_review, 'false');
    assert.equal(h.state.posts.length, 1);
    assert.ok(h.state.posts[0].body.includes(LIMIT_MARKER));
    assert.deepEqual(h.labels().sort(), [label('needs_changes'), LIMIT_LABEL.name].sort());

    // Limit notices are filtered out of botReviews so they never become previous_review.
    const noticeReview = review({ id: 99, commit_id: HEAD, body: h.state.posts[0].body, submitted_at: '2026-09-13T06:00:00Z' });
    assert.equal(botReviews([noticeReview, ...h.state.reviews]).length, 5);

    // Subsequent sweeps skip immediately via auto-code-review:limit without listing reviews.
    const dh = discoverHarness([h.state.pull], { [h.state.pull.number]: [noticeReview, ...h.state.reviews] });
    const sweep = await dh.discover();
    assert.deepEqual(sweep.prs, []);
    assert.deepEqual(dh.state.reviewCalls, []);
    assert.match(sweep.skipped[0].reason, /auto-code-review:limit/);

    // Manual workflow_dispatch overrides auto-code-review:limit and clears it if the review passes.
    const manualDisc = await dh.discover({ PR_NUMBER: String(h.state.pull.number) });
    assert.deepEqual(manualDisc.prs, [h.state.pull.number]);

    h.env.MANUAL_RUN = 'true';
    h.state.reviews = [noticeReview, ...h.state.reviews];
    const manualSnap = await h.prepare();
    assert.equal(h.state.outputs.should_review, 'true');
    assert.equal(manualSnap.previous_review.id, 5);
    await h.publish(result());
    assert.deepEqual(h.labels(), [label('pass')]);
});

test('cooldown skips rapid pushes from round 3 onward, allows fast round 2, and is bypassed by manual runs', async t => {
    const h = harness(t);
    h.env.REVIEW_COOLDOWN_MINUTES = '30';
    const baseMs = Date.parse('2026-09-13T10:00:00Z');
    const r1 = review({
        id: 1,
        commit_id: '1'.repeat(40),
        submitted_at: '2026-09-13T09:50:00Z',
        body: '**⚠️ Needs changes** (1 Major)\n\n**Requirement — Pass**\n\n**Approach — Pass**\n\n*vphone Bot*',
    });
    // Round 2 (1 prior review, only 10m ago) runs immediately for new commits,
    // while same-head follow-ups enforce cooldown starting from round 2.
    h.state.reviews = [r1];
    assert.equal(cooldownReason(h.state.reviews, 30, baseMs), null);
    assert.match(cooldownReason(h.state.reviews, 30, baseMs, { sameHead: true }), /cooldown \(20m remaining\)/);
    await h.prepare({ nowMs: baseMs });
    assert.equal(h.state.outputs.should_review, 'true');

    // Retargeting on the same commit is not treated as a same-head description edit for round-2 cooldown.
    const r1SameHead = review({
        id: 1,
        commit_id: HEAD,
        submitted_at: '2026-09-13T09:50:00Z',
        body: renderReview(result(), {
            mode: 'initial',
            pull: { head_sha: HEAD, base_ref: 'main', title: h.state.pull.title, body: h.state.pull.body },
            input_id: inputId({ head_sha: HEAD, base_ref: 'main', title: h.state.pull.title, body: h.state.pull.body }),
        }).body,
    });
    h.state.reviews = [r1SameHead];
    h.state.pull.base.ref = 'release-3.5';
    await h.prepare({ nowMs: baseMs });
    assert.equal(h.state.outputs.should_review, 'true');
    h.state.pull.base.ref = 'main';

    // Round 3 (2 prior reviews, latest 10m ago) waits in cooldown in both discover and prepare.
    const r2 = review({
        id: 2,
        commit_id: '2'.repeat(40),
        submitted_at: '2026-09-13T09:50:00Z',
        body: '**⚠️ Needs changes** (1 Major)\n\n**Requirement — Pass**\n\n**Approach — Pass**\n\n*vphone Bot*',
    });
    h.state.reviews = [r2, r1];
    const cooled = await h.prepare({ nowMs: baseMs });
    assert.equal(cooled.skipped, true);
    assert.match(cooled.reason, /cooldown \(20m remaining\)/);

    const dh = discoverHarness([h.state.pull], { [h.state.pull.number]: h.state.reviews });
    const discCooled = await dh.discover({ REVIEW_COOLDOWN_MINUTES: '30' }, { nowMs: baseMs });
    assert.deepEqual(discCooled.prs, []);
    assert.match(discCooled.skipped[0].reason, /cooldown/);

    // After 30 minutes, automatic review proceeds.
    const readyMs = Date.parse('2026-09-13T10:21:00Z');
    const discReady = await dh.discover({ REVIEW_COOLDOWN_MINUTES: '30' }, { nowMs: readyMs });
    assert.deepEqual(discReady.prs, [h.state.pull.number]);

    // Manual run bypasses cooldown even within the window.
    h.env.MANUAL_RUN = 'true';
    await h.prepare({ nowMs: baseMs });
    assert.equal(h.state.outputs.should_review, 'true');
});

test('rejects invalid limit and cooldown environment values', async t => {
    const h = harness(t);
    h.state.reviews = [review({ commit_id: '1'.repeat(40) })];
    for (const key of ['MAX_REVIEW_ROUNDS', 'MAX_STAGE12_REJECTIONS', 'REVIEW_COOLDOWN_MINUTES']) {
        h.env[key] = '-1';
        await assert.rejects(h.prepare(), new RegExp(`Invalid ${key}`));
        h.env[key] = '0';
    }
});

test('manual dispatch immediately retries the exact inputs that triggered the 5th-round pause, while still rejecting competing reviews', async t => {
    const h = harness(t);
    h.state.reviews = [1, 2, 3, 4].map(id => review({
        id,
        commit_id: String(id).repeat(40),
        submitted_at: `2026-09-13T0${id}:00:00Z`,
        body: '**⚠️ Needs changes** (1 Major)\n\n**Requirement — Pass**\n\n**Approach — Pass**\n\n*vphone Bot*',
    }));
    await h.prepare();
    const fail = result();
    fail.code.findings = [finding({ severity: 'Major' })];
    await h.publish(fail);
    assert.deepEqual(h.labels().sort(), [label('needs_changes'), LIMIT_LABEL.name].sort());

    // Record the just-published 5th review (same HEAD and exact input_id marker).
    const fifth = review({
        id: 5,
        commit_id: HEAD,
        submitted_at: '2026-09-13T05:00:00Z',
        body: h.state.posts[0].body,
    });
    h.state.reviews = [fifth, ...h.state.reviews];

    // Automatic sweep skips it, but manual PR_NUMBER selects it on the exact same HEAD.
    const dh = discoverHarness([h.state.pull], { [h.state.pull.number]: h.state.reviews });
    assert.deepEqual((await dh.discover()).prs, []);
    assert.deepEqual((await dh.discover({ PR_NUMBER: String(h.state.pull.number) })).prs, [h.state.pull.number]);

    // Manual prepare + publish succeeds on the same inputs and clears auto-code-review:limit on pass.
    h.env.MANUAL_RUN = 'true';
    const manualSnap = await h.prepare();
    assert.equal(h.state.outputs.should_review, 'true');
    assert.equal(manualSnap.manual, true);
    assert.equal(manualSnap.previous_review.id, 5);
    await h.publish(result());
    assert.equal(h.state.outputs.published, 'true');
    assert.deepEqual(h.labels(), [label('pass')]);

    // If a competing review arrives after manual preparation, publishReview skips to prevent duplicates.
    const manualSnap2 = await h.prepare();
    assert.equal(hasCompetingReview(h.state.reviews, manualSnap2), false);
    h.state.reviews = [review({ id: 6, commit_id: HEAD, submitted_at: '2026-09-13T06:00:00Z' }), ...h.state.reviews];
    assert.equal(hasCompetingReview(h.state.reviews, manualSnap2), true);
    assert.equal((await h.publish(result())).skipped, true);
});

test('re-applying the round cap on a materially changed head clears a stale auto-code-review:pass label', async t => {
    const h = harness(t);
    const prevCommit = '9'.repeat(40);
    const oldPassBody = renderReview(result(), {
        mode: 'follow_up_commits',
        pull: { head_sha: prevCommit, base_ref: 'main', title: h.state.pull.title, body: h.state.pull.body },
        input_id: inputId({ head_sha: prevCommit, base_ref: 'main', title: h.state.pull.title, body: h.state.pull.body }),
    }, { diffId: diffDigest(DIFF) }).body;

    h.state.pull.labels = [{ name: label('pass') }];
    h.state.reviews = [
        review({ id: 6, commit_id: prevCommit, submitted_at: '2026-09-13T06:00:00Z', body: oldPassBody }),
        ...[5, 4, 3, 2, 1].map(id => review({
            id,
            commit_id: String(id).repeat(40),
            submitted_at: `2026-09-13T0${id}:00:00Z`,
            body: '**⚠️ Needs changes** (1 Major)\n\n**Requirement — Pass**\n\n**Approach — Pass**\n\n*vphone Bot*',
        })),
    ];

    // Push a new head with a materially different diff after the manual pass.
    h.state.pullDiff = DIFF.replace('sortSessionsBySearchRelevance', 'completelyDifferentImpl');
    const paused = await h.prepare();
    assert.equal(paused.skipped, true);
    assert.equal(paused.limited, true);
    assert.deepEqual(h.labels(), [LIMIT_LABEL.name]);
});

test('workflow_run discovery inspects only the triggering PR (same-repo, fork, and non-PR guard)', async () => {
    const sameRepoPr = {
        ...pull(),
        number: 401,
        head: { sha: '1'.repeat(40), ref: 'fix/a', repo: { full_name: 'Lakr233/vphone-cli' } },
        base: { sha: BASE, ref: 'main', repo: { full_name: 'Lakr233/vphone-cli' } },
    };
    const forkPr = {
        ...pull(),
        number: 402,
        head: { sha: '2'.repeat(40), ref: 'feat/fork-branch', repo: { full_name: 'contributor/vphone-cli' } },
        base: { sha: BASE, ref: 'main', repo: { full_name: 'Lakr233/vphone-cli' } },
    };
    const unrelatedPr = {
        ...pull(),
        number: 403,
        head: { sha: '3'.repeat(40), ref: 'fix/other', repo: { full_name: 'Lakr233/vphone-cli' } },
        base: { sha: BASE, ref: 'main', repo: { full_name: 'Lakr233/vphone-cli' } },
    };

    // 1. Same-repo workflow_run with pull_requests populated -> direct pulls.get, zero pulls.list.
    const hSame = discoverHarness([sameRepoPr, forkPr, unrelatedPr], {}, {}, {
        context: {
            eventName: 'workflow_run',
            payload: {
                workflow_run: {
                    event: 'pull_request',
                    pull_requests: [{ number: 401 }],
                    head_sha: sameRepoPr.head.sha,
                    head_branch: 'fix/a',
                    head_repository: { full_name: 'Lakr233/vphone-cli' },
                },
            },
        },
    });
    const mainBaseId = baseRefDigest('main');
    const resSame = await hSame.discover();
    assert.deepEqual(resSame.prs, [401]);
    assert.deepEqual(resSame.targets, [{ number: 401, head_sha: '1111111', base_id: mainBaseId }]);
    assert.equal(hSame.state.outputs.targets, JSON.stringify([{ number: 401, head_sha: '1111111', base_id: mainBaseId }]));
    assert.equal(hSame.state.listCalls, 0);
    assert.deepEqual(hSame.state.getCalls, [401]);

    // 2. Fork PR workflow_run with empty pull_requests -> filtered pulls.list(head=owner:branch), never selects unrelated PRs.
    const hFork = discoverHarness([sameRepoPr, forkPr, unrelatedPr], {}, {}, {
        context: {
            eventName: 'workflow_run',
            payload: {
                workflow_run: {
                    event: 'pull_request',
                    pull_requests: [],
                    head_sha: forkPr.head.sha,
                    head_branch: 'feat/fork-branch',
                    head_repository: { full_name: 'contributor/vphone-cli' },
                },
            },
        },
    });
    const resFork = await hFork.discover();
    assert.deepEqual(resFork.prs, [402]);
    assert.deepEqual(resFork.targets, [{ number: 402, head_sha: '2222222', base_id: mainBaseId }]);
    assert.equal(hFork.state.listParams[0].head, 'contributor:feat/fork-branch');
    assert.deepEqual(hFork.state.reviewCalls, [402]);

    // 3. Fallback by head_sha when head_repository is missing (e.g. deleted fork).
    const hSha = discoverHarness([sameRepoPr, forkPr, unrelatedPr], {}, {}, {
        context: {
            eventName: 'workflow_run',
            payload: {
                workflow_run: {
                    event: 'pull_request',
                    pull_requests: [],
                    head_sha: unrelatedPr.head.sha,
                    head_branch: 'fix/other',
                    head_repository: null,
                },
            },
        },
    });
    const resSha = await hSha.discover();
    assert.deepEqual(resSha.prs, [403]);
    assert.deepEqual(hSha.state.reviewCalls, [403]);

    // 4. Non-PR workflow_run event (e.g. push) returns immediately without listing PRs.
    const hPush = discoverHarness([sameRepoPr], {}, {}, {
        context: {
            eventName: 'workflow_run',
            payload: { workflow_run: { event: 'push' } },
        },
    });
    const resPush = await hPush.discover();
    assert.deepEqual(resPush.prs, []);
    assert.deepEqual(resPush.targets, []);
    assert.equal(hPush.state.listCalls, 0);
});

test('discoverReviews skips PRs with an active review for the same commit and target, but selects newer commits or retargets', async () => {
    const mainBaseId = baseRefDigest('main');
    const releaseBaseId = baseRefDigest('release/3.5');
    assert.match(mainBaseId, /^[a-f0-9]{6}$/);
    assert.notEqual(mainBaseId, releaseBaseId);
    assert.match(baseRefDigest(), /^[a-f0-9]{6}$/);

    const activePr = { ...pull(), number: 501, head: { sha: 'a'.repeat(40) }, base: { sha: BASE, ref: 'main' } };
    const updatedPr = { ...pull(), number: 502, head: { sha: 'd'.repeat(40) }, base: { sha: BASE, ref: 'main' } };
    const retargetedPr = { ...pull(), number: 504, head: { sha: 'e'.repeat(40) }, base: { sha: BASE, ref: 'release/3.5' } };
    const queriedStatuses = [];
    const actions = {
        listWorkflowRuns: async ({ status }) => {
            queriedStatuses.push(status);
            if (status === 'in_progress') {
                return {
                    data: {
                        workflow_runs: [
                            { id: 999, status: 'in_progress' }, // current run -> must be ignored
                            { id: 888, status: 'in_progress' },
                        ],
                    },
                };
            }
            return { data: { workflow_runs: [] } };
        },
        listJobsForWorkflowRun: async ({ run_id }) => {
            assert.equal(run_id, 888);
            return {
                data: {
                    jobs: [
                        { name: `pr-review (501 @ aaaaaaa/${mainBaseId})`, status: 'in_progress' },
                        { name: `pr-review (502 @ bbbbbbb/${mainBaseId})`, status: 'in_progress' },
                        { name: `pr-review (503 @ ccccccc/${mainBaseId})`, status: 'completed' },
                        { name: `pr-review (504 @ eeeeeee/${mainBaseId})`, status: 'in_progress' },
                        { name: 'pr-review (505 @ fffffff)', status: 'queued' },
                    ],
                },
            };
        },
    };
    const h = discoverHarness([activePr, updatedPr, retargetedPr], {}, {}, {
        context: { runId: 999 },
        actions,
    });
    const res = await h.discover();
    assert.deepEqual(queriedStatuses, ['in_progress', 'queued']);
    assert.deepEqual(res.prs, [502, 504]);
    assert.deepEqual(res.targets, [
        { number: 502, head_sha: 'ddddddd', base_id: mainBaseId },
        { number: 504, head_sha: 'eeeeeee', base_id: releaseBaseId },
    ]);
    assert.equal(res.skipped.length, 1);
    assert.equal(res.skipped[0].number, 501);
    assert.match(res.skipped[0].reason, /already in progress/);
    // Active PR skipped before querying listReviews.
    assert.deepEqual(h.state.reviewCalls, [502, 504]);

    // Verify helper directly with base_id match/mismatch, pre-upgrade SHA-only job names, legacy job names, and API fail-open.
    const activeMap = await listActiveReviewTargets(
        { rest: { actions } },
        { owner: 'Lakr233', repo: 'vphone-cli' },
        { currentRunId: 999 },
    );
    assert.equal(isAlreadyActive(activeMap, activePr), true);
    assert.equal(isAlreadyActive(activeMap, { ...activePr, base: { sha: BASE, ref: 'release/3.5' } }), false);
    assert.equal(isAlreadyActive(activeMap, updatedPr), false);
    assert.equal(isAlreadyActive(activeMap, retargetedPr), false);
    assert.equal(isAlreadyActive(activeMap, { ...retargetedPr, base: { sha: BASE, ref: 'main' } }), true);
    assert.equal(isAlreadyActive(activeMap, { ...pull(), number: 505, head: { sha: 'f'.repeat(40) }, base: { sha: BASE, ref: 'release/3.5' } }), true);
    assert.equal(isAlreadyActive(new Map([[501, [{ sha: null, baseId: null }]]]), activePr), true);
    assert.equal(isAlreadyActive(new Map([[501, new Set([null])]]), activePr), true);

    const failOpen = await listActiveReviewTargets(
        {
            rest: {
                actions: {
                    listWorkflowRuns: async () => { throw new Error('503'); },
                    listJobsForWorkflowRun: async () => { throw new Error('503'); },
                },
            },
        },
        { owner: 'Lakr233', repo: 'vphone-cli' },
    );
    assert.equal(failOpen.size, 0);
});

test('same-repo release/* and release-* branches are skipped automatically while fork release branches and manual runs are allowed', async t => {
    const releaseSlashPr = {
        ...pull(),
        number: 601,
        head: { sha: HEAD, ref: 'release/version-3.5.1', repo: { full_name: 'Lakr233/vphone-cli' } },
        base: { sha: BASE, ref: 'main', repo: { full_name: 'Lakr233/vphone-cli' } },
    };
    const releaseDashPr = {
        ...pull(),
        number: 603,
        head: { sha: HEAD, ref: 'release-3.5.1', repo: { full_name: 'Lakr233/vphone-cli' } },
        base: { sha: BASE, ref: 'main', repo: { full_name: 'Lakr233/vphone-cli' } },
    };
    const forkReleaseSlashPr = {
        ...pull(),
        number: 602,
        head: { sha: HEAD, ref: 'release/my-patch', repo: { full_name: 'contributor/vphone-cli' } },
        base: { sha: BASE, ref: 'main', repo: { full_name: 'Lakr233/vphone-cli' } },
    };
    const forkReleaseDashPr = {
        ...pull(),
        number: 604,
        head: { sha: HEAD, ref: 'release-my-patch', repo: { full_name: 'contributor/vphone-cli' } },
        base: { sha: BASE, ref: 'main', repo: { full_name: 'Lakr233/vphone-cli' } },
    };
    const nonReleasePr = {
        ...pull(),
        number: 605,
        head: { sha: HEAD, ref: 'releases/3.5.1', repo: { full_name: 'Lakr233/vphone-cli' } },
        base: { sha: BASE, ref: 'main', repo: { full_name: 'Lakr233/vphone-cli' } },
    };
    assert.equal(isReleaseBranchPull(releaseSlashPr), true);
    assert.equal(isReleaseBranchPull(releaseDashPr), true);
    assert.equal(isReleaseBranchPull(forkReleaseSlashPr), false);
    assert.equal(isReleaseBranchPull(forkReleaseDashPr), false);
    assert.equal(isReleaseBranchPull(nonReleasePr), false);

    const dh = discoverHarness([releaseSlashPr, releaseDashPr, forkReleaseSlashPr, forkReleaseDashPr, nonReleasePr]);
    const auto = await dh.discover();
    assert.deepEqual(auto.prs, [602, 604, 605]);
    assert.equal(auto.skipped.length, 2);
    assert.match(auto.skipped[0].reason, /release branch/);
    assert.match(auto.skipped[1].reason, /release branch/);
    assert.deepEqual(dh.state.reviewCalls, [602, 604, 605]);

    // Manual dispatch can still review same-repo release/* and release-* PRs if requested explicitly.
    const manualSlash = await dh.discover({ PR_NUMBER: '601' });
    assert.deepEqual(manualSlash.prs, [601]);
    const manualDash = await dh.discover({ PR_NUMBER: '603' });
    assert.deepEqual(manualDash.prs, [603]);

    // prepareReview also enforces release branch skip unless MANUAL_RUN is set.
    for (const candidate of [releaseSlashPr, releaseDashPr]) {
        const h = harness(t);
        h.state.pull = structuredClone(candidate);
        const prepSkip = await h.prepare();
        assert.equal(prepSkip.skipped, true);
        assert.match(prepSkip.reason, /release branch/);

        h.env.MANUAL_RUN = 'true';
        const prepManual = await h.prepare();
        assert.equal(prepManual.mode, 'initial');
        assert.equal(h.state.outputs.should_review, 'true');
    }
});
