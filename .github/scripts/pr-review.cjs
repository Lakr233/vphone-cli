const { createHash } = require('node:crypto');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');

const SIGNATURE = '*vphone Bot*';
const VERSION = 2;
const DEFAULT_MAX_REVIEWS = 5;
const DEFAULT_MAX_ROUNDS = 5;
const DEFAULT_MAX_STAGE12_REJECTIONS = 3;
const DEFAULT_COOLDOWN_MINUTES = 30;
const SEVERITIES = ['Blocker', 'Major', 'Minor', 'Nit'];
const DECISIONS = ['pass', 'needs_changes', 'needs_clarification'];
// Minor and Nit findings are advisory; only these keep a PR from passing.
const BLOCKING_SEVERITIES = ['Blocker', 'Major'];
// Exactly one of these labels marks the latest review outcome of a PR.
const VERDICT_LABELS = {
    pass: { name: 'auto-code-review:pass', color: '0e8a16', description: 'vphone Bot: all review stages passed, no Blocker/Major findings' },
    needs_changes: { name: 'auto-code-review:changes', color: 'd93f0b', description: 'vphone Bot: review requests changes' },
    needs_clarification: { name: 'auto-code-review:clarify', color: 'fbca04', description: 'vphone Bot: review needs clarification' },
    needs_evidence: { name: 'auto-code-review:evidence', color: 'bfd4f2', description: 'vphone Bot: sound so far; needs a device run or a screenshot' },
    error: { name: 'auto-code-review:error', color: 'b60205', description: 'vphone Bot: review run failed; re-run the workflow' },
};
const VERDICT_LABEL_NAMES = Object.values(VERDICT_LABELS).map(label => label.name);
const AWAITING_CONTEXT_VERDICTS = new Set(['needs_evidence', 'needs_clarification']);
// Added alongside the latest verdict label when automatic re-reviews pause.
const LIMIT_LABEL = {
    name: 'auto-code-review:limit',
    color: '5319e7',
    description: 'vphone Bot: automatic review paused after repeated rounds; needs maintainer or a fresh PR',
};
const LIMIT_MARKER = '<!-- vphone-pr-review:limit -->';
const META_PATTERN = /<!-- vphone-pr-review-meta:(\{[^\n]*\}) -->/;
const HUNK_HEADER_PATTERN = /^@@ -\d+(?:,\d+)? \+\d+(?:,\d+)? @@(.*)$/;
const ACTIVE_JOB_PATTERN = /^pr-review \((\d+)(?:\s*@\s*([a-f0-9]{7,40})(?:\/([a-f0-9]{6,16}))?)?\)/i;
const ACTIVE_RUN_STATUSES = new Set(['queued', 'in_progress', 'waiting', 'pending']);

function hash(value) {
    return createHash('sha256').update(JSON.stringify(value)).digest('hex');
}

function policyDigest(workspace) {
    return hash([
        VERSION,
        fs.readFileSync(path.join(workspace, '.github/prompts/auto-code-review.md'), 'utf8'),
        fs.readFileSync(__filename, 'utf8'),
    ]);
}

function snapshotPull(pull) {
    return {
        number: pull.number,
        title: pull.title,
        body: pull.body ?? '',
        head_sha: pull.head.sha,
        base_sha: pull.base.sha,
        base_ref: pull.base.ref,
        author: pull.user?.login ?? '',
        url: pull.html_url,
    };
}

function inputId(pull) {
    // Exclude moving base_sha and prompt/script edits from the fingerprint so routine
    // maintenance does not re-review every open PR; bump VERSION for an intentional sweep.
    return hash([VERSION, pull.head_sha, pull.base_ref, pull.title, pull.body]);
}

function contextId(pull) {
    return hash([pull.base_ref, pull.title, pull.body]).slice(0, 16);
}

function baseRefDigest(ref) {
    return hash(String(ref || '')).slice(0, 6);
}

function normalizeHunkHeader(line) {
    const match = HUNK_HEADER_PATTERN.exec(line);
    return match ? `@@${match[1]}` : line;
}

// Hashes file headers, enclosing hunk context headings (without absolute line numbers),
// surrounding context lines, and changed lines from a standard unified=3 diff (ignoring index
// blob SHAs) so commit-message amends, rebases, and Update-branch merges on main hash
// identically even when upstream changes shift hunk line numbers. Trade-off (similar to
// `git patch-id`): moving an identical edit between identical 3-line contexts under the same
// enclosing heading (e.g. methods of one Swift type) hashes identically. Returns null for
// binary diffs so binary replacements are never falsely deduplicated.
function diffDigest(diff) {
    const kept = [];
    let inHunks = false;
    for (const line of String(diff || '').split('\n')) {
        if (line.startsWith('diff --git ')) {
            inHunks = false;
            kept.push(line);
        } else if (!inHunks) {
            if (line.startsWith('Binary files ') || line.startsWith('GIT binary patch')) return null;
            if (line.startsWith('@@ ')) {
                inHunks = true;
                kept.push(normalizeHunkHeader(line));
            } else if (line.startsWith('index ') || line.startsWith('similarity index ')
                || line.startsWith('dissimilarity index ')) {
                continue;
            } else if (line.length > 0) {
                kept.push(line);
            }
        } else if (line.startsWith('@@ ')) {
            kept.push(normalizeHunkHeader(line));
        } else if (line.startsWith(' ') || line.startsWith('+')
            || line.startsWith('-') || line.startsWith('\\')) {
            kept.push(line);
        }
    }
    return hash(kept.join('\n')).slice(0, 16);
}

function marker(id) {
    return `<!-- vphone-pr-review:v${VERSION}:${id} -->`;
}

function metaMarker(meta) {
    return `<!-- vphone-pr-review-meta:${JSON.stringify(meta)} -->`;
}

function isLimitNotice(review) {
    return (review?.body || '').includes(LIMIT_MARKER);
}

function parseStageFromBody(body, enLabel, zhLabel) {
    const match = new RegExp(`\\*\\*(?:${enLabel}|${zhLabel})\\s*—\\s*([^*]+)\\*\\*`).exec(body || '');
    if (!match) return null;
    const text = match[1].trim();
    if (text === 'Pass' || text === '通过') return 'pass';
    if (text === 'Needs changes' || text === '需要调整') return 'needs_changes';
    if (text === 'Needs clarification' || text === '需要澄清') return 'needs_clarification';
    if (text === 'Needs evidence' || text === '需要补充验证') return 'needs_evidence';
    if (text === 'Not reviewed' || text === '未评审') return 'not_reviewed';
    return null;
}

