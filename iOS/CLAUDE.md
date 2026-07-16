# CLAUDE.md

Guidance for Claude Code when working in this repository.

## What this is

**PawJournal** — an offline-first iOS app for dog owners to journal daily activities
(meals, walks, poop, vomit, medication, mood, weight, vet visits) and analyze photos of
stool / vomit / behavior with an on-device AI pipeline that adjusts its output for the
dog's size, breed, and age.

`IOS_SPEC.md` in this directory is **the source of truth**. This file is a summary of the
decisions in it that are easy to get wrong — when the two disagree, the spec wins, and you
should fix this file.

## Build & test

The Xcode project is generated — **do not edit `PawJournal.xcodeproj` by hand**, and do not
commit it. Edit `project.yml` and regenerate:

```bash
xcodegen generate                    # after any file add/remove or target change
open PawJournal.xcodeproj
```

```bash
# Build for the simulator
xcodebuild -project PawJournal.xcodeproj -scheme PawJournal \
  -destination 'platform=iOS Simulator,name=iPhone 17' build

# Unit tests (Swift Testing)
xcodebuild -project PawJournal.xcodeproj -scheme PawJournal \
  -destination 'platform=iOS Simulator,name=iPhone 17' test

# UI tests (XCUITest) — a separate scheme on purpose: these boot a simulator and drive it at
# human speed (~2 min). Folding them into the scheme above would turn the command you run
# constantly from seconds into minutes, and the thing that gets slow gets skipped.
xcodebuild -project PawJournal.xcodeproj -scheme PawJournalUITests \
  -destination 'platform=iOS Simulator,name=iPhone 17' test
```

Screenshots are attached to the `.xcresult` with `.keepAlways`, so a failure is diagnosable
without a re-run. To look at them:

```bash
xcrun xcresulttool export attachments --path <path>.xcresult --output-path ./out
# ./out/manifest.json maps each test to its attachments' exported filenames
```

**`confirmationDialog` drops its Cancel button on iOS 26.** It renders as a bubble anchored to the
source control, and the `.cancel` role simply isn't drawn — so a destructive confirmation shows
"Delete Everything" as the only button and the way out is to somehow know that tapping the
background dismisses it. Settings' delete-all uses `.alert`, which always renders both. Caught by
screenshot; every assertion about the destructive button passed.

**Assert on the right property.** SwiftUI composes accessibility in ways that aren't obvious from
the source: a `.navigationLink` `Picker` exposes its selection as the row's **`value`**, not its
label (`Button, label: 'Size', value: 'Giant · Over 45 kg'`), and a row built from an `HStack`
folds its value into the label (`'Breed, Choose'`). Guessing costs a 2-minute run each time —
dump `app.debugDescription` as an `XCTAttachment` once and read it.

New source files land in the build automatically (the target globs `PawJournal/`), but you
still need to re-run `xcodegen generate` for Xcode to see them.

## Stack

Swift 6 strict concurrency · SwiftUI · iOS 17 minimum · SwiftData · MVVM + Repository ·
`@Observable` view models · manual DI via `AppContainer` · Swift Testing (`import Testing`).

Firebase (Auth / Firestore / Storage) is the only pre-approved third-party dependency, and
it isn't wired up yet. **Any other dependency needs the user's approval first** — ask.

## Architecture rules

These are load-bearing. Violating one is a bug even if it compiles.

- **Layering: `Features` → `Repositories` → `Persistence` / `Sync`.** Features never import
  FirebaseFirestore or touch a `ModelContext` directly. The one sanctioned exception is
  `@Query` in Timeline views, which the spec mandates for scroll performance (§4.2).
- **`AI/` is a leaf module.** It depends on `Core/Models` for nothing but plain value types.
  Pass `DogContext` across that boundary — never a `@Model` object.
- **Binary media never goes in SwiftData.** Files live at
  `Application Support/media/<assetId>.jpg`; the DB stores the filename only.
- **IDs are client-generated UUID strings.** An offline-created entry has stable identity
  before it ever reaches Firebase, and Firestore doc IDs == local IDs. There is no ID
  remapping anywhere — don't add one.
- **Deletes are soft.** Set `deletedAt`; never hard-delete a syncable row. Tombstones are
  how deletion propagates to other devices. Every repository read filters `deletedAt == nil`.
- **Models store enum raw values, not enums.** `type: String`, not `type: EntryType`. This is
  deliberate, for SwiftData migration safety. Convert at the repository boundary.
- **SwiftData is the single source of truth for the UI; Firebase is a replica.** The UI never
  awaits the network. Writes go to SwiftData + the outbox in the same transaction, and the
  user is unblocked immediately.

## Concurrency

