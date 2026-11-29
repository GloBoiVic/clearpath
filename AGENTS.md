# Clearpath

A personal macOS menu-bar app that blocks adult websites on Victor's own Mac, with no spyware. It is moving from DNS filtering to browser automation in Safari, Chrome and Brave, which changes nothing in the Mac's networking (Victor, 2026-11-29).

This project uses Victor-kit (`victor-kit` plugin for Claude Code and Codex). Its skills carry the workflow below; this file holds the project's own rules.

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
- Use `victor-kit:vk-plan` to plan substantial work.
- Use `victor-kit:vk-ship` to implement and deliver changes.
- Keep GitHub issues and pull requests accurate. Put out-of-scope problems in a new issue instead of widening the change.
- Record consequential decisions in the relevant pull request, with the `decision` label, and in the governing documentation.
- The goal is to finish Clearpath and use it. The pull request is the record: no planning documents, status files, new milestones or a standing lead role.
- Partner accountability is frozen until the real-world trial succeeds (Victor, 2026-11-29).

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
- Python code runs on Python 3.9+, with dependencies pinned in `requirements.txt`.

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

Also ask Victor in chat first, every time. An approval covers only the action it names.

- **Victor's own Mac.** Installing, launching or changing anything on it beyond this repository's own build and Verification commands: apps such as Clearpath itself, login items, privacy permissions such as Automation, configuration profiles, system extensions, certificates, browser settings or policies, DNS or network settings, and any command with `sudo`.
- **Acting for Victor.** Sending anything on his behalf, and logging in to or changing any account.
- **Victor's real data.** Using his real data or personal records, including his own block list. Use synthetic data.
- **Disposable VMs.** Each VM run needs an approved plan. The approval covers that run's guest `sudo` and deleting its clone. Allowing a permission dialog in the guest is its own yes, given only by a plan that names that dialog.
- **Browsing test websites vs DNS experiments.** Inside an approved disposable-VM run, browsers may load the test websites the plan names. That is ordinary browsing, not a DNS experiment (Victor, 2026-11-29). Direct DNS infrastructure experiments always need their own approval:
  - querying a public or other non-fixture DNS server directly, as `scripts/live_smoke.py` does
  - running a resolver outside the test suite
  - changing DNS settings on any machine

  The loopback filter and fixture DNS servers that the Verification checks start are routine tests, not experiments.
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

Apply security review when required by `victor-kit:vk-security` or project-specific rules.

Changes to authorization boundaries or their enforcement require security review and explicit user approval.

**Merge policy:**
- **Agents merge** routine PRs with `gh pr merge <n> --squash --delete-branch --match-head-commit <reviewed sha>`, once CI and any required review pass on the head commit.
- **Victor merges** changes to `AGENTS.md`, `.claude/`, `.githooks/` and `.github/`, and anything that changes what Clearpath installs on, removes from or is permitted to do on a Mac.

Deliver changes through pull requests. Do not merge until applicable verification, review and authorization requirements are satisfied on the final revision.

Agents act on GitHub with the owner's credentials, so GitHub cannot tell who merged. Claude Code allows the agent merge form above without asking, so which PRs Victor merges is enforced by this instruction alone.

## Verification

Run the checks applicable to the change before declaring work complete.

<!-- prettier-ignore -->
| Command | When required | In CI |
| --- | --- | --- |
| `swift test --package-path native --scratch-path artifacts/native-build` | Every change | Yes |
| `.venv/bin/python -m unittest discover -s tests -v` | Every change | Yes |
| `.venv/bin/python -m clearpath.policy policy.example.json` | Every change | Yes |
| `swiftc -typecheck -module-cache-path artifacts/swift-module-cache scripts/check_networkextension.swift` | Every change | Yes |
| `swiftc -typecheck -parse-as-library -module-cache-path artifacts/swift-module-cache app/*.swift` | Every change | Yes |
| `gitleaks git --redact` | Every change | Yes (`scan`) |
| Run `clearpath.dns` or `clearpath.policy` on a synthetic policy in a temp folder, with a loopback fixture upstream | DNS filter or policy behavior changes | No |
| The running app in light and dark appearance, checked against `docs/DESIGN.md` | Interface changes | No: record the results in the PR |
| The real app in a disposable macOS VM (`docs/TESTING.md`) | Changes to browser automation, install, uninstall or permissions | No: record the results in the PR |

Set up once with `python3 -m venv .venv` and `.venv/bin/python -m pip install -r requirements.txt`. The DNS-era rows go when the production migration retires that code.

Verify behavior at the affected boundary: real files in temp folders, real browsers in a disposable macOS VM, the real command line and app, and loopback fixture DNS servers for the DNS filter until it is retired.

CI (`.github/workflows/ci.yml`) runs on every pull request and on pushes to `main`. The `scan` job records the tested revision and runs the secret scan. The `check` job runs the five commands above it on macOS, because the repository is public. The rows CI doesn't run are recorded in the PR.

Report failed checks, unverified behavior and known limitations. Do not claim completion without the required evidence.