function parseReviewMeta(review) {
    const body = review?.body || '';
    const match = META_PATTERN.exec(body);
    if (match) {
        try {
            const parsed = JSON.parse(match[1]);
            if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) return parsed;
        } catch {
            // Fall through to markdown header parsing.
        }
    }
    const first = body.split('\n', 1)[0] || '';
    let parsedVerdict = null;
    if (first.includes('✅')) parsedVerdict = 'pass';
    else if (first.includes('📷')) parsedVerdict = 'needs_evidence';
    else if (first.includes('❓')) parsedVerdict = 'needs_clarification';
    else if (first.includes('⚠️')) parsedVerdict = 'needs_changes';
    return {
        verdict: parsedVerdict,
        req: parseStageFromBody(body, 'Requirement', '需求合理性'),
        app: parseStageFromBody(body, 'Approach', '实现方向'),
        base_ref: null,
        ctx: null,
        diff: null,
    };
}

function botReviews(reviews, logins = '') {
    const allowed = (logins || 'github-actions[bot]').split(',').map(login => login.trim()).filter(Boolean);
    return reviews.filter(review =>
        review.state !== 'PENDING'
        && review.user?.type === 'Bot'
        && allowed.includes(review.user.login)
        && (review.body || '').includes(SIGNATURE)
        && !isLimitNotice(review)
    ).sort((left, right) =>
        Date.parse(right.submitted_at || right.created_at || 0)
        - Date.parse(left.submitted_at || left.created_at || 0)
        || right.id - left.id
    );
}

function hasReview(reviews, snapshot) {
    const footer = `${marker(snapshot.input_id)}\n${SIGNATURE}`;
    return reviews.some(review =>
        review.commit_id === snapshot.pull.head_sha
        && (review.body || '').trimEnd().endsWith(footer)
    );
}

function competingReviews(reviews, snapshot) {
    const prevId = snapshot.previous_review?.id ?? null;
    const prevTs = snapshot.previous_review?.submitted_at
        ? Date.parse(snapshot.previous_review.submitted_at) : null;
    return reviews.filter(review => {
        if (prevId !== null && review.id === prevId) return false;
        if (prevId !== null && typeof review.id === 'number') return review.id > prevId;
        if (prevTs !== null) {
            const ts = Date.parse(review.submitted_at || review.created_at || 0);
            if (Number.isFinite(ts) && ts > prevTs) return true;
        }
        return prevId === null;
    });
}

// For explicit manual retries (where an earlier review already carries the same input_id),
// reject publication only if another bot review landed after preparation ran.
function hasCompetingReview(reviews, snapshot) {
    return competingReviews(reviews, snapshot).length > 0;
}

function hasSameHeadReview(reviews, snapshot) {
    return reviews.some(review => {
        if (review.commit_id !== snapshot.pull.head_sha) return false;
        const meta = parseReviewMeta(review);
        if (!meta.verdict) return false;
        return !meta.base_ref || meta.base_ref === snapshot.pull.base_ref;
    });
}

function isBotAuthor(user) {
    return user?.type === 'Bot' || Boolean(user?.login && user.login.endsWith('[bot]'));
}

function isReleaseBranchPull(pull) {
    const headRepo = pull.head?.repo?.full_name;
    const baseRepo = pull.base?.repo?.full_name;
    return Boolean(headRepo && baseRepo && headRepo === baseRepo && /^release[-/]/.test(pull.head?.ref || ''));
}

function skipReason(pull, {
    skipErrorLabel = false, skipLimitLabel = false, skipReleaseBranch = false,
} = {}) {
    if (pull.state !== 'open') return 'PR is no longer open';
    if (pull.draft) return 'PR is a draft';
    if (isBotAuthor(pull.user)) return 'PR author is a bot';
    if (pull.labels?.some(label => label.name === 'bot-skip')) return 'PR has bot-skip label';
    if (skipReleaseBranch && isReleaseBranchPull(pull)) {
        return `PR is from release branch (${pull.head.ref})`;
    }
    if (skipErrorLabel && pull.labels?.some(label => label.name === VERDICT_LABELS.error.name)) {
        return `PR has ${VERDICT_LABELS.error.name} label`;
    }
    if (skipLimitLabel && pull.labels?.some(label => label.name === LIMIT_LABEL.name)) {
        return `PR has ${LIMIT_LABEL.name} label`;
    }
    return null;
}

function parsePullNumber(value) {
    if (typeof value === 'number') return Number.isSafeInteger(value) && value > 0 ? value : null;
    if (typeof value === 'string' && /^\d+$/.test(value.trim())) {
        const parsed = Number(value.trim());
        return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : null;
    }
    return null;
}

function parsePositiveInt(value, fallback, label) {
    if (value === undefined || value === null || String(value).trim() === '') return fallback;
    const parsed = parsePullNumber(value);
    if (!parsed) throw new Error(`Invalid ${label}`);
    return parsed;
}

function parseNonNegativeInt(value, fallback, label) {
    if (value === undefined || value === null || String(value).trim() === '') return fallback;
    const text = String(value).trim();
    if (!/^\d+$/.test(text)) throw new Error(`Invalid ${label}`);
    const parsed = Number(text);
    if (!Number.isSafeInteger(parsed) || parsed < 0) throw new Error(`Invalid ${label}`);
    return parsed;
}

function reviewLimits(env = process.env) {
    return {
        maxRounds: parseNonNegativeInt(env.MAX_REVIEW_ROUNDS, DEFAULT_MAX_ROUNDS, 'MAX_REVIEW_ROUNDS'),
        maxStage12: parseNonNegativeInt(
            env.MAX_STAGE12_REJECTIONS, DEFAULT_MAX_STAGE12_REJECTIONS, 'MAX_STAGE12_REJECTIONS',
        ),
        cooldownMinutes: parseNonNegativeInt(
            env.REVIEW_COOLDOWN_MINUTES, DEFAULT_COOLDOWN_MINUTES, 'REVIEW_COOLDOWN_MINUTES',
        ),
    };
}

function isStage12Rejection(meta) {
    return meta?.req === 'needs_changes' || meta?.app === 'needs_changes';
}

// Evaluates whether a list of reviews (newest first, each either a review object or { meta })
// has reached an automatic pause threshold.
function checkLimit(reviews, { maxRounds = DEFAULT_MAX_ROUNDS, maxStage12 = DEFAULT_MAX_STAGE12_REJECTIONS } = {}) {
    const metas = reviews.map(item => (item && 'meta' in item ? item.meta : parseReviewMeta(item)));
    let consecutiveStage12 = 0;
    for (const meta of metas) {
        if (isStage12Rejection(meta)) consecutiveStage12++;
        else break;
    }
    if (maxStage12 > 0 && consecutiveStage12 >= maxStage12) {
        return {
            kind: 'stage12',
            count: consecutiveStage12,
            limit: maxStage12,
            reason: `reached ${consecutiveStage12} consecutive requirement/approach rejections (limit ${maxStage12})`,
        };
    }
    const nonPassCount = metas.filter(meta => meta?.verdict && meta.verdict !== 'pass').length;
    if (maxRounds > 0 && nonPassCount >= maxRounds) {
        return {
            kind: 'rounds',
            count: nonPassCount,
            limit: maxRounds,
            reason: `reached ${nonPassCount} non-passing automated reviews (limit ${maxRounds})`,
        };
    }
    return null;
}

