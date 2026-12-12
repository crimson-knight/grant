# Contributing to Grant

Thank you for helping. Grant is part of the [Amber](https://github.com/amberframework/amber) family and follows Amber's contributor process, the same steps for people and for coding agents. Work targets the `main` branch. Follow the [Code of Conduct](.github/CODE_OF_CONDUCT.md).

## The steps

1. **Start from an issue.** Search open and closed issues and pull requests first. If none fits, [open one](https://github.com/crimson-knight/grant/issues/new/choose) in the shape its form asks for, and wait for a maintainer to confirm it before you write code. A typo or a broken link needs no issue.
2. **Read it all.** Read the issue, every comment on it, and its linked pull requests. If someone has claimed it, or an open pull request already fixes it, pick another issue or ask whether they want help.
3. **Claim it.** Comment `/claim` on a line of its own. A workflow assigns you and adds the `claimed` label. Comment `/release` on a line of its own when you stop, so someone else can take it.
4. **Build it small.** One issue, one branch, one pull request. Write the spec that fails first, then the change that makes it pass. [Running the specs](README.md#running-the-specs) in the README starts the databases the specs need.
5. **Open the pull request.** Fill in the template and write `Closes #N` (or `Part of #N` when the issue has more items) in the description. The check named *Pull request links an issue its author claimed* runs on every pull request and fails without that link. For a typo or a broken link, write `No issue: fix a typo` with at least three words after the colon instead. The check validates syntax. A maintainer must review each exemption, including the one-time rollout of this workflow.
6. **Review.** A fresh reviewer, a person or an agent that did not write the change, reviews every pull request, using the [pinned review criteria](#code-review). A pull request merges when its review has no MAJOR finding on the head it names.

## Checks that run on every pull request

| Check | What it does |
|---|---|
| CI | Runs the formatter, the build and the specs. |
| Pull request links an issue its author claimed | Reads the description. The linked issue must be open, carry the `claimed` label and be assigned to the author. |

## How claims work

- `/claim` assigns you and adds the `claimed` label, when nobody holds the issue.
- `/release` gives the claim up (the holder or a maintainer).
- A claimed issue stays with its holder. To help, ask on the issue.

## Pins and checksums

Every dependency, tool and action is pinned to an exact version and checked against a hash. A workflow action is pinned by its full commit SHA, with the version in a comment.

## Questions

Ask in [Discord](https://discord.gg/vwvP5zakSn) or [Discussions](https://github.com/amberframework/amber/discussions). Security problems go to [private vulnerability reporting](https://github.com/crimson-knight/grant/security/advisories/new), never to a public issue.

## Code review

Every pull request, including the maintainers' own, is reviewed by a fresh agent or person who did not write it.
The criteria are Amber's, pinned to one commit: [code review](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/.claude/skills/code-review/SKILL.md), [re-review](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/.claude/skills/re-review/SKILL.md), [pre-review](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/.claude/skills/pre-review/SKILL.md), the [rules](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/docs/contributing/review_rules.yml) and the [severity lists](https://github.com/amberframework/amber/blob/725fee201f1b3d78b8336db44ea36b5a20e7c077/.github/CONTRIBUTING.md#how-review-works).
Here the base branch is `main`, and a check that needs a file this repository lacks (MAINTAINERS.md) is N/A with that reason.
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

## Pull request inputs

Under `## Issue`, write `Closes #N` or `Part of #N` for each of up to ten distinct issues in this repository. For a typo or broken link, use `No issue:` followed by at least three words on the same line. A reason never overrides a linked issue in that section. Dependabot is exempt.

Use one command per comment. Retry `/claim` if assignment succeeds but the label is missing. A holder's `/release` removes only their assignment. A maintainer with write access who is not a holder can release all assignments. Retry an interrupted release with `/release`.

Run `node --test .github/contributor.test.cjs` from the repository root with Node.js and Ruby to exercise both workflow scripts against simulated GitHub responses.
