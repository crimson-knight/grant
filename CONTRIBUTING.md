# Contributing to Grant

## Code review

Every pull request, including the maintainers' own, is reviewed by a fresh agent or person who did not write it.
The criteria are Amber's, pinned to one commit: [code review](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/.claude/skills/code-review/SKILL.md), [re-review](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/.claude/skills/re-review/SKILL.md), [pre-review](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/.claude/skills/pre-review/SKILL.md), the [rules](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/docs/contributing/review_rules.yml) and the [severity lists](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/.github/CONTRIBUTING.md#how-review-works).
Here the base branch is `main`, and a check that needs a file this repository lacks (SECURITY.md, MAINTAINERS.md, a pull request template) is N/A with that reason.
The author runs the pre-review before asking for review. After new commits, the change gets a re-review.
A review ends with `Verdict: MAJOR: <n>, MINOR: <n> (head <full SHA>)`. A pull request merges at MAJOR: 0, on the head the review names.

## Lint

amber-lsp is Grant's linter, and every pull request must be **amber-lsp lint clean**. The `amber-lsp lint` job in `.github/workflows/spec.yml` builds amber-lsp from `amberframework/amber_cli` at the commit pinned there and runs two checks; both are required:

- **Changed lines.** `amber-lsp check --since origin/main` fails on any finding on a line the pull request adds or changes, with every rule blocking.
- **Whole repository against the baseline.** `amber-lsp check --all` may report only the blocking findings listed in `.amber-lsp-baseline.json` (a count per file and rule). A finding beyond the baseline fails. A count below the baseline also fails until the baseline is lowered, and a rule's total in the baseline may not rise above the base branch's, so the baseline only shrinks. `spec/scripts/amber_lsp_baseline_spec.cr` proves that one new finding fails the check.

Run both before asking for review, with an `amber-lsp` built at the pinned commit (`crystal-alpha build src/amber_lsp.cr -o bin/amber-lsp` in an `amber_cli` checkout):

```sh
CARRIED_IN="--carried-in src/grant/drivers --carried-in spec/grant/drivers/pg/upstream --carried-in spec/grant/drivers/sqlite3/upstream"
amber-lsp check --since origin/main $CARRIED_IN
amber-lsp check --all $CARRIED_IN --format json --advisory > /tmp/amber-lsp-all.json
crystal-alpha run scripts/check_amber_lsp_baseline.cr -- check /tmp/amber-lsp-all.json .amber-lsp-baseline.json .amber-lsp-baseline.json <pinned amber_cli commit>
```

When a change fixes findings, lower the baseline in the same pull request and commit it:

```sh
crystal-alpha run scripts/check_amber_lsp_baseline.cr -- write /tmp/amber-lsp-all.json .amber-lsp-baseline.json <pinned amber_cli commit>
```

Moving the amber-lsp pin regenerates the baseline the same way, in the pull request that moves it. The `--carried-in` paths hold code copied from upstream drivers; amber-lsp checks them only for swallowed rescues, unchecked casts, unsynchronized class variables and disabled certificate verification.