// Cooldown applies starting from the second follow-up (reviews.length >= 2) for new commits
// so the first fix cycle stays immediate while rapid push loops are paced. For same-head
// description-only follow-ups (e.g. answering needs_evidence/needs_clarification), apply
// cooldown starting from the first follow-up (reviews.length >= 1).
function cooldownReason(reviews, cooldownMinutes, nowMs = Date.now(), { sameHead = false } = {}) {
    const threshold = sameHead ? 1 : 2;
    if (!cooldownMinutes || reviews.length < threshold) return null;
    const latestTs = Date.parse(reviews[0].submitted_at || reviews[0].created_at || '');
    if (!Number.isFinite(latestTs)) return null;
    const remainingMs = cooldownMinutes * 60_000 - (nowMs - latestTs);
    if (remainingMs <= 0) return null;
    const remainingMin = Math.ceil(remainingMs / 60_000);
    return `PR is in review cooldown (${remainingMin}m remaining)`;
}

function detectLanguage(pull, reviews = []) {
    const latestBody = reviews[0]?.body || '';
    if (latestBody.includes('评审模式:') || latestBody.includes('需求合理性')) return 'zh';
    if (latestBody.includes('Review mode:') || latestBody.includes('Requirement —')) return 'en';
    return /[\u4e00-\u9fff]/.test(`${pull?.title || ''}\n${pull?.body || ''}`) ? 'zh' : 'en';
}

function limitNoticeText(limit, language) {
    if (language === 'zh') {
        const detail = limit.kind === 'stage12'
            ? `连续 ${limit.count} 轮在需求或实现方向阶段未通过（上限 ${limit.limit} 轮）`
            : `已累计 ${limit.count} 轮未通过的自动评审（上限 ${limit.limit} 轮）`;
        return `**⏸️ 自动评审已暂停（\`${LIMIT_LABEL.name}\`）**\n\n本 PR ${detail}，自动复评已停止。审查 Bot 基于 LLM，在多轮超长上下文下效果会退化，不适合继续来回拉锯。请先收敛改动或基于 \`main\` 重开一个干净的 PR；如果存在需要维护者拍板的需求或方向分歧，请简短说明分歧点并 \`@\` 维护者。维护者可通过手动运行 PR Review 工作流（填入 \`pr_number\`）再次触发评审。`;
    }
    const detail = limit.kind === 'stage12'
        ? `${limit.count} consecutive requirement/approach rejections (limit ${limit.limit})`
        : `${limit.count} non-passing automated review rounds (limit ${limit.limit})`;
    return `**⏸️ Automatic reviews paused (\`${LIMIT_LABEL.name}\`)**\n\nThis PR reached ${detail}, so automatic follow-up reviews have stopped. Automated LLM reviews degrade on long back-and-forth threads. Please narrow the scope or open a clean PR against \`main\`, or briefly mention a maintainer if a scope or direction decision is needed. A maintainer can trigger another review manually via the PR Review workflow (\`pr_number\`).`;
}

function renderLimitNotice(limit, language) {
    return `${limitNoticeText(limit, language)}\n\n${LIMIT_MARKER}\n${SIGNATURE}`;
}

function hasValidShas(pull) {
    return [pull.head_sha, pull.base_sha].every(sha => /^[a-f0-9]{40}$/i.test(sha));
}

function requestContext(context, env = process.env) {
    const raw = env.PR_NUMBER !== undefined && String(env.PR_NUMBER).trim() !== ''
        ? env.PR_NUMBER
        : context.payload?.pull_request?.number;
    const pullNumber = parsePullNumber(raw);
    if (!pullNumber) throw new Error('Invalid PR number');
    return { ...context.repo, pull_number: pullNumber };
}

function skip(core, reason) {
    core.info(`Skipping PR review: ${reason}.`);
    core.setOutput('skip_reason', reason);
    return { skipped: true, reason };
}

// Labels carry no commit, so they are reconciled on every review: cleared when
// new inputs start a review, then set once the outcome for them is known.
async function syncVerdictLabel(github, request, core, labels, verdictKey) {
    const target = verdictKey ? VERDICT_LABELS[verdictKey] : null;
    const current = new Set((labels || []).map(label => typeof label === 'string' ? label : label.name));
    const issue = { owner: request.owner, repo: request.repo, issue_number: request.pull_number };
    try {
        for (const name of VERDICT_LABEL_NAMES) {
            if (name === target?.name || !current.has(name)) continue;
            try {
                await github.rest.issues.removeLabel({ ...issue, name });
            } catch (error) {
                if (error.status !== 404) throw error;
            }
        }
        if (!target || current.has(target.name)) return;
        try {
            await github.rest.issues.createLabel({ owner: request.owner, repo: request.repo, ...target });
        } catch (error) {
            if (error.status !== 422) throw error;
        }
        await github.rest.issues.addLabels({ ...issue, labels: [target.name] });
    } catch (error) {
        // A label is a convenience view of the review; never fail or mislabel it over this.
        core.warning(`Could not update review verdict label: ${error.message}`);
    }
}

async function syncPauseLabel(github, request, core, labels, present) {
    const current = new Set((labels || []).map(label => typeof label === 'string' ? label : label.name));
    const issue = { owner: request.owner, repo: request.repo, issue_number: request.pull_number };
    try {
        if (!present) {
            if (!current.has(LIMIT_LABEL.name)) return;
            try {
                await github.rest.issues.removeLabel({ ...issue, name: LIMIT_LABEL.name });
            } catch (error) {
                if (error.status !== 404) throw error;
            }
            return;
        }
        if (current.has(LIMIT_LABEL.name)) return;
        try {
            await github.rest.issues.createLabel({ owner: request.owner, repo: request.repo, ...LIMIT_LABEL });
        } catch (error) {
            if (error.status !== 422) throw error;
        }
        await github.rest.issues.addLabels({ ...issue, labels: [LIMIT_LABEL.name] });
    } catch (error) {
        core.warning(`Could not update review limit label: ${error.message}`);
    }
}

