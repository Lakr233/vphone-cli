// Validates PR hygiene requirements enforced on every pull request:
//   - `## AI assistance` section is present and non-empty
//   - `## Self Agent Review Report` section is present with substantive content
//     in all three staged review subsections:
//       1) Stage 1: Requirement
//       2) Stage 2: Implementation approach
//       3) Stage 3: Code & Verification
//
// Bots (dependabot, renovate, etc.) and PRs labelled `bot-skip` are exempted.

const MIN_STAGE_CHARS = 20;

const PLACEHOLDER_ONLY = /^(?:n\/?a|none|tbd|todo|wip|pending|done|ok|pass|passed|lgtm|\.{2,}|-+|_+)$/i;

const REPORT_HEADING = /^#{2,3}\s+(?:self\s+agent\s+review\s+report|agent\s*自审报告|自审报告)\s*$/i;
const AI_ASSISTANCE_HEADING = /^#{2,3}\s+(?:ai\s+assistance|ai\s*辅助)\s*$/i;

const STAGE_RULES = [
    {
        id: 'stage1',
        label: 'Stage 1: Requirement',
        heading: /^#{3,4}\s+(?:stage\s*1(?:\s*[:：\-—(].*)?|requirement|需求合理性)\s*$/i,
        inline: /^(?:[-*]\s*)?(?:\*\*)?(?:stage\s*1(?:\s*(?:\([^)\n]+\)|[:：\-—]\s*[^:*\n]*))?|requirement|需求合理性)(?:\s*[:：\-—]\s*\*\*|\*\*\s*[:：\-—]\s*|\s*[:：\-—]\s*)(.+)$/i,
    },
    {
        id: 'stage2',
        label: 'Stage 2: Implementation approach',
        heading: /^#{3,4}\s+(?:stage\s*2(?:\s*[:：\-—(].*)?|(?:implementation\s+)?approach|实现方向)\s*$/i,
        inline: /^(?:[-*]\s*)?(?:\*\*)?(?:stage\s*2(?:\s*(?:\([^)\n]+\)|[:：\-—]\s*[^:*\n]*))?|(?:implementation\s+)?approach|实现方向)(?:\s*[:：\-—]\s*\*\*|\*\*\s*[:：\-—]\s*|\s*[:：\-—]\s*)(.+)$/i,
    },
    {
        id: 'stage3',
        label: 'Stage 3: Code & Verification',
        heading: /^#{3,4}\s+(?:stage\s*3(?:\s*[:：\-—(].*)?|code(?:\s*[&/]\s*verification)?|代码实现(?:与验证)?)\s*$/i,
        inline: /^(?:[-*]\s*)?(?:\*\*)?(?:stage\s*3(?:\s*(?:\([^)\n]+\)|[:：\-—]\s*[^:*\n]*))?|code(?:\s*[&/]\s*verification)?|代码实现(?:与验证)?)(?:\s*[:：\-—]\s*\*\*|\*\*\s*[:：\-—]\s*|\s*[:：\-—]\s*)(.+)$/i,
    },
];

function stripHtmlComments(text) {
    return String(text || '').replace(/<!--[\s\S]*?-->/g, '');
}

