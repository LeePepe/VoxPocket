# AGENTS.md — VoxPocket

Last-Reviewed: 2026-12-19

VoxPocket is a SwiftUI voice recording and transcription app for macOS and iOS
(default speech locale `zh-Hans`, text refinement with Apple Intelligence or a
configured provider). Every agent follows this protocol; tool-specific files (CLAUDE.md etc.) only point here.

## Read first

1. `.specify/memory/constitution.md` — non-negotiable principles (immutability, layer
   direction, concurrency, privacy of voice/text, secrets hygiene, input validation)
2. `docs/architecture/tech-context.md` — layer table: layer → paths → depends_on
3. The leaf `tech-context.md` of every layer you touch
   (`python3 .shared-ci/scripts/context/_context.py contexts <path>` after one `scripts/verify`)
4. Index: `docs/index.md` · records map: `docs/records/index.md` · feature specs: `specs/`
   (Spec Kit, `.specify/`); historical plans: `docs/plans/`

Layer map (dependencies point down only; `LokiKit`, `VoxKit`, and `AppleUITesting` are external):

```
VoxPocketApp (VoxPocket/**, VoxPocketWidget/**)   Xcode app shell, assembly, delivery
  → VoxPresentation   SwiftUI views and view models
  → VoxApplication    use cases
  → VoxInfrastructure SDK Combine/Loki bridge, persistence, platform adapters, preferences
  → VoxDomain         pure domain models, no external dependencies
  (LokiKit and VoxKit are external SwiftPM dependencies)
VoxUITesting          standalone test tooling (snapshot tests, Claude Vision UI eval)
```

Prefer small PRs focused on one goal, built from several focused commits. This is guidance,
not a gate. Fix a failure inside the failing layer while honouring that layer's `red_lines`;
a root cause elsewhere is a new task.

## Protocol