async function listAllBotReviews(github, request, env) {
    const allowed = (env.REVIEW_BOT_LOGINS || 'github-actions[bot]').split(',').map(login => login.trim()).filter(Boolean);
    const all = await github.paginate(github.rest.pulls.listReviews, {
        ...request,
        per_page: 100,
    });
    return all.filter(review =>
        review.state !== 'PENDING'
        && review.user?.type === 'Bot'
        && allowed.includes(review.user.login)
        && (review.body || '').includes(SIGNATURE)
    ).sort((left, right) =>
        Date.parse(right.submitted_at || right.created_at || 0)
        - Date.parse(left.submitted_at || left.created_at || 0)
        || right.id - left.id
    );
}

async function listBotReviews(github, request, env) {
    return (await listAllBotReviews(github, request, env)).filter(review => !isLimitNotice(review));
}

async function fetchPullDiff(github, request, core) {
    try {
        const { data } = await github.rest.pulls.get({
            ...request,
            mediaType: { format: 'diff' },
        });
        return typeof data === 'string' ? data : null;
    } catch (error) {
        // GitHub returns 406 on oversized diffs; fall back conservatively without skipping.
        core?.info?.(`Could not fetch PR diff for deduplication: ${error.message}`);
        return null;
    }
}

async function listActiveReviewTargets(github, repo, {
    currentRunId = null, workflowId = 'pr-review.yml', core,
} = {}) {
    const active = new Map();
    if (!github?.rest?.actions?.listWorkflowRuns || !github?.rest?.actions?.listJobsForWorkflowRun) {
        return active;
    }
    try {
        const seenRunIds = new Set();
        const runs = [];
        for (const status of ['in_progress', 'queued']) {
            const { data } = await github.rest.actions.listWorkflowRuns({
                ...repo,
                workflow_id: workflowId,
                status,
                per_page: 30,
            });
            for (const run of data?.workflow_runs || []) {
                if (run.id === currentRunId || seenRunIds.has(run.id)) continue;
                if (!ACTIVE_RUN_STATUSES.has(run.status)) continue;
                seenRunIds.add(run.id);
                runs.push(run);
            }
        }
        for (const run of runs) {
            const { data: jobData } = await github.rest.actions.listJobsForWorkflowRun({
                ...repo,
                run_id: run.id,
                per_page: 100,
            });
            for (const job of jobData?.jobs || []) {
                if (!ACTIVE_RUN_STATUSES.has(job.status)) continue;
                const match = ACTIVE_JOB_PATTERN.exec(job.name || '');
                if (!match) continue;
                const prNumber = Number(match[1]);
                const sha = match[2] ? match[2].toLowerCase() : null;
                const baseId = match[3] ? match[3].toLowerCase() : null;
                if (!active.has(prNumber)) active.set(prNumber, []);
                active.get(prNumber).push({ sha, baseId });
            }
        }
    } catch (error) {
        core?.info?.(`Could not inspect active PR Review runs: ${error.message}`);
    }
    return active;
}

function isAlreadyActive(activeTargets, pull) {
    const entries = activeTargets?.get(pull.number);
    if (!entries) return false;
    const headSha = String(pull.head?.sha || '').toLowerCase();
    const baseHash = hash(String(pull.base?.ref || ''));
    for (const entry of entries) {
        if (entry === null || entry === undefined) return true;
        if (typeof entry === 'string') {
            if (entry && headSha && headSha.startsWith(entry.toLowerCase())) return true;
            continue;
        }
        const shaMatches = entry.sha === null || entry.sha === undefined
            || (Boolean(entry.sha) && Boolean(headSha) && headSha.startsWith(String(entry.sha).toLowerCase()));
        const baseMatches = entry.baseId === null || entry.baseId === undefined
            || (Boolean(entry.baseId) && baseHash.startsWith(String(entry.baseId).toLowerCase()));
        if (shaMatches && baseMatches) return true;
    }
    return false;
}

async function findWorkflowRunPulls(github, repo, workflowRun, core) {
    const prNumbers = [...new Set(
        (workflowRun?.pull_requests || [])
            .map(item => parsePullNumber(item?.number))
            .filter(Boolean),
    )];
    if (prNumbers.length) {
        const pulls = [];
        for (const pullNumber of prNumbers) {
            try {
                const { data: pull } = await github.rest.pulls.get({ ...repo, pull_number: pullNumber });
                pulls.push(pull);
            } catch (error) {
                core?.info?.(`Could not fetch triggering PR #${pullNumber}: ${error.message}`);
            }
        }
        return pulls;
    }

    const headBranch = workflowRun?.head_branch;
    const headRepoFull = workflowRun?.head_repository?.full_name || '';
    const headOwner = workflowRun?.head_repository?.owner?.login || headRepoFull.split('/')[0] || '';
    const headSha = workflowRun?.head_sha || '';

    if (headOwner && headBranch) {
        const matched = await github.paginate(github.rest.pulls.list, {
            ...repo,
            state: 'open',
            head: `${headOwner}:${headBranch}`,
            per_page: 100,
        });
        if (matched.length) return matched;
    }

    if (headSha) {
        const openPulls = await github.paginate(github.rest.pulls.list, {
            ...repo,
            state: 'open',
            sort: 'updated',
            direction: 'desc',
            per_page: 100,
        });
        return openPulls.filter(pull => pull.head?.sha === headSha);
    }

    return [];
}

function reviewTarget(pull) {
    return {
        number: pull.number,
        head_sha: String(pull.head?.sha || '').slice(0, 7).toLowerCase(),
        base_id: baseRefDigest(pull.base?.ref),
    };
}

async function evaluateAutoSkip({ github, request, core, pull, snapshot, reviews, limits, nowMs, getPullDiff }) {
    const latest = reviews[0];
    if (!latest) return { skip: null, limit: null };
    const latestMeta = parseReviewMeta(latest);
    const sameHead = latest.commit_id === snapshot.pull.head_sha;
    const targetChanged = Boolean(latestMeta.base_ref && latestMeta.base_ref !== snapshot.pull.base_ref);
    const awaitingContext = AWAITING_CONTEXT_VERDICTS.has(latestMeta.verdict)
        && Boolean(latestMeta.ctx)
        && latestMeta.ctx !== contextId(snapshot.pull);

    if (!targetChanged && !awaitingContext) {
        // Same commit: skip title/description edits unless the previous verdict asked for context.
        // Legacy unstructured reviews (verdict === null) remain context for a first structured review.
        if (sameHead && latestMeta.verdict) {
            const msg = latestMeta.verdict === 'pass'
                ? 'PR already passed review on this commit'
                : 'PR has no new commits since the last review';
            return { skip: msg, limit: null };
        }

        // Different commit (e.g. rebase, merge main, or commit-message amend):
        // skip whenever the normalized diff is unchanged.
        if (!sameHead && latestMeta.diff) {
            const diff = await getPullDiff(github, request, core);
            if (diff !== null && diffDigest(diff) === latestMeta.diff) {
                const msg = latestMeta.verdict === 'pass'
                    ? 'PR already passed review with an identical diff'
                    : 'PR diff is unchanged since the last review';
                return { skip: msg, limit: null };
            }
        }
    }

    const limit = checkLimit(reviews, limits);
    if (limit) return { skip: null, limit };

    const cooldown = cooldownReason(reviews, limits.cooldownMinutes, nowMs, {
        sameHead: sameHead && !targetChanged,
    });
    if (cooldown) return { skip: cooldown, limit: null };

    return { skip: null, limit: null };
}