function headingLevel(line) {
    const match = /^(#{1,6})\s+\S/.exec(line.trim());
    return match ? match[1].length : 0;
}

// Extracts the markdown content under the first heading matching `pattern`,
// stopping at the next heading of the same or higher level (ignoring fenced code blocks).
function extractSection(body, pattern) {
    const lines = stripHtmlComments(body).replace(/\r\n/g, '\n').split('\n');
    let inFence = false;
    let sectionLevel = 0;
    let collecting = false;
    const collected = [];

    for (const rawLine of lines) {
        const trimmed = rawLine.trim();
        if (/^(?:`{3,}|~{3,})/.test(trimmed)) {
            inFence = !inFence;
            if (collecting) collected.push(rawLine);
            continue;
        }
        if (!inFence) {
            const level = headingLevel(rawLine);
            if (!collecting) {
                if (level > 0 && pattern.test(trimmed)) {
                    collecting = true;
                    sectionLevel = level;
                }
                continue;
            }
            if (level > 0 && level <= sectionLevel) {
                break;
            }
        }
        if (collecting) collected.push(rawLine);
    }

    return collecting ? collected.join('\n').trim() : null;
}

function meaningfulText(text) {
    return String(text || '')
        .replace(/[`*_~>#-]/g, ' ')
        .replace(/\s+/g, ' ')
        .trim();
}

function isSubstantive(text, minChars = MIN_STAGE_CHARS) {
    const clean = meaningfulText(text);
    if (!clean) return false;
    if (PLACEHOLDER_ONLY.test(clean)) return false;
    return clean.length >= minChars;
}

function extractStageContent(reportBody, rule) {
    const byHeading = extractSection(reportBody, rule.heading);
    if (byHeading !== null) return byHeading;

    // Also allow compact bullet/bold format like "- **Stage 1 (Requirement):** ..."
    const lines = String(reportBody || '').replace(/\r\n/g, '\n').split('\n');
    let inFence = false;
    for (let i = 0; i < lines.length; i++) {
        const trimmed = lines[i].trim();
        if (/^(?:`{3,}|~{3,})/.test(trimmed)) {
            inFence = !inFence;
            continue;
        }
        if (inFence) continue;
        const match = rule.inline.exec(trimmed);
        if (!match) continue;
        const parts = [match[1].trim()];
        for (let j = i + 1; j < lines.length; j++) {
            const nextTrimmed = lines[j].trim();
            if (!nextTrimmed) break;
            if (headingLevel(nextTrimmed) > 0) break;
            if (STAGE_RULES.some(other => other.inline.test(nextTrimmed))) break;
            parts.push(nextTrimmed);
        }
        return parts.join('\n').trim();
    }
    return null;
}

function isBotAuthor(user) {
    return user?.type === 'Bot' || Boolean(user?.login && user.login.endsWith('[bot]'));
}

function shouldSkipPull(pull) {
    if (!pull) return 'missing pull request payload';
    if (isBotAuthor(pull.user)) return 'PR author is a bot';
    if (pull.labels?.some(label => (typeof label === 'string' ? label : label.name) === 'bot-skip')) {
        return 'PR has bot-skip label';
    }
    return null;
}

function validatePullBody(body) {
    const errors = [];
    const text = String(body || '');

    const aiSection = extractSection(text, AI_ASSISTANCE_HEADING);
    if (aiSection === null) {
        errors.push('Missing `## AI assistance` section (state harness and model, `unknown`, or `None`).');
    } else if (!meaningfulText(aiSection)) {
        errors.push('`## AI assistance` section is empty (state harness and model, `unknown`, or `None`).');
    }

    const reportSection = extractSection(text, REPORT_HEADING);
    if (reportSection === null) {
        errors.push(
            'Missing `## Self Agent Review Report` section. Every PR must include a staged self-review covering Stage 1 (Requirement), Stage 2 (Implementation approach), and Stage 3 (Code & Verification). See `.github/pull_request_template.md`.',
        );
        return { ok: false, errors };
    }

    for (const rule of STAGE_RULES) {
        const content = extractStageContent(reportSection, rule);
        if (content === null) {
            errors.push(
                `Missing \`### ${rule.label}\` subsection inside \`## Self Agent Review Report\`.`,
            );
        } else if (!isSubstantive(content)) {
            errors.push(
                `\`${rule.label}\` inside \`## Self Agent Review Report\` needs concrete review findings (at least ${MIN_STAGE_CHARS} non-placeholder characters).`,
            );
        }
    }

    return { ok: errors.length === 0, errors };
}

async function checkPullHygiene({ github, context, core, env = process.env }) {
    const pullNumber = context.payload?.pull_request?.number
        || (env.PR_NUMBER ? Number(env.PR_NUMBER) : null);
    if (!pullNumber || !Number.isSafeInteger(pullNumber) || pullNumber <= 0) {
        core.info('No pull request in context; skipping PR description hygiene check.');
        return { skipped: true };
    }

    const { data: pull } = await github.rest.pulls.get({
        ...context.repo,
        pull_number: pullNumber,
    });
    const skip = shouldSkipPull(pull);
    if (skip) {
        core.info(`Skipping PR description hygiene check: ${skip}.`);
        return { skipped: true, reason: skip };
    }

    const result = validatePullBody(pull.body);
    if (!result.ok) {
        for (const message of result.errors) {
            core.error(message);
        }
        core.setFailed(
            `PR #${pullNumber} failed Self Agent Review Report hygiene (${result.errors.length} issue(s)). Fill in all sections from .github/pull_request_template.md.`,
        );
        return { ok: false, errors: result.errors };
    }

    core.info(`PR #${pullNumber} passed Self Agent Review Report hygiene check.`);
    return { ok: true, errors: [] };
}

module.exports = {
    MIN_STAGE_CHARS,
    stripHtmlComments,
    extractSection,
    validatePullBody,
    shouldSkipPull,
    checkPullHygiene,
};
