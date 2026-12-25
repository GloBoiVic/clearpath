# Clearpath

A personal macOS menu-bar app that blocks adult websites on its owner's own Mac, with no spyware. It blocks through browser automation in Safari, Chrome, Brave, Edge and Vivaldi, which changes nothing in the Mac's networking.

**The owner** is the person who owns this repository and runs Clearpath on their own Mac. Every approval in this file comes from the owner in chat.

This file holds the project's rules.

## Project Context

Read the documentation relevant to your task before making changes.

<!-- prettier-ignore -->
| Document | Purpose |
| --- | --- |
| `README.md` | Project overview, architecture and setup |
| `docs/BRIEF.md` | Product requirements, scope and direction |
| `docs/DESIGN.md` | Tokens, components and screens; UI changes follow it |
| `docs/ARCHITECTURE.md` | How Clearpath works and why |
| `docs/TESTING.md` | The disposable-VM procedure for anything that touches a Mac's browsers, permissions or settings |

When documentation and implementation disagree, investigate the discrepancy. Correct outdated documentation without silently changing established requirements.

## Development Workflow

- Work from an agreed goal or GitHub issue.
- Agree on the goal, the scope and what "done" looks like before substantial work. Approval to investigate, or approval of a design, is not by itself approval to build.
- Before building a new screen, a redesign or another major interface change, show the owner a rendered mockup and get their approval. Before delivery, compare the running interface with the approved mockup and record the result in the pull request. A material deviation needs approval too.
- Work on a separate branch from an up-to-date `main`, in its own worktree when another session is active. Never change or discard another session's work. Bring in a newer `main` by merging; never rebase or force-push a pushed branch.
- CI's result for the head commit is the record for the checks it runs. Run and record the others. When the base moves, run CI again.
- The session that wrote a change never reviews it. A reviewer is a fresh read-only session that reads the whole change, the request and the raw check output, and does not run the project's code. Fix blocking findings and have the final commit reviewed. If a required review cannot be had, stop and report it.
- The pull request records decisions, verification, review verdicts with the commit each covers, and known risks. Pin the merge to the reviewed commit.
- Keep GitHub issues and pull requests accurate. Put out-of-scope problems in a new issue instead of widening the change.
- Record consequential decisions in the relevant pull request, with the `decision` label, and state the resulting rule in the governing documentation. The pull request is the record of who decided and when: docs and code don't name who made a decision or when. Attribution and license notices stay.

## Engineering Standards

- Follow established project architecture and conventions.
- Implement the smallest complete solution.
- Prefer clear, maintainable code over unnecessary abstractions.
- Handle errors explicitly. Do not silently ignore failures.
- Add dependencies only when justified.
- Write tests for new or changed behavior.
- Reproduce defects with a failing test before fixing them where practical.
- Never weaken tests to make checks pass.
- Use synthetic data and disposable environments for testing. Tests never send names to an outside DNS server.
- Never hide a failure by weakening an assertion, changing a contract or replacing a real integration with a mock.
- Unknown, stale or contradictory state fails closed.
- Update documentation affected by the change.

macOS:

- Swift with SwiftUI or AppKit and Swift Package Manager. Separate testable logic from interface code.
- Prefer native controls and platform conventions, request only necessary system permissions, handle denied or unavailable permissions gracefully, and avoid unnecessary background processes and system integrations.
- Keep a consistent bundle identity and installation behavior, and preserve existing data through tested migrations.
- Show protection honestly: when the app can't confirm protection, it says it isn't protected.
- Visited URLs stay in memory for one scan: never stored, logged or sent, and never placed in the block page.
- Python code (the partner service) runs on Python 3.9+ with the standard library only.

## Authorization

Routine engineering work within the approved scope is authorized.

Explicit approval is required for:

- Material changes to product scope, behavior or consequential risk.
- Spending money or making external commitments.
- Accessing or modifying credentials and protected accounts outside established authorization.
- Using personal, production or otherwise protected data outside established authorization.
- Destructive operations on non-disposable resources.
- Discarding or overwriting another user's or agent's work.
- Force-pushing or rewriting shared Git history.
- Creating or publishing repositories, or adding or changing remote destinations.
- Changing repository visibility or access permissions.
- Weakening, bypassing or expanding security controls.

Also ask the owner in chat first, every time. An approval covers only the action it names.