async function needsReview(github, repo, pull, env, options = {}) {
    const manual = Boolean(options.manual);
    const reason = skipReason(pull, {
        skipErrorLabel: options.skipErrorLabel ?? !manual,
        skipLimitLabel: options.skipLimitLabel ?? !manual,
        skipReleaseBranch: options.skipReleaseBranch ?? !manual,
    });
    if (reason) return { eligible: false, reason };
    const snapshot = { pull: snapshotPull(pull) };
    if (!hasValidShas(snapshot.pull)) return { eligible: false, reason: 'invalid review commit SHA' };
    if (!manual && isAlreadyActive(options.activeTargets, pull)) {
        return { eligible: false, reason: 'PR review is already in progress for this commit and target' };
    }
    snapshot.input_id = inputId(snapshot.pull);
    const request = { ...repo, pull_number: pull.number };
    const reviews = await listBotReviews(github, request, env);
    if (!manual) {
        if (hasReview(reviews.slice(0, 1), snapshot)) return { eligible: false, reason: 'these inputs have already been reviewed' };
        const limits = reviewLimits(env);
        const decision = await evaluateAutoSkip({
            github, request, core: options.core, pull, snapshot, reviews, limits,
            nowMs: options.nowMs ?? Date.now(),
            getPullDiff: options.getPullDiff || fetchPullDiff,
        });
        if (decision.skip) return { eligible: false, reason: decision.skip };
        // If a legacy PR hit the limit before getting auto-code-review:limit, select it once so
        // prepareReview (which has write permission) can pause and label it without running Claude.
    }
    return { eligible: true };
}

async function discoverReviews({
    github, context, core, env = process.env, nowMs, getPullDiff, getActiveTargets,
}) {
    const rawTarget = env.PR_NUMBER === undefined || env.PR_NUMBER === null ? '' : String(env.PR_NUMBER).trim();

    if (rawTarget) {
        const pullNumber = parsePullNumber(rawTarget);
        if (!pullNumber) throw new Error('Invalid PR number');
        const { data: pull } = await github.rest.pulls.get({ ...context.repo, pull_number: pullNumber });
        const check = await needsReview(github, context.repo, pull, env, {
            manual: true, skipErrorLabel: false, skipLimitLabel: false, skipReleaseBranch: false,
            core, nowMs, getPullDiff,
        });
        const prs = check.eligible ? [pull.number] : [];
        const targets = check.eligible ? [reviewTarget(pull)] : [];
        core.info(check.eligible
            ? `Selected PR #${pull.number} for manual review.`
            : `Skipping PR #${pull.number}: ${check.reason}.`);
        core.setOutput('prs', JSON.stringify(prs));
        core.setOutput('targets', JSON.stringify(targets));
        return { prs, targets, skipped: check.eligible ? [] : [{ number: pull.number, reason: check.reason }] };
    }

    const limit = parsePositiveInt(env.MAX_REVIEWS_PER_SWEEP, DEFAULT_MAX_REVIEWS, 'MAX_REVIEWS_PER_SWEEP');
    let pulls;
    const workflowRun = context.eventName === 'workflow_run' ? context.payload?.workflow_run : null;
    if (workflowRun) {
        if (workflowRun.event && workflowRun.event !== 'pull_request') {
            core.info(`Ignoring workflow_run from non-PR event: ${workflowRun.event}.`);
            core.setOutput('prs', '[]');
            core.setOutput('targets', '[]');
            return { prs: [], targets: [], skipped: [] };
        }
        pulls = await findWorkflowRunPulls(github, context.repo, workflowRun, core);
    } else {
        pulls = await github.paginate(github.rest.pulls.list, {
            ...context.repo,
            state: 'open',
            sort: 'updated',
            direction: 'desc',
            per_page: 100,
        });
    }

    let activeTargets = null;
    const loadActiveTargets = async () => {
        if (activeTargets !== null) return activeTargets;
        activeTargets = getActiveTargets
            ? await getActiveTargets()
            : await listActiveReviewTargets(github, context.repo, {
                currentRunId: context.runId ?? null,
                core,
            });
        return activeTargets;
    };

    const prs = [];
    const targets = [];
    const skipped = [];
    for (const pull of pulls) {
        if (prs.length >= limit) {
            core.info(`Reached sweep cap (${limit}); remaining open PRs will be checked on the next run.`);
            break;
        }
        const quickSkip = skipReason(pull, {
            skipErrorLabel: true, skipLimitLabel: true, skipReleaseBranch: true,
        });
        if (quickSkip) {
            skipped.push({ number: pull.number, reason: quickSkip });
            continue;
        }
        const active = await loadActiveTargets();
        const check = await needsReview(github, context.repo, pull, env, {
            manual: false, skipErrorLabel: true, skipLimitLabel: true, skipReleaseBranch: true,
            activeTargets: active, core, nowMs, getPullDiff,
        });
        if (check.eligible) {
            prs.push(pull.number);
            targets.push(reviewTarget(pull));
            core.info(`Selected PR #${pull.number} for review.`);
        } else {
            skipped.push({ number: pull.number, reason: check.reason });
        }
    }

    if (!prs.length) core.info('No open PRs need review.');
    core.setOutput('prs', JSON.stringify(prs));
    core.setOutput('targets', JSON.stringify(targets));
    return { prs, targets, skipped };
}

