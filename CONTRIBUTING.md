# Contributing to Grant

## Code review

Every pull request, including the maintainers' own, is reviewed by a fresh agent or person who did not write it.
The criteria are Amber's, pinned to one commit: [code review](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/.claude/skills/code-review/SKILL.md), [re-review](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/.claude/skills/re-review/SKILL.md), [pre-review](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/.claude/skills/pre-review/SKILL.md), the [rules](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/docs/contributing/review_rules.yml) and the [severity lists](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/.github/CONTRIBUTING.md#how-review-works).
Here the base branch is `main`, and a check that needs a file this repository lacks (SECURITY.md, MAINTAINERS.md, a pull request template) is N/A with that reason.
The author runs the pre-review before asking for review. After new commits, the change gets a re-review.
A review ends with `Verdict: MAJOR: <n>, MINOR: <n> (head <full SHA>)`. A pull request merges at MAJOR: 0, on the head the review names.