- **The owner's Mac.** Installing, launching or changing anything on it beyond this repository's own build and Verification commands: apps such as Clearpath itself, login items, privacy permissions such as Automation, configuration profiles, system extensions, certificates, browser settings or policies, DNS or network settings, and any command with `sudo`.
- **Acting for the owner.** Sending anything on their behalf, and logging in to or changing any account.
- **The owner's real data.** Using their real data or personal records, including their own block list. Use synthetic data.
- **Disposable VMs.** Each VM run needs an approved plan. The approval covers that run's guest `sudo` and deleting its clone. Allowing a permission dialog in the guest is its own yes, given only by a plan that names that dialog.
- **Browsing test websites vs DNS experiments.** Inside an approved disposable-VM run, browsers may load the test websites the plan names. That is ordinary browsing, not a DNS experiment. Direct DNS infrastructure experiments always need their own approval:
  - querying a public or other non-fixture DNS server directly
  - running a resolver
  - changing DNS settings on any machine
- **Guards.** Changing `.githooks/`, `.claude/settings.json`, the workflows or the GitHub ruleset on `main`, even temporarily. That includes `--no-verify` and changing `core.hooksPath`.

When the state that decides whether something is safe or authorized is unknown or contradictory (unclear ownership of work, a check that can't run, conflicting instructions, an unexpected remote or credential), stop, treat the action as not authorized and report what is unclear.

## Review and Merge

**Independent review required for:**
- system permissions and entitlements (Automation)
- signing, installation and uninstall
- persistent data formats and migrations
- background processes and login items
- browser and other system integrations
- network access, accounts and outside input
- build and install scripts

Independent review is also required for material changes to governing agent instructions, permission settings, repository safeguards and verification requirements.

Apply security review when required by project-specific rules. A security review is also required when a change materially affects authentication, authorization, credentials or secrets; external services, untrusted input or code execution; sensitive data access, storage or transmission; dependencies or the software supply chain; agent capabilities, permissions or handling of untrusted instructions; or security controls and their enforcement. It names the trust boundaries that changed, checks findings against reachable code, needs the result of every required secret and dependency scan, and never prints a secret. Unresolved material findings or missing evidence block the merge, and only the owner can accept a security risk.

Changes to authorization boundaries or their enforcement require security review and explicit user approval.

**Merge policy:**
- **Agents merge** routine PRs with `gh pr merge <n> --squash --delete-branch --match-head-commit <reviewed sha>`, once CI and any required review pass on the head commit.
- **The owner merges** changes to `AGENTS.md`, `.claude/`, `.githooks/` and `.github/`, and anything that changes what Clearpath installs on, removes from or is permitted to do on a Mac.

Deliver changes through pull requests. Do not merge until applicable verification, review and authorization requirements are satisfied on the final revision.

Agents act on GitHub with the owner's credentials, so GitHub cannot tell who merged. Claude Code allows the agent merge form above without asking, so which PRs the owner merges is enforced by this instruction alone.

## Verification

Run the checks applicable to the change before declaring work complete.

<!-- prettier-ignore -->
| Command | When required | In CI |
| --- | --- | --- |
| `swift test --package-path native --scratch-path artifacts/native-build` | Every change except documentation only | Yes (`check`) |
| `.venv/bin/python -m unittest discover -s tests -v` | Every change except documentation only | Yes (`check`) |
| `./build.sh --build-only` | Every change except documentation only | Yes (`check`) |
| `gitleaks git --redact` | Every change | Yes (`scan`) |
| The running app in light and dark appearance, checked against `docs/DESIGN.md`, in the disposable VM unless the owner approves their Mac | Interface changes | No: record the results in the PR |
| The real app in a disposable macOS VM (`docs/TESTING.md` → Browser blocking in the VM) | Changes to browser automation, install, uninstall or permissions | No: record the results in the PR |

Documentation only means every changed file is in `docs/` or is a Markdown file in the top folder, as `.github/workflows/docs-only.sh` decides. Required reviews still apply.

Set up once with `python3 -m venv .venv`.

Verify behavior at the affected boundary: real files in temp folders, real browsers in a disposable macOS VM, and the real app.

CI (`.github/workflows/ci.yml`) runs on every pull request and on pushes to `main`. The `scan` job records the tested revision and runs the secret scan. The `check` job runs the first three commands on macOS, because the repository is public. It is skipped for a pull request into `main` that changes only documentation. The rows CI doesn't run are recorded in the PR.

Report failed checks, unverified behavior and known limitations. Do not claim completion without the required evidence.