async function prepareReview({ github, context, core, env = process.env, nowMs, getPullDiff }) {
    core.setOutput('should_review', 'false');
    const request = requestContext(context, env);
    const { data: pull } = await github.rest.pulls.get(request);
    const manual = env.MANUAL_RUN === 'true' || env.RETRY_ERROR === 'true';
    // Another run's review of this pull request may have failed or paused since the sweep
    // selected it; only a run by hand for this pull request retries after error or limit.
    const reason = skipReason(pull, {
        skipErrorLabel: !manual, skipLimitLabel: !manual, skipReleaseBranch: !manual,
    });
    if (reason) return skip(core, reason);

    const digest = policyDigest(env.GITHUB_WORKSPACE);
    const snapshot = {
        version: VERSION,
        repository: `${request.owner}/${request.repo}`,
        pull: snapshotPull(pull),
        policy_digest: digest,
        manual,
    };
    if (!hasValidShas(snapshot.pull)) throw new Error('Invalid review commit SHA');
    snapshot.input_id = inputId(snapshot.pull);
    const allReviews = await listAllBotReviews(github, request, env);
    const reviews = allReviews.filter(review => !isLimitNotice(review));

    if (!manual) {
        if (hasReview(reviews.slice(0, 1), snapshot)) return skip(core, 'these inputs have already been reviewed');
        const limits = reviewLimits(env);
        const decision = await evaluateAutoSkip({
            github, request, core, pull, snapshot, reviews, limits,
            nowMs: nowMs ?? Date.now(),
            getPullDiff: getPullDiff || fetchPullDiff,
        });
        if (decision.skip) return skip(core, decision.skip);
        if (decision.limit) {
            const alreadyNotified = allReviews.some(
                review => isLimitNotice(review) && review.commit_id === snapshot.pull.head_sha,
            );
            if (!alreadyNotified) {
                const body = renderLimitNotice(decision.limit, detectLanguage(pull, reviews));
                await github.rest.pulls.createReview({
                    ...request,
                    event: 'COMMENT',
                    commit_id: snapshot.pull.head_sha,
                    body,
                    comments: [],
                });
            }
            // Do not leave a stale pass label on a materially changed, unreviewed head.
            if (pull.labels?.some(label => label.name === VERDICT_LABELS.pass.name)) {
                await syncVerdictLabel(github, request, core, pull.labels, null);
            }
            await syncPauseLabel(github, request, core, pull.labels, true);
            core.info(`Pausing automated reviews for PR #${request.pull_number}: ${decision.limit.reason}.`);
            core.setOutput('skip_reason', decision.limit.reason);
            return { skipped: true, limited: true, reason: decision.limit.reason };
        }
    }

    const latest = reviews[0];
    snapshot.mode = !latest ? 'initial'
        : latest.commit_id === snapshot.pull.head_sha ? 'follow_up_context' : 'follow_up_commits';
    // Legacy reviews remain useful evidence, but cannot satisfy the new input marker.
    snapshot.previous_review = latest ? {
        id: latest.id,
        commit_id: latest.commit_id,
        submitted_at: latest.submitted_at || latest.created_at || null,
        body: latest.body,
    } : null;
    // The previous verdict described other inputs; do not leave it standing
    // while this review runs (or if it is cancelled or fails).
    await syncVerdictLabel(github, request, core, pull.labels, null);
    const contextPath = path.join(env.RUNNER_TEMP, 'vphone-pr-review-context.json');
    fs.writeFileSync(contextPath, JSON.stringify(snapshot, null, 2));
    core.setOutput('context_path', contextPath);
    core.setOutput('current_head_sha', snapshot.pull.head_sha);
    core.setOutput('base_sha', snapshot.pull.base_sha);
    core.setOutput('should_review', 'true');
    return snapshot;
}

function requireObject(value, label) {
    if (!value || typeof value !== 'object' || Array.isArray(value)) {
        throw new Error(`${label} must be an object`);
    }
}

function requireText(value, label) {
    if (typeof value !== 'string' || !value.trim()) throw new Error(`${label} must be non-empty text`);
}

function requireTexts(value, label) {
    if (!Array.isArray(value)) throw new Error(`${label} must be an array`);
    value.forEach((item, index) => requireText(item, `${label}[${index}]`));
}

function validateAssessment(value, label, allowSkipped) {
    requireObject(value, label);
    // Only the approach can be sound and still want a run or a screenshot.
    const statuses = allowSkipped ? [...DECISIONS, 'needs_evidence', 'not_reviewed'] : DECISIONS;
    if (!statuses.includes(value.status)) throw new Error(`${label}.status is invalid`);
    requireText(value.summary, `${label}.summary`);
    requireTexts(value.evidence, `${label}.evidence`);
    requireTexts(value.suggestions, `${label}.suggestions`);
    if (value.status === 'not_reviewed') {
        if (value.evidence.length || value.suggestions.length) {
            throw new Error(`${label}: a skipped stage cannot contain evidence or suggestions`);
        }
    } else if (['pass', 'needs_changes'].includes(value.status) && value.evidence.length === 0) {
        throw new Error(`${label}: a decision requires evidence`);
    }
    if (value.status === 'needs_changes' && value.suggestions.length === 0) {
        throw new Error(`${label}: needs_changes requires an actionable suggestion`);
    }
}

function validateResult(raw) {
    const result = JSON.parse(raw);
    requireObject(result, 'result');
    if (!['en', 'zh'].includes(result.language)) throw new Error('language must be en or zh');
    validateAssessment(result.requirement, 'requirement', false);
    validateAssessment(result.approach, 'approach', true);
    requireObject(result.code, 'code');
    if (!['reviewed', 'not_reviewed'].includes(result.code.status)) throw new Error('code.status is invalid');
    requireText(result.code.summary, 'code.summary');
    if (!Array.isArray(result.code.findings)) throw new Error('code.findings must be an array');
    requireTexts(result.questions, 'questions');
    requireTexts(result.testing, 'testing');
    if (result.questions.length > 4) throw new Error('At most four questions are allowed');

    const requirementPassed = result.requirement.status === 'pass';
    if (requirementPassed === (result.approach.status === 'not_reviewed')) {
        throw new Error('approach must be reviewed if and only if requirement passes');
    }
    // Missing evidence leaves the approach sound, so the code is reviewed beside
    // it. A question about the approach need not cost the author a round either:
    // the code may be reviewed while it is open.
    const codeReviewed = result.code.status === 'reviewed';
    const approachPassed = requirementPassed && ['pass', 'needs_evidence'].includes(result.approach.status);
    const approachOpen = requirementPassed && result.approach.status === 'needs_clarification';
    if (approachPassed && !codeReviewed) {
        throw new Error('code must be reviewed when the approach is sound');
    }
    if (codeReviewed && !approachPassed && !approachOpen) {
        throw new Error('code cannot be reviewed after a rejected or skipped stage');
    }
    if (!codeReviewed && result.code.findings.length) {
        throw new Error('A skipped code review cannot contain findings');
    }
    if ([result.requirement, result.approach].some(stage => stage.status === 'needs_clarification')
        && result.questions.length === 0) {
        throw new Error('needs_clarification requires a concrete question');
    }
    if (result.approach.status === 'needs_evidence' && result.questions.length === 0) {
        throw new Error('needs_evidence requires a concrete request');
    }

    for (const [index, finding] of result.code.findings.entries()) {
        const label = `code.findings[${index}]`;
        requireObject(finding, label);
        if (!SEVERITIES.includes(finding.severity)) throw new Error(`${label}.severity is invalid`);
        for (const key of ['title', 'body', 'path', 'suggestion']) requireText(finding[key], `${label}.${key}`);
        if (!Number.isSafeInteger(finding.line) || finding.line < 1) throw new Error(`${label}.line is invalid`);
        if (!['LEFT', 'RIGHT'].includes(finding.side)) throw new Error(`${label}.side is invalid`);
    }
    return result;
}