`@Model` classes are not `Sendable` and must not cross an isolation boundary. Repositories
are `@MainActor` and operate on `mainContext` — this is intentional, since `@Query` views
need main-actor models anyway. Bulk work that shouldn't block the UI (seeding, imports) uses
a `@ModelActor` and returns **value types**, never model objects.

## Timeline performance (§4.2, acceptance criterion 1)

The Timeline must switch Day→Month→Year in **<16 ms at 10,000 entries**. That budget is met by
the *shape* of the pipeline, not by micro-optimization — don't flatten it:

    entries ──project (once, O(n))──▶ refs ──fold (once, O(n))──▶ dayBuckets ──▶ sections

A mode switch re-derives sections from `dayBuckets` alone, so it costs O(days ≈ 1,100), not
O(entries). `refs`/`dayBuckets` rebuild only when the entries or the search text change.
Re-deriving sections straight from entries would be ~30× the work for an identical answer.

Sections carry **ranges**, never materialized rows. Year mode builds 12 month rows; only the
expanded month resolves entries.

Things that measurably blew the budget, so they don't get reintroduced:

- **`Date.formatted()` / `FormatStyle` per section** — ~1,100 day sections at ~40µs each was
  44 ms on its own. Use the cached `DateFormatter`s in `TimelineGrouper.Formatters`.
- **`Calendar.dateComponents` per day bucket** — ~15µs × ~2,200 calls in Year mode was 37 ms.
  `dayOffset(from:to:)` does it with integer math instead (valid only for day-start instants).
- **`[EntryType: Int]`** — hashing while merging ~1,100 buckets. `TypeCounts` is array-backed.
- **Walking buckets twice in Year mode** — the year heat strip folds from the month strips.

**Formatting must use the same calendar the grouping used.** `Date.formatted()` silently uses
the device timezone and lands a month off under a non-local calendar. Pass `Formatters`.

**Measure perf in Release.** Debug Swift is 5–20× slower and the numbers are meaningless.
`ENABLE_TESTABILITY` is on in Release so `@testable` links — turn it off for an App Store build.
Note the current numbers come from an **x86_64 simulator on an Intel Mac**; an arm64 device is
the real target and is faster.

## Testing traps

A `ModelContext` does **not** keep its `ModelContainer` alive. A test helper that builds a
container locally and returns only the context (or a repository holding it) lets the container
deallocate on the way out, and every later fetch crashes with SIGILL — reported as
`Test crashed with signal ill`, with no hint that lifetime is the cause. Hold the container for
the test's duration; `TestEnv` in `RepositoryTests.swift` is the pattern.

When reading `xcodebuild` output, don't pipe to `head` — it closes the pipe, kills the run, and
the pipeline exits 0 as if everything passed. Redirect to a file and grep that. Likewise, a
Swift Testing suite that reports `passed` with **0 tests** is a crashed host, not a green run;
check the test count.

## The AI subsystem — read §7 before touching it

The three tiers, and why the split exists:

| Tier | Job | Where |
|---|---|---|
| 1. Vision | Photo → structured attributes (consistency, color, contents, gum color) | On-device Core ML |
| 2. Knowledge | Attributes + dog context → concerns + urgency + vet-reviewed passages | On-device rules + RAG over bundled SQLite |
| 3. Language | Rephrase tiers 1+2 into plain English | Apple Foundation Models → free-tier Gemini → template |

- **Tiers 1+2 must produce a complete, safe result on their own, offline.** Tier 3 is polish
  and is allowed to fail. Never block or hide the Analyze flow when Tier 3 is unavailable.
- **The photo never leaves the phone in v1.** Tier 1 already turned it into text; Tier 3 sends
  only structured findings + KB passages + the dog profile. The image "second opinion" path
  ships disabled behind a flag.
- **Tier 3 has a $0 budget, guaranteed structurally.** No Cloud Billing account is attached to
  the Google project, so the API *cannot* charge — a `429 RESOURCE_EXHAUSTED` is the designed
  fallback trigger, not an incident. Do not attach billing, do not "upgrade to remove limits."
- **The rules engine is authoritative and runs before the LLM.** The LLM can never lower an
  urgency the rules raised. Enforce that in code post-generation and log any disagreement.
- **Hard-coded `vetNow` red flags** (§7.9) fire regardless of model output: frank blood or
  black/tarry stool; blood, coffee-ground, or repeated vomit; unproductive retching; pale /
  white / blue gums; head-pressing; the bloat pattern; puppy <4mo with diarrhea + vomiting +
  lethargy. The Large/Giant bloat rule is non-overridable — it's the most important rule in
  the app.
- **Never claim certainty.** The word "diagnosis" must not appear in any user-facing string
  except the disclaimer. The app produces observations and triage urgency, never a diagnosis.
