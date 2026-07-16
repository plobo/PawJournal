# PawJournal

An offline-first iOS app for dog owners to journal daily activities — meals, walks, poop, vomit,
medication, mood, weight, vet visits — and to analyze photos of stool, vomit, and behavior with an
on-device AI pipeline that adjusts its output for the dog's size, breed, and age.

| Timeline | Add dog | Settings |
|---|---|---|
| ![Timeline](docs/screenshots/timeline.png) | ![Add dog](docs/screenshots/add-dog.png) | ![Settings](docs/screenshots/settings.png) |

## What it does, honestly

The app produces **observations and a triage urgency — never a diagnosis.** That distinction is
enforced in code, not just in copy: the word "diagnosis" may not appear in any user-facing string
except the disclaimer, and the language model's output is schema-validated to guarantee it.

Analysis runs in three tiers:

| Tier | Job | Where |
|---|---|---|
| 1. Vision | Photo → structured attributes (consistency, colour, contents, gum colour) | On-device Core ML |
| 2. Knowledge | Attributes + dog context → concerns, urgency, vet-cited passages | On-device rules + retrieval |
| 3. Language | Rephrase tiers 1+2 into plain English | Apple Foundation Models → free-tier Gemini → template |

**Tiers 1 and 2 produce a complete, safe result on their own, offline.** Tier 3 is polish and is
allowed to fail — it can only rewrite prose on a finished result, never produce one. A rules
engine runs before the model and the model can never lower an urgency the rules raised.

**The photo never leaves the phone.** Tier 1 has already turned it into text; only structured
findings, the matched reference passages, and the dog's profile are ever sent — and only if you
opt in. Not the photo, and not the dog's name.

## Status

This is a work in progress, and some of it is scaffolding. Read
[`iOS/CLAUDE.md`](iOS/CLAUDE.md) before changing anything — it documents the decisions that are
easy to get wrong and the ones that look like bugs but aren't.

Built: the SwiftData stack and repositories · the Day/Month/Year timeline · the composer and entry
detail · the sync engine (§6, against Firestore) · the camera and quality gate · AI tiers 1–3 · the
dog profile · Settings.

**Known gaps, stated plainly:**

- **The classifier is a stub.** It returns fixed outputs and never looks at pixels. Real weights
  need a labelled veterinary dataset that doesn't exist yet — that dataset, not the app code, is
  this project's critical path.
- **The knowledge base is cited but not vet-reviewed** (`kb-0.1.0-unreviewed`). Every passage names
  a checkable source, but citing a source is not the same as a veterinary professional having
  reviewed the wording. Treat it as a scaffold that proves retrieval, not as clinical content.
- **Photos are not backed up.** They exist only on the device that took them — see below.
- The camera path and Apple's on-device model are unverified on real hardware.
- Timeline performance misses its 16 ms budget on the machine it was measured on.

## The $0 guarantee

Tier 3 has a hard $0 budget, and the mechanism is structural rather than a promise: the Firebase
project is on the **Spark plan with no billing account attached**, so the Gemini Developer API
*cannot* charge. When the free quota runs out it returns `429`, which is the designed trigger to
fall back to the on-device template — not an incident.

This has a real cost, and it was chosen deliberately: **Cloud Storage requires the Blaze plan**,
Blaze means a billing account, and a billing account would silently move Tier 3 onto the paid tier.
So there is no photo backup. A restored device gets the journal back with empty photo slots.

Do not attach a billing account to remove limits. That is the guarantee, not an obstacle to it.

## Build

Requires Xcode 26+. The Xcode project is generated and is not in the repo:

```bash
brew install xcodegen          # if you don't have it
cd iOS
xcodegen generate
open PawJournal.xcodeproj
```

```bash
# Unit tests (Swift Testing) — fast
xcodebuild -project PawJournal.xcodeproj -scheme PawJournal \
  -destination 'platform=iOS Simulator,name=iPhone 17' test

# UI tests (XCUITest) — separate scheme; boots a simulator, ~2 minutes
xcodebuild -project PawJournal.xcodeproj -scheme PawJournalUITests \
  -destination 'platform=iOS Simulator,name=iPhone 17' test
```

Debug builds seed three dogs × 500 entries on first launch. The three profiles deliberately span
the size and life-stage range — a Toy puppy, a Large adult, a Giant senior with pancreatitis —
because those fields drive the AI's rules, and a seed set of three medium adults would hide every
context bug.

App Check uses a debug provider on the simulator, which prints a token at launch that must be
registered in the Firebase console before Auth and Firestore will accept it. Tokens are
per-machine.

## Layout

```
iOS/          the app. IOS_SPEC.md is the source of truth; CLAUDE.md summarises the sharp edges
Android/      ANDROID_SPEC.md — not built yet
docs/         screenshots
```

`AnalysisResult` is a cross-platform contract: identical inputs to the iOS and Android builds must
produce the same urgency and the same observations. Changing that schema is a two-platform change.

## Licence

None yet — all rights reserved.