function verdict(result) {
    const stages = [result.requirement.status, result.approach.status];
    if (stages.includes('needs_changes')) return 'needs_changes';
    // Code reviewed beside an open question: a blocking finding outweighs the question.
    if (result.code.findings.some(finding => BLOCKING_SEVERITIES.includes(finding.severity))) return 'needs_changes';
    if (stages.includes('needs_clarification')) return 'needs_clarification';
    if (stages.includes('needs_evidence')) return 'needs_evidence';
    return 'pass';
}

// With zero context, every line in each hunk range is changed. Keep the new
// filename for renamed files on both sides, matching GitHub review comments.
function changedLines(diff) {
    const files = new Map();
    let oldPath;
    let newPath;
    let inHunks = false;
    const decodePath = value => {
        // Git appends a tab to ambiguous unquoted headers (e.g. spaces).
        // Literal tabs in filenames are C-quoted instead.
        const pathname = value.split('\t', 1)[0];
        const decoded = pathname.startsWith('"') ? JSON.parse(pathname) : pathname;
        return decoded === '/dev/null' ? null : decoded.replace(/^[ab]\//, '');
    };
    for (const line of diff.split('\n')) {
        if (line.startsWith('diff --git ')) {
            oldPath = newPath = null;
            inHunks = false;
        } else if (!inHunks && line.startsWith('--- ')) {
            oldPath = decodePath(line.slice(4));
        } else if (!inHunks && line.startsWith('+++ ')) {
            newPath = decodePath(line.slice(4));
        } else {
            const hunk = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/.exec(line);
            if (!hunk) continue;
            inHunks = true;
            const filename = newPath ?? oldPath;
            if (!filename) throw new Error('Diff hunk has no filename');
            const ranges = files.get(filename) ?? { LEFT: [], RIGHT: [] };
            for (const [side, start, count] of [
                ['LEFT', Number(hunk[1]), Number(hunk[2] ?? 1)],
                ['RIGHT', Number(hunk[3]), Number(hunk[4] ?? 1)],
            ]) {
                if (count) ranges[side].push([start, start + count - 1]);
            }
            files.set(filename, ranges);
        }
    }
    return files;
}

function readDiff(snapshot, workspace) {
    const options = { cwd: workspace, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 };
    const base = execFileSync('git', ['merge-base', snapshot.pull.base_sha, snapshot.pull.head_sha], options).trim();
    return execFileSync('git', [
        '-c', 'core.quotePath=false', 'diff', '--no-ext-diff', '--no-textconv', '--no-color',
        '--unified=0', '--inter-hunk-context=0', '--find-renames', base, snapshot.pull.head_sha, '--',
    ], options);
}

// Standard 3-line context diff matching GitHub's diff API, used for diffDigest fingerprinting.
function readContextDiff(snapshot, workspace) {
    const options = { cwd: workspace, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 };
    const base = execFileSync('git', ['merge-base', snapshot.pull.base_sha, snapshot.pull.head_sha], options).trim();
    return execFileSync('git', [
        '-c', 'core.quotePath=false', 'diff', '--no-ext-diff', '--no-textconv', '--no-color',
        '--unified=3', '--find-renames', base, snapshot.pull.head_sha, '--',
    ], options);
}

const LABELS = {
    en: {
        mode: 'Review mode', initial: 'initial', follow_up_context: 'follow-up after context changes',
        follow_up_commits: 'follow-up after new commits',
        requirement: 'Requirement', approach: 'Approach', code: 'Code', testing: 'Testing', questions: 'Questions',
        pass: 'Pass', needs_changes: 'Needs changes', needs_clarification: 'Needs clarification',
        needs_evidence: 'Needs evidence',
        not_reviewed: 'Not reviewed', reviewed: 'Reviewed', evidence: 'Evidence', suggestions: 'Suggestions',
        fix: 'Suggested fix', noFindings: 'No reportable code issues found.',
        notRun: 'Not run (automation; PR code execution is prohibited).',
        headline: { pass: '✅ All stages passed', needs_changes: '⚠️ Needs changes', needs_clarification: '❓ Needs clarification',
            needs_evidence: '📷 Needs a device run or a screenshot' },
        counts: items => ` (${items.join(', ')})`,
    },
    zh: {
        mode: '评审模式', initial: '首次评审', follow_up_context: '说明更新后的复评',
        follow_up_commits: '新提交后的复评',
        requirement: '需求合理性', approach: '实现方向', code: '代码实现', testing: '验证情况', questions: '待澄清问题',
        pass: '通过', needs_changes: '需要调整', needs_clarification: '需要澄清',
        needs_evidence: '需要补充验证',
        not_reviewed: '未评审', reviewed: '已评审', evidence: '依据', suggestions: '建议',
        fix: '修复建议', noFindings: '未发现可报告的代码缺陷。',
        notRun: '未运行测试（自动评审禁止执行 PR 代码）。',
        headline: { pass: '✅ 全部通过', needs_changes: '⚠️ 需要调整', needs_clarification: '❓ 需要澄清',
            needs_evidence: '📷 需要真机运行或截图' },
        counts: items => `（${items.join('，')}）`,
    },
};

function buildMeta(result, snapshot, diffId = null) {
    return {
        verdict: verdict(result),
        req: result.requirement.status,
        app: result.approach.status,
        base_ref: snapshot.pull.base_ref,
        ctx: contextId(snapshot.pull),
        diff: diffId,
    };
}

function renderReview(result, snapshot, { diffId = null, limit = null } = {}) {
    const labels = LABELS[result.language];
    const counts = SEVERITIES
        .map(severity => [severity, result.code.findings.filter(finding => finding.severity === severity).length])
        .filter(([, count]) => count)
        .map(([severity, count]) => `${count} ${severity}`);
    const headline = `**${labels.headline[verdict(result)]}**${counts.length ? labels.counts(counts) : ''}`;
    const parts = [headline, `${labels.mode}: ${labels[snapshot.mode]}`];
    for (const key of ['requirement', 'approach']) {
        const stage = result[key];
        parts.push(`**${labels[key]} — ${labels[stage.status]}**`, stage.summary);
        if (stage.evidence.length) parts.push(`**${labels.evidence}**\n\n${stage.evidence.map(item => `- ${item}`).join('\n')}`);
        if (stage.suggestions.length) parts.push(`**${labels.suggestions}**\n\n${stage.suggestions.map(item => `- ${item}`).join('\n')}`);
    }
    parts.push(`**${labels.code} — ${labels[result.code.status]}**`, result.code.summary);
    const findings = [...result.code.findings].sort((a, b) => SEVERITIES.indexOf(a.severity) - SEVERITIES.indexOf(b.severity));
    const comments = findings.map(finding => ({
        path: finding.path,
        line: finding.line,
        side: finding.side,
        body: `**[${finding.severity}] ${finding.title}**\n\n${finding.body}\n\n**${labels.fix}**\n\n${finding.suggestion}`,
    }));
    if (findings.length) {
        parts.push(findings.map(finding => `- [${finding.severity}] ${finding.title} — \`${finding.path}:${finding.line}\``).join('\n'));
    } else if (result.code.status === 'reviewed') {
        parts.push(labels.noFindings);
    }
    if (result.questions.length) parts.push(`**${labels.questions}**\n\n${result.questions.map(item => `- ${item}`).join('\n')}`);
    parts.push(`**${labels.testing}**`, labels.notRun);
    if (result.testing.length) parts.push(result.testing.map(item => `- ${item}`).join('\n'));
    if (limit) parts.push(`---\n\n${limitNoticeText(limit, result.language)}`);
    const meta = buildMeta(result, snapshot, diffId);
    parts.push(`${metaMarker(meta)}\n${marker(snapshot.input_id)}\n${SIGNATURE}`);
    return { event: 'COMMENT', commit_id: snapshot.pull.head_sha, body: parts.join('\n\n'), comments };
}

async function publishReview({
    github, context, core, env = process.env, getDiff = readDiff, getContextDiff = null,
}) {
    core.setOutput('published', 'false');
    const request = requestContext(context, env);
    const snapshot = JSON.parse(fs.readFileSync(env.REVIEW_CONTEXT_PATH, 'utf8'));
    const digest = policyDigest(env.GITHUB_WORKSPACE);
    if (snapshot.version !== VERSION || snapshot.repository !== `${request.owner}/${request.repo}`
        || snapshot.pull?.number !== request.pull_number || snapshot.policy_digest !== digest
        || inputId(snapshot.pull) !== snapshot.input_id
        || typeof snapshot.manual !== 'boolean'
        || !['initial', 'follow_up_context', 'follow_up_commits'].includes(snapshot.mode)) {
        throw new Error('Invalid or modified review context');
    }
    const staleReason = pull => {
        const ineligible = skipReason(pull);
        if (ineligible) return ineligible;
        if (pull.head?.sha !== snapshot.pull.head_sha) return 'PR head commit changed during review';
        if (pull.base?.ref !== snapshot.pull.base_ref) return 'PR target branch changed during review';
        return null;
    };
    const { data: live } = await github.rest.pulls.get(request);
    const reason = staleReason(live);
    if (reason) return skip(core, reason);
    const existingReviews = await listBotReviews(github, request, env);
    const competing = competingReviews(existingReviews, snapshot);
    const duplicate = snapshot.manual
        ? competing.length > 0
        : (hasReview(competing, snapshot) || hasSameHeadReview(competing, snapshot));
    if (duplicate) {
        return skip(core, 'these inputs have already been reviewed');
    }

    const result = validateResult(env.REVIEW_RESULT);
    if (result.code.findings.length) {
        const lines = changedLines(getDiff(snapshot, env.GITHUB_WORKSPACE));
        for (const finding of result.code.findings) {
            if (!lines.get(finding.path)?.[finding.side].some(([start, end]) => finding.line >= start && finding.line <= end)) {
                throw new Error(`Finding is not on a changed line: ${finding.path}:${finding.line} (${finding.side})`);
            }
        }
    }
    const fingerprintReader = getContextDiff || (getDiff === readDiff ? readContextDiff : getDiff);
    let diffId = null;
    try {
        diffId = diffDigest(fingerprintReader(snapshot, env.GITHUB_WORKSPACE));
    } catch (error) {
        core.warning(`Could not compute diff fingerprint: ${error.message}`);
    }
    const verdictKey = verdict(result);
    const meta = buildMeta(result, snapshot, diffId);
    const limits = reviewLimits(env);
    const limit = verdictKey === 'pass'
        ? null
        : checkLimit([{ meta }, ...existingReviews], limits);
    const payload = renderReview(result, snapshot, { diffId, limit });
    // Keep the final freshness check adjacent to the single atomic write.
    const { data: latest } = await github.rest.pulls.get(request);
    const latestReason = staleReason(latest);
    if (latestReason) return skip(core, latestReason);
    const { data: review } = await github.rest.pulls.createReview({ ...request, ...payload });
    core.setOutput('published', 'true');
    core.setOutput('review_url', review.html_url);
    core.setOutput('verdict', verdictKey);
    await syncVerdictLabel(github, request, core, latest.labels, verdictKey);
    if (limit) {
        await syncPauseLabel(github, request, core, latest.labels, true);
    } else if (verdictKey === 'pass') {
        await syncPauseLabel(github, request, core, latest.labels, false);
    }
    await core.summary.addRaw(payload.body).write();
    return review;
}

// Runs only when a review of these inputs failed. A newer run (new commits or
// retargeting) owns the label instead, so stale failures leave it alone.
async function markReviewError({ github, context, core, env = process.env }) {
    const request = requestContext(context, env);
    const snapshot = JSON.parse(fs.readFileSync(env.REVIEW_CONTEXT_PATH, 'utf8'));
    const { data: live } = await github.rest.pulls.get(request);
    if (skipReason(live)
        || live.head?.sha !== snapshot.pull.head_sha
        || live.base?.ref !== snapshot.pull.base_ref) {
        return skip(core, 'PR inputs changed since the failed review');
    }
    await syncVerdictLabel(github, request, core, live.labels, 'error');
    return { labeled: VERDICT_LABELS.error.name };
}

module.exports = {
    VERDICT_LABELS, LIMIT_LABEL, LIMIT_MARKER, inputId, contextId, baseRefDigest, diffDigest, marker, metaMarker,
    parseReviewMeta, botReviews, hasReview, hasSameHeadReview, hasCompetingReview, isReleaseBranchPull,
    listActiveReviewTargets, isAlreadyActive, checkLimit, cooldownReason, renderLimitNotice,
    discoverReviews, prepareReview, validateResult, verdict, changedLines, readDiff, readContextDiff,
    renderReview, publishReview, markReviewError,
};