Follow `LeePepe/shared-ci@838e10a059979e6732446cb26edc95d173cc7e3a/ai/agent-protocol.md`
(https://github.com/LeePepe/shared-ci/blob/838e10a059979e6732446cb26edc95d173cc7e3a/ai/agent-protocol.md).
It must be the same SHA as the `uses:` pins in `.github/workflows/`.

Plan-Review Loop (mandatory for any implementation plan, spec or plan change; a test-only
change inside one layer with no production code change needs no plan, and its PR says so in
`Intent`):

1. Plan — a planner creates or updates the plan (`specs/` via Spec Kit, or `docs/plans/`).
2. Review — an independent reviewer reviews it immediately.
3. Revise — CRITICAL or MEDIUM findings are fixed in the plan.
4. Re-review — the reviewer reviews again without being asked.
5. Repeat until the reviewer outputs `APPROVED` with no CRITICAL finding.
6. Only then present the plan to the Owner for execution approval.

## Verify

```sh
git config core.hooksPath .githooks   # once per clone
scripts/verify            # changed layers vs origin/main + policy (what pre-push runs)
scripts/verify --all      # every layer gate + policy (what CI runs)
scripts/verify --policy   # policy only; scripts/verify --layer VoxDomain = one layer
```
- LokiKit is the SwiftPM remote dependency https://github.com/LeePepe/shared-telemetry exact `0.2.0`; tag
  `8d85333eb3c039378f116f082d0f59b0b08207a5` → `903f4b9bc01cfcfeba3ce96e13519d841781b40a` is integrity evidence.
  VoxKit is `https://github.com/LeePepe/VoxKit` exact `0.1.1`; tag `fb3a9e4f289ce6f201a3b625ae21821f8bc39020` →
  `49ac814412c47ab2c7f46cd736e8fa4640369a0d`. Local overrides via `swift package edit VoxKit --path ../VoxKit`
  or Xcode local package override must never be committed. Only `../AppleUITesting` lives next to the repository.
  `scripts/verify` runs `scripts/ci/fetch-external-deps.sh`, which checks out AppleUITesting at its pinned SHA when
  missing. `scripts/verify` needs Python 3.11+ first on `PATH`.
- `pre-commit` keeps the fast staged-layer build/test plus docs map/freshness checks.
- 6DQ local verification (`scripts/verify`, `pre-commit`, `pre-push`) runs only fast, zero-popup
  logic tests (`mode: both`); GUI/OCR rendering targets, app-shell GUI/remote probes (`mode: ci`),
  and `xcodebuild` run in required PR CI (`VERIFY_MODE=ci`) or locally with `RUN_HEAVY=1`.
- Never `--no-verify`, never weaken or skip tests, never edit policy/gates to pass.

## Required checks

`scripts/rulesets/main-protection.json` defines these target checks:
- `quality / aggregate`
- `codex-review-target / codex-review`
- `SPM VoxDomain`
- `SPM VoxInfrastructure`
- `SPM VoxApplication`
- `SPM VoxPresentation`
- `SPM VoxUITesting`
- `App unit tests`
- `App unit tests (iOS)`
- `App target`
- `Lint & policy`

The ruleset requires no code-owner review or approving reviews, dismisses stale reviews on push,
and requires an up-to-date branch (`strict`, Owner decision 2026-10-15), so PR CI tests exactly
what lands on `main`; after merge is CD. `quality / aggregate`
fails unless every lane passed on the PR head SHA (and the PR body is complete), and stale
reviews are dismissed on push, so evidence is always for the head being merged.
`codex-review-target / codex-review` replaced the legacy context, which the workflow still
emits but does not require. `iOS simulator` and `kimi-review` run on every PR and are advisory.

## Red lines

- Privacy (constitution IV): recorded audio, transcripts and refined text never go into
  logs or telemetry payloads (metrics only: durations, counts, source labels, session IDs),
  and never leave the app / paired-Watch / bundled-Keyboard-Extension App Group sandbox
  (`Application Support/VoxPocket/` or transient purged `group.com.leepepe.voxpocket` IPC).
- Secrets (constitution V): no keys or tokens in source. Keys come from environment
  variables. Azure model credentials may come from the runtime-only sandbox file
  `config.private.json` (owner-only 0600, excluded from backups, Git and app bundles,
  contents and decoder errors never logged); only the empty `config.example.json` template
  is committed. Read `docs/architecture/private-model-config.md` before touching it.
- No Microsoft/Azure resource identifiers, real endpoints, tenant IDs or other
  project-specific non-public values in Git (code, tests, fixtures, docs). Use synthetic
  `example-*` values; real values stay in gitignored local files with a committed template.
- Delivery: `.github/workflows/local-install.yml` installs `main` to `/Applications/VoxPocket.app`
  on merge; `.github/workflows/testflight.yml` runs every 12h (01:17/13:17 Asia/Shanghai) for
  `macos` and supports manual `workflow_dispatch` for `macos` or `ios` (Owner decision 2026-11-09).
  Agents do not manually upload or sign in to App Store Connect; the Owner verifies TestFlight.
- Platforms: macOS and iOS build/test in CI and release via TestFlight (`testflight.yml`).
- `VoxPocket/project.yml` (XcodeGen) is the source of truth for the Xcode project.
- Changes to `.github/**`, hooks, `scripts/verify`, rulesets, tech-context or AGENTS/
  constitution are important PRs.
- No personal account names, credential-profile paths or local home paths in the repo.

The constitution's 2026-10-16 `loki02v1` amendment records the sole approved
repository-contract deviation; it creates no broader exception.

## Dependencies

- `shared-ci` `838e10a059979e6732446cb26edc95d173cc7e3a` — https://github.com/LeePepe/shared-ci/blob/838e10a059979e6732446cb26edc95d173cc7e3a/ai/
- `shared-telemetry` `0.2.0` (`LokiKit`, tag `v0.2.0` `8d85333eb3c039378f116f082d0f59b0b08207a5` → `903f4b9bc01cfcfeba3ce96e13519d841781b40a`, guarded in `scripts/ci/fetch-external-deps.sh`) — https://github.com/LeePepe/shared-telemetry/tree/0.2.0/ai/ (https://github.com/LeePepe/shared-telemetry/blob/v0.2.0/ai/)
- `VoxKit` `0.1.1` (tag `0.1.1` `fb3a9e4f289ce6f201a3b625ae21821f8bc39020` → `49ac814412c47ab2c7f46cd736e8fa4640369a0d`, guarded in `scripts/ci/fetch-external-deps.sh`) — https://github.com/LeePepe/VoxKit/blob/0.1.1/ai/
- AppleUITesting at `e6be2fcdf83341a9f3000a4cc489237655461a07` (`scripts/ci/fetch-external-deps.sh`).

## Delivery

- One task → one branch + worktree → one PR using `.github/pull_request_template.md`.
- Done = required checks green on the PR head SHA; a new push invalidates old evidence.
- Enable auto-merge when a non-Draft PR opens. PR Manager follows it through merged-state
  readback with the GitHub App identity once required checks and AI review pass on the exact
  head; no GITHUB_TOKEN auto-merge. Owner or code-owner approval is not a merge prerequisite.
  Important paths (`.github/**`, policy/schemas/gates, AGENTS.md, constitution, dependency pins)
  still require content review (e.g. pins stay full SHAs and consistent with the protocol pointer).
- Code tasks report the commit, verification and PR. For an authorized TestFlight run,
  report version/build number, run link and distribution warnings. Keep existing local
  artifacts; do not clean them up automatically.