- Build against a **stub classifier**. Real weights need a labeled veterinary dataset that
  doesn't exist yet (§11 Q1) — don't let that block the architecture.

## The profile's age must default to "I don't know"

`DogDraft.ageBasis` defaults to `.unknown`, and that is a safety rule, not a UX preference.
Defaulting to `.dateOfBirth` opens the picker on **today**, so an untouched form reads
"Life stage: **Puppy**" and saves `ageMonths: 0` for a dog whose age was never entered — which
arms §7.9's puppy triad (diarrhea + vomiting + lethargy under 4 months) on an adult. §7.3 handles
an absent age by treating the dog as an adult and the form says so plainly; that's a stated
assumption, where a defaulted DOB is a fabricated fact the rules then act on.

This shipped and reached the screen. **The unit suite could not see it** — it's a default value,
not a code path, and every view-model test set the age explicitly. `testAFreshFormClaimsNoAge`
(UI) and `freshDraftHasNoAge` (unit) are both there to keep it from coming back.

## The dog's avatar is local-only

`MediaRepository.storeAvatar` writes the file and the row but **never enqueues an outbox item**,
unlike `attach`. §5.2 addresses media at `dogs/{dogId}/entries/{entryId}/media/{id}` — an avatar
has no entry, so there is no path to write it to, and `FirestoreMapper.dto(for:)` correctly
returns nil for it. Enqueueing it would queue an item `pushMedia` silently skips, and on delete
would ask the remote to tombstone a doc that never existed.

`Dog.avatarAssetId` still syncs (it's on `DogDTO`); a restoring device resolves it to nothing and
shows the paw placeholder — the same trade the no-Cloud-Storage decision already makes for every
other photo. `deleteAvatar` exists as a separate entry point for exactly this reason and asserts
if handed an entry photo.

## Dog context is not cosmetic

Size class, life stage, and conditions are injected into every analysis and genuinely change
the output — as **rules**, not hopeful prompting (§7.3). Puppy + diarrhea escalates for
dehydration risk. Toy/Small + not eating + vomiting escalates for hypoglycemia. Senior +
new-onset lowers the `vetSoon` threshold. `recentRelevantEntries` (last 7 days, same type) is
what makes the journal and the AI worth having in the same app: three loose stools in 24h is a
different situation from one, and the result must say so.

## Cross-platform contract

`AnalysisResult` (§7.8) is shared with the Android app and must match **byte-for-byte**.
Identical inputs to both builds must produce the same `urgency` and the same `observations`
(LLM prose may differ). Changing that schema is a two-platform change — flag it, don't do it
unilaterally.

## Seed data

Debug builds seed three dogs × 500 entries on first launch if the store is empty
(`AppContainer.seedIfEmpty`). The three profiles deliberately span the size and life-stage
range — a Toy puppy, a Large adult, a Giant senior with pancreatitis — because those fields
drive the AI rules, and a seed set of three medium adults would hide every context bug.

Seed data never fabricates a §7.9 red flag. A developer who opens the app to a hard `vetNow`
on fake data learns to ignore `vetNow`. The generator is seeded (`SeedableRandom`, SplitMix64)
so perf runs are comparable; pass `entriesPerDog: 10_000` for the §4.2 performance target.

## Current state

**M1 (Foundation)**: SwiftData stack, models, repositories, design system, seed generator.

**M2 (Timeline)**: the Day/Month/Year grouped screen — pinned segmented control, sticky
headers, collapsible sections, count badges, summary chips, heat strips, search, per-mode empty
states, dog switcher. Pull-to-refresh calls `TimelineViewModel.sync()`, which is an honest
no-op until M4 wires the sync engine.

**M3 (Composer + Entry Detail)**: full composer (all types, type-specific fields, editable
timestamp, notes, tags, gallery photo attach), quick-add bar, Entry Detail with zoomable photos
and edit / soft-delete / share-as-text.

**M4 (Sync)**: the whole of §6 — outbox drain with coalescing, backoff, conflict resolution,
§5.2 mapping, pull with per-collection watermarks — **built against a fake remote**. See below.

**M5 (Camera + Quality Gate)**: custom AVFoundation capture (macro focus, tap to focus + lock
exposure, torch, 3-frame burst → sharpest), framing overlay with subject-specific guidance, and
the blur/exposure quality gate — applied to the gallery path too, as §7.4 requires.

**M6 (AI Tiers 1 & 2)**: `AnalysisResult` (§7.8), attribute types + stub classifier, §7.9's red
flags, §7.3's context rules, the KB + retrieval, the template renderer, `AIAnalysis` persistence,
and the result card. Acceptance criteria 4, 6, and 7 pass.

**M7 (AI Tier 3, $0)**: `LLMRunner`, the real `AppleFoundationRunner` (rung 1), the cloud seam
(rung 2), `ModelManager`'s ladder, the prompt + JSON validation + one repair retry, the per-user
cap, and the card's quota notice. Acceptance criteria 9, 10, and 11 pass.

**Analyze flow (post-M7)**: `AnalyzeView` + `AnalyzeViewModel` + `CloudConsentSheet`, reachable
from §4.3's "Analyze with AI" button on the poop/vomit/behavior composers and from Entry Detail.
M6 and M7 were complete but **inert** until this — everything downstream of a tap existed; the tap
didn't. Verified on screen against a real photo.

**§4.1 (Dog Profile)**: create/edit dog, searchable breed list, weight-suggested size class,
DOB / approximate-age / unknown, condition + medication chips, local avatar photo. Reachable from
the Timeline's empty state and the dog switcher's Add / Edit items.

This is out of milestone order because **the app had no way to add a dog**. §4.1 was never built:
`DogRepository.create` existed and was fully sync-wired, but its only callers were
`seedIfEmpty` and a SwiftUI preview, so every milestone from M1 on ran on seeded dogs. A Release
build opened on "No dogs yet" with no button — a dead end. Nothing caught it because the unit
suite creates dogs through the repository, which is exactly the layer that worked.

**M8 (part)**: the `RootView` TabView shell, Settings (§4.6) — account status, sync state, the AI
screen, delete-all-data — and `DataEraser`.

Still open in M8: **Insights** (§4.5), **Units** (metric/imperial — everything is stored in kg and
the display layer converts, so it's a cross-cutting change, not a toggle), **Export**
(JSON + CSV + media zip, listed in Settings as "Coming soon"), **Notifications** (§4.6 names it;
no infra exists), and **Sign in with Apple**.

**Sign in with Apple is blocked outside the code.** It needs the capability's entitlement, which
is tied to an Apple Developer team, and `project.yml` has `DEVELOPMENT_TEAM: ""`. Settings says
"Not available yet" rather than shipping a button that can't work.

Two notes on the flow:

- **The composer's Analyze button saves first**, deliberately: an `AIAnalysis` cites a
  `mediaAssetId`, and the composer stages photos in memory until save (M3), so there'd be nothing
  to attach to. The footer says so rather than surprising the user with an implicit save.
- **`AnalyzeView` takes its `AppContainer` explicitly rather than from `@Environment`.** A sheet
  only inherits the environment of the view it's attached to; attach it above where
  `.environment(container)` was applied and it traps at runtime. The caller already has the
  container to build the view model, so injecting it removes the failure mode.

## Tier 3's safety design — don't undo these

- **`TierThreeEnhancer` takes a finished result and returns one with better prose.** It cannot
  produce a result on its own, and every failure path returns its input untouched. That's what
  makes criteria 9/10/11 true *by construction*: they all reduce to "`enhance` returned its
  input". **If a change makes Tier 3 load-bearing, it's wrong.**
- **`AnalysisResult.clamped(toAtLeast:)` is §7.9's "the LLM can never lower an urgency the rules
  raised."** The floor is the pre-enhancement urgency, it's applied last, and disagreements are
  logged. A model may *raise* urgency, never lower it.
- **Tier 3 rewrites `urgencyReason` and concern `why` text. Nothing else.** `observations`,
  `sources`, `suggestedActions`, `watchFor`, `contextApplied`, and `urgency` come from the
  classifier and the vet-cited KB. `LLMProse` gives the model no field to supply them, and
  concerns are matched by title so an invented one is dropped — an unrecognized title is what
  invention looks like.
- **`TierThreePrompt.build` has no image parameter.** That's how §7.1's "the photo never leaves
  the phone in v1" survives a refactor: adding one is a visible change to a signature. §7.5's
  "second opinion" path is deliberately *not* plumbed through as a disabled argument.
- The dog's **name is not sent**. Breed is (clinically relevant); the name is identifying data
  going to a third party whose free-tier terms allow training on it, for warmer prose and no
  clinical gain.

## Rung 2 is not implemented (no Firebase)

Rung 1 (`AppleFoundationRunner`) is **real** — the FoundationModels framework is in the iOS 26.1
SDK, gated `@available(iOS 26, *)` against the iOS 17 deployment target. Rung 2 needs Firebase AI
Logic + App Check + Firestore counters, i.e. the project M4 established doesn't exist.
`UnavailableCloudRunner` reports unavailable and the ladder glides to the template — which is
exactly what §7.5 says should happen when a rung isn't there.

`CloudLLMRunner` is written and tested against a fake transport; wiring it up means conforming
`CloudLLMTransport` and swapping it into `AppContainer`. The checklist is in
`CloudLLMRunner.swift`. **The one rule: never attach a billing account.** That absence *is* the
$0 guarantee (§7.5, criterion 12) — a `429` is the designed fallback trigger, not an incident to
fix by paying.

`DisabledKillSwitch` defaults to **disabled**, deliberately: with no Firestore counter and no App
Check, a permissive default would be a switch saying "go" with nothing guarding the door.

## Two things M7 could not fully deliver

- **`AppleFoundationRunner` has never generated a token, and it reports otherwise.** Measured on
  this machine (x86_64 simulator, Intel Mac, Xcode 26.1): `SystemLanguageModel.availability` is
  **`.available`** — an earlier note here said `.deviceNotEligible`, which is stale — so
  `isAvailable` is `true`, `currentRung()` is `.onDevice`, and `generate` then throws
  `GenerationError -1` on every call.

  The ladder handles it by design (`availableRunners()` returns a list, the enhancer walks it,
  this rung throws, the template answers). **Settings → AI does not**: it reports `currentRung()`,
  so the screen claims "On-device (private, unlimited)" while the template writes every word, and
  §7.7's "hide the cloud controls on the on-device rung" then leaves the user no way to opt into
  the cloud. This is not simulator-only — Apple Intelligence's guardrails refuse blood and vomit
  on real hardware, which is this app's subject matter, and produce the same available-but-refuses
  shape. Open question for the product owner, deliberately not resolved unilaterally: should the
  rung label reflect *proven* capability rather than advertised availability?
- **`LocalUsageCounter` is not the server-authoritative counter §7.5 asks for.** It defeats the
  specific attack criterion 11 names — the UTC day never moves backwards, so a rolled-back clock
  restores nothing, and jumping forward burns the skipped days — but a reinstall still resets it.
  Only the Firestore counter closes that, and it needs the uid.

## M6's three placeholders

Each is a **missing external input**, not a missing design. All the code around them is real.

- **The classifier is a stub** (`StubClassifier`), per §9's explicit instruction. It returns fixed
  outputs and never looks at pixels — deliberately, so nothing downstream is flaky or secretly
  dependent on a fake. Its defaults describe a *healthy* result, the same discipline
  `SeedDataGenerator` follows: a developer who opens the app to a hard `vetNow` on stub data
  learns to ignore `vetNow`. Real weights need §11 Q1's dataset.
- **The KB content is cited but not vet-reviewed.** Every passage in `knowledge.json` names a
  real, checkable source and the card displays it (§7.6) — but citing a source is not the same
  as a veterinary professional having reviewed the wording, and §7.6 asks for the latter. Treat
  it as a scaffold that proves retrieval, not as shippable clinical content.
- **The gate's thresholds** (M5) are still untuned.

## Two deliberate deviations in Tier 2

Both are flagged in `KnowledgeBase.swift`, and both are seams, not shortcuts:

- **The KB is bundled JSON, not `knowledge.sqlite`.** §7.6 specifies SQLite with an `embedding`
  column. That schema is right for hundreds of passages from a build-time pipeline; we have ~22
  and no pipeline. `KnowledgeStore` is a protocol so the swap is one conformance. Do it when the
  KB outgrows memory — not before.
- **Retrieval ranks by attribute-match specificity, not cosine over embeddings.** §7.6's sentence
  encoder doesn't exist yet (same reason as the classifier). The **attribute prefilter §7.6 calls
  for is real**; only the ranking differs, and faking a similarity score would have been worse
  than not having one. Ranking is deterministic and ties break on `id`, because Android has to
  retrieve the same passages in the same order (criterion 8).

## The KB's `attributes` field is a safety control, not metadata

**A passage with `attributes: {}` matches every finding** for its subject/size/life-stage. Four
passages shipped that way, and the result reached the screen: a photo of a *healthy* stool from a
Large dog came back `vetNow` with "Bloat (GDV) — a surgical emergency" listed as a concern, and
`general-parvo-consideration` (also `vetNow`, life stage `puppy`) fired on **any photo of any
puppy**. A false bloat alarm on normal poop is not a harmless over-call — it is exactly how
§7.9's `vetNow` gets trained out of a user.

Two independent defences now, and both should stay:

1. **`attributes` must describe the finding.** If a passage applies to "any large dog" rather
   than to something in the photo, it is background, not a concern.
2. **`OnDeviceAnalysisEngine` only lets attribute-matched passages set urgency** (`describing`).
   Contextual passages can't reach the verdict even if one slips through.

**247 unit tests were green while this was on screen**, because every engine test used
`.adultMedium` — a medium adult sails past every size and life-stage gate in the KB. The bug was
never in the logic under test; it was in *which dog* was tested. `healthyResultIsMonitorForEveryDog`
now sweeps all sizes × all life stages. When adding a passage scoped to a size or stage, add the
dog it targets to a test, or the suite will keep agreeing with you.

## The card must never contradict itself

Two separate versions of the same bug shipped, both caught by screenshotting rather than testing:

- **The reason** fell back to `passages.first?.body`, printing "Nothing here needs action" under a
  red "See a vet now". It now takes the reason from a passage that *agrees* with the final urgency.
- **The advice** came from passages regardless of verdict, printing "Nothing to do — this is a
  normal stool" under "See a vet soon". `actions(from:matching:)` now admits only passages at
  least as urgent as the verdict, and falls back to plain urgency-appropriate advice when none
  qualify — which happens legitimately whenever §7.3's context rules escalate on *history* while
  the photo itself looks fine.

The general rule: **anything a passage carries — body, actions, watchFor — assumes that passage's
own urgency.** The moment a red flag or a context rule raises the verdict, that content is stale.

## Rules that are easy to "fix" and must not be

- **Red flags never gate on confidence.** A 0.2-confidence reading of "frank blood" still fires.
  Confidence tunes prose, never triage (§7.6: a missed red flag is far worse than a false alarm).
- **The bloat rule fires on two of three signs, not all three.** §7.3 lists retching + distended
  + restlessness; an owner panicking at 11pm won't reliably report all three, and GDV kills in
  hours. It's also `isOverridable: false` — the only flag that is.
- **Red flags are returned in priority order**, because the card leads with the first one and
  that's what the user reads before they stop reading. Bloat leads over retching deliberately.
- **Context rules escalate at most one level in total, however many fire.** A senior toy-breed
  with pancreatitis and a history trips four at once; summing them would push a soft stool to
  `vetNow` on demographics alone and train users to ignore `vetNow`.
- **The puppy triad keys on `ageMonths < 4`, not `lifeStage == .puppy`** — `.puppy` runs to 6
  months here (see the spec-ambiguity note below), and §7.9's rule is specifically under-4-months.
- **Overall confidence is the weakest head, not the average.** Averaging lets a confident colour
  reading paper over an uncertain contents reading, and contents is where the blood is.

## The camera is unverified (M5)

`CameraController` and `CaptureView` **have never run**. The simulator has no camera, so the
session can't configure and `state` lands on `.unavailable`; the whole capture path needs a
device. `QualityGate` — the part that actually decides things — is covered by `QualityGateTests`
and is pure. Treat the AVFoundation half as "compiles, reads correctly, unproven."

The macro path is the reason the custom camera exists at all, and it's the most likely thing to
be subtly wrong on device: photographing a stool means holding the phone ~15cm away, inside the
wide lens's minimum focus distance. Two things carry it, and both are easy to undo by accident —
picking `.builtInWideAngleCamera` directly (which opts out of ultra-wide switching entirely), or
leaving `videoZoomFactor` where it started (a virtual device only drops to the ultra-wide at
`minAvailableVideoZoomFactor`). Verify on a device before trusting either.

**The gate's thresholds are placeholders.** `QualityGate.Thresholds` was tuned to separate
obviously-bad synthetic images from obviously-good ones, which is not the same as being right
for a phone photo of stool on grass at dusk. Tune against §11 Q1's labeled dataset — the same
photos that train the classifier should calibrate this. They're deliberately loose for now: a
false reject is an annoyance the user retries past; a false accept feeds the classifier garbage
and yields a confidently wrong urgency.

Two seams M6 inherits:

- §7.4's third gate — the "is this even a dog-relevant subject?" gatekeeper classifier — is
  **not built**; it's a Core ML model, so it lands with M6, and it's what acceptance criterion 4
  (a photo of a *sandwich*) tests. It composes in front of the existing checks: subject first,
  then blur/exposure. Nothing in `QualityGate` needs to change for it.
- The gate **advises on the gallery path and blocks on the camera path**, deliberately. The
  camera can offer a retake because the subject is still in front of the user; a gallery import
  can't, and refusing someone's only photo of last night's mess helps nobody. M6's Analyze
  button should key off `qualityWarning(for:)` — that's what the warning is for.

## Firebase (wired — project `pawjournal-19d71`)

**Spark plan, no billing account, and it must stay that way.** That absence *is* the $0
guarantee (§7.5, acceptance criterion 12): with no billing account the Gemini Developer API
cannot charge — the quota runs out and returns `429`, which is the designed fallback to the
Tier-2 template. Upgrading to Blaze does not buy a bigger quota; it silently moves Tier 3 onto
the **paid** tier and starts billing.

Wired: Firebase SPM 12.16.0 (`FirebaseAuth`, `FirebaseFirestore`, `FirebaseAI`,
`FirebaseAppCheck`), `FirebaseBootstrap` (App Check → configure → anonymous auth),
`FirestoreRemoteStore`, `FirebaseAITransport` (`.googleAI()` backend — **never `.vertexAI()`**,
that's the paid one), `FirestoreUsageCounter`, `FirestoreKillSwitch`.

`AppContainer.connectFirebase()` swaps the real backends in **after** launch, once auth yields a
uid. Until then `InMemoryRemoteStore` and `UnavailableCloudRunner` stand in and the app is a
working offline journal — §6's guarantee, not a degraded mode.

### No Cloud Storage — the trade behind it

§5.2 puts photo bytes in Cloud Storage. **We don't.** Storage has required Blaze since 30 Oct
2024, Blaze means billing, and billing breaks the Tier-3 guarantee above. The owner chose $0 over
photo backup. Consequences, all deliberate:

- `FirestoreRemoteStore.uploadMedia` throws; `SyncEngine.pushMedia` catches it and pushes the
  metadata anyway, so the outbox never wedges. `MediaDTO.storagePath` is permanently nil.
- **Photos exist only on the device that took them.** §4.6's "Back up my data" copy must say so:
  a restored device gets the journal back with empty photo slots.
- `firebase/storage.rules` is kept (it's correct) but is **not** in `firebase.json` and is not
  deployed. Deploying it would fail, and "fixing" that failure means enabling billing.
- Acceptance criterion 2 needs rewording: the *entry* reaches Firestore, the photo bytes don't.
- Adding Storage later means a **second, separate Spark project** for Tier 3 to keep the
  guarantee — not a Blaze upgrade of this one.

### Delete-all is a scrubbed tombstone, not a hard delete

§8 says "Delete all my data" must *actually* delete the Firestore docs. `firestore.rules` says
`allow delete: if false` on every collection. Those look contradictory; they aren't, and the
resolution is load-bearing:

- A **hard delete would resurrect the data.** Another device that was offline during the purge
  still holds every row and pushes them back on its next sync. Nothing on the server would
  contradict it. The tombstone is the only thing that makes the deletion stick across devices.
- A **`merge: true` tombstone is not a deletion** — that's `softDelete`, and it leaves the dog's
  name, the entry's notes, and the whole `AnalysisDTO.result` sitting on the server under a
  `deletedAt` flag.

So `purgeAllData` writes the tombstone with **`merge: false`**, which *replaces* each document.
What survives is `id` + `deletedAt` + `updatedAt` + `ownerUid`; every content field is gone. If
you ever change that `merge: false` to `true`, "Delete all my data" silently stops deleting
anything. `RemoteRecord.scrubbed(at:)` mirrors the same rule for `InMemoryRemoteStore` so the
property is testable.

Three more decisions in `DataEraser` that look like oversights and are not:

- **The remote is purged first.** A local-first wipe that then failed on the network would leave
  the user with nothing on the device and everything on the server — which the next pull hands
  straight back. Failing before the local wipe keeps the data intact and the error honest.
- **`users/{uid}/usage/llm` is deliberately not purged.** It holds a day number and an integer, no
  personal data, and clearing it would turn the button into a per-user quota reset — the exact
  attack acceptance criterion 11 forbids.
- **The local wipe is a hard delete**, unlike everywhere else (§5.1). Soft deletes exist so a
  deletion can propagate; a tombstone nobody will ever sync is just the user's data still on their
  disk after they asked for it to be gone. The remote tombstones carry the deletion.

`context.delete(model:)` — SwiftData's bulk delete — **cannot be used here.** It bypasses the
relationship graph and throws "Batch delete failed due to mandatory OTO nullify inverse on
MediaAsset/entry" as soon as any photo row exists, i.e. on every real journal. `DataEraser` fetches
and deletes per object, children first.

### `ownerUid` and collection-group reads — don't remove this

Every document `FirestoreRemoteStore` writes carries an `ownerUid` field, and every
collection-group query filters on it. It looks redundant — the path
`users/{uid}/dogs/{dogId}/entries/{entryId}` already encodes the owner — and it is not.

**Security rules cannot authorize a collection-group query by path.** §6's pull uses
`collectionGroup("entries")` and `collectionGroup("analyses")`, which span *every user's* data,
so the matching rule is `/{path=**}/entries/{entryId}` — with no `{uid}` to compare against. The
only thing left to check is a field on the document.

The failure mode is nasty and was hit for real during wiring: **every path-addressed write keeps
working**, so pushes succeed and it looks like anything but a rules problem. Only the pull breaks,
with a generic permission error.

Three things move together — change one and the pull silently dies:
1. `FirestoreRemoteStore.upsert` and `softDelete` stamp `ownerUid` (the tombstone needs it too,
   or deletions stop propagating).
2. `firebase/firestore.rules` has `match /{path=**}/entries/{entryId}` checking
   `resource.data.ownerUid`.
3. The query carries `.whereField("ownerUid", isEqualTo: uid)`. Without it the rule is
   unsatisfiable and Firestore rejects the **whole query** rather than filtering it.

Additive to §5.2 — paths and documented fields are untouched — but **Android must write
`ownerUid` too**, or its records won't pull on iOS. `dogs` and `media` don't need it: they're
path-scoped collections, not collection groups.

### Setup that lives outside the repo

- **App Check debug token.** Debug/simulator builds use `AppCheckDebugProvider`, which prints a
  token at launch that must be registered in the console (App Check → Apps → Manage debug
  tokens) or Auth and Firestore reject the placeholder. Tokens are per-machine; a new machine
  prints a new one.
- **`firebase login`** is interactive — run it yourself, then
  `firebase deploy --only firestore:rules,firestore:indexes`.
- **Remote Config for the model name** (§7.5: "pin the model name in remote config so you can
  change it without an app release") is **not wired**. `FirebaseAITransport.modelName` defaults
  to `gemini-2.5-flash-lite`, so a model retirement currently needs a release.
- The §6 airplane-mode XCUITest still isn't written.

Two load-bearing details that are easy to undo:

- **The outbox records intent, not a snapshot.** `payloadJSON` is in the §5.1 schema but is
  written empty; the engine reads each entity's *live* state at drain time. That's what makes
  `pendingCoalesced()` correct — five queued edits to one row collapse to one push carrying the
  newest state. Don't start writing snapshots into `payloadJSON` without revisiting coalescing.
- **`pushRecord` re-checks `updatedAt` after the await.** The user can edit a row while its push
  is in flight; that edit queues its own outbox item. If the row moved, we leave it
  `pendingUpload` rather than stamping it `synced` and pinning a server timestamp onto data the
  server never saw.

Things later milestones should know:

- `EntryDetails.Poop.isAbnormal` drives the heat strip off manually-logged fields only. M6
  should fold in `AIAnalysis.urgency` — it's a presentation heuristic, not triage.
- If §4.5's "flagged events" list or search perf ever needs it, the escape hatch is
  denormalizing an `isFlagged` column onto `JournalEntry` (the same trick §5.1 already applies
  to `AIAnalysis.urgency`). Deliberately **not** done yet: it deviates from the §5.1 schema and
  the Firestore mirror, so it's a two-platform decision.
- **M3 deliberately ships no "Analyze with AI" button.** §4.3 puts one on the poop/vomit/behavior
  composers, but the engine behind it is M6 — the button lands with the thing it calls, so nobody
  ships a control that does nothing. `EntryType.supportsAIAnalysis` already marks the three types.
- §4.4 asks for share as image **or** text; only text is built. The image half needs a designed
  share card, which is M8 polish, not composer work.
- The composer stages picked photos in memory and only writes them to
  `Application Support/media/` on save, so a cancelled compose leaves no orphan files. The edit
  path defers photo *deletion* to save for the mirror-image reason.
- `EntryDraft` holds a payload for **every** type at once, so switching type mid-compose and
  back doesn't discard what was typed. `details(for:)` narrows it to the one payload persisted,
  and returns `nil` when nothing was filled in — "logged a walk" and "logged a walk with an
  empty payload" must stay distinguishable on disk.

## Known failing acceptance criterion

**Acceptance criterion 1 does not currently pass on this machine.** `TimelinePerformanceTests`
regroups Day mode at ~20–27 ms in **Release** against a 16 ms budget (Month/Year pass;
`bucketBuildIsFast` is marginal at ~17 ms). This predates M3 — those tests call the
`TimelineGrouper` statics directly and don't touch the view model or composer. It's unfixed and
untriaged: the budget was **not** widened to make it green. Note §4.2's caveat that the numbers
came from an x86_64 simulator on an Intel Mac, and an arm64 device is the real target — so
confirm on a device before treating it as a code regression.

## Known spec ambiguity

§4.1 derives life stage as Puppy <1y / Adult 1–7y / Senior 7y+, but the `LifeStage` type in
§7.3 has four cases including `adolescent`. This code splits <1y into `puppy` (<6mo, which
§7.9's "puppy <4 months" red flag needs) and `adolescent` (6–12mo), keeping the large-breed
senior adjustment at 6y. If the product owner rules otherwise, `LifeStage.derive` in
`Core/Models/Enums.swift` is the single place to change.
