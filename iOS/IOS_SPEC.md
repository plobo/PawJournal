# PawJournal — iOS Native App Specification

> **Purpose of this document:** This is an implementation spec intended to be fed directly to Claude Code as the source of truth for building the iOS app. It is self-contained; do not assume access to the Android spec.

---

## 1. Product Overview

**PawJournal** is an offline-first iOS app that lets a dog owner:

1. **Journal** day-to-day activities for one or more dogs (meals, walks, poop, vomit, medication, mood, weight, vet visits, notes, photos).
2. **Browse** that journal on a single screen that can be regrouped **by Day / Month / Year** without navigating away.
3. **Analyze** a photo (camera or gallery) of **dog stool, vomit, or a specific behavior/posture** using an **on-device AI model** that returns structured observations plus contextual guidance, adjusted for the dog's **size, breed, and age**.
4. **Sync** everything to Firebase when a network is available, while remaining fully functional offline.

### Non-goals (v1)
- No diagnosis. The app produces *observations* and *triage urgency*, never a medical diagnosis.
- No multi-user sharing / family accounts (schema must allow it later).
- No video analysis (still frames only; a short burst is acceptable, see §7.4).
- No Apple Watch app.
- No cloud inference. All AI runs on-device.

---

## 2. Tech Stack (target versions; verify latest at build time)

| Concern | Choice |
|---|---|
| Language | Swift 6, strict concurrency |
| Minimum OS | iOS 17.0. On-device AI (tiers 1+2) runs on any supported device; there is no RAM gate now that Tier 3 is cloud. Cloud Tier 3 just needs a network connection — see §7.7 |
| UI | SwiftUI (UIKit only where unavoidable, e.g. custom camera) |
| Architecture | MVVM + a thin Repository layer; `@Observable` view models |
| Local persistence | **SwiftData** (primary). Core Data is the fallback only if a SwiftData limitation blocks us — see §5.1 |
| Backend | Firebase: Auth (anonymous → optional Sign in with Apple upgrade), Firestore, Cloud Storage |
| Networking/sync | Custom outbox-based sync engine (§6). Do **not** rely on Firestore's own offline cache as the app's query layer |
| Camera | AVFoundation custom capture (need macro/close-focus + torch control) |
| Photo picker | PhotosUI `PhotosPicker` (no full library permission needed) |
| On-device classifier | Core ML (`.mlpackage`), Vision framework for preprocessing |
| LLM (Tier 3) | **$0 by design.** On-device system model (Apple Foundation Models) where available → else Gemini Developer API **free tier** via Firebase AI Logic with **no billing account attached** (so it physically cannot charge) → else the on-device Tier-2 template. Behind an `LLMRunner` protocol. See §7.5 |
| Embeddings / RAG | Small sentence embedder → cosine search over a bundled SQLite table. See §7.6 |
| DI | Manual constructor injection via an `AppContainer`. No third-party DI framework |
| Testing | Swift Testing (`import Testing`) for units; XCUITest for two critical flows |

**Third-party dependencies must be justified.** Allowed without asking: Firebase SDK (incl. Firebase AI Logic for Tier 3). Anything else, ask first.

---

## 3. App Architecture

```
PawJournal/
├── App/
│   ├── PawJournalApp.swift          // @main, AppContainer wiring
│   └── AppContainer.swift           // dependency graph
├── Core/
│   ├── Models/                      // SwiftData @Model types (§5)
│   ├── Persistence/                 // ModelContainer, migrations
│   ├── Repositories/                // DogRepository, JournalRepository, MediaRepository
│   └── Sync/                        // SyncEngine, Outbox, FirestoreMapper, ConflictResolver
├── Features/
│   ├── Onboarding/                  // dog profile creation
│   ├── Timeline/                    // THE main screen (§4.2)
│   ├── EntryComposer/               // create/edit an entry
│   ├── Analyze/                     // camera → AI → result (§7)
│   ├── Insights/                    // simple trends (§4.5)
│   └── Settings/                    // model management, account, export
├── AI/
│   ├── AnalysisEngine.swift         // orchestrator (§7.2)
│   ├── Vision/                      // Core ML classifiers + preprocessing
│   ├── LLM/                         // LLMRunner protocol + cloud (Gemini/Firebase AI Logic) impl + optional AppleFoundation impl
│   ├── Knowledge/                   // RAG store + retrieval
│   ├── Safety/                      // red-flag rules, disclaimer gate
│   └── ModelManager.swift           // Tier-3 runner selection (system model → cloud → template), consent + cap state
└── DesignSystem/                    // colors, typography, reusable components
```

**Layering rule:** `Features` → `Repositories` → `Persistence` / `Sync`. Features never touch Firebase or SwiftData directly. `AI` is a leaf module that depends on `Core/Models` only for the dog profile struct (pass a plain `DogContext` value type, not a `@Model` object, across the boundary).

---

## 4. Screens

### 4.1 Onboarding / Dog Profile
- Create dog: name, photo, **species-relevant fields**: breed (searchable list + "Mixed/Unknown"), **size class** (Toy <5kg, Small 5–10kg, Medium 10–25kg, Large 25–45kg, Giant >45kg — auto-suggested from weight), sex, neutered, **date of birth** (or approximate age → derive `lifeStage`: Puppy <1y, Adult 1–7y, Senior 7y+, with a large-breed adjustment: Large/Giant become Senior at 6y), current weight, known conditions (free text + common tags: allergies, pancreatitis, IBD, diabetes, kidney disease), current medications, current food brand/type.
- These fields are **not cosmetic** — they are injected into every AI analysis (§7.3). Make that visible to the user: "This helps the AI give advice tuned to your dog."
- Multiple dogs supported. A dog switcher lives in the Timeline nav bar.

### 4.2 Timeline (main screen) — the grouping requirement

A **single screen** with a segmented control pinned under the nav bar:

```
[ Day ] [ Month ] [ Year ]
```

- Backed by one `@Query` on `JournalEntry` sorted by `occurredAt` descending, filtered to the selected dog. Grouping is done **in the view model**, not by re-querying, so switching is instant.
- Rendering: a `List` with `Section`s and **sticky pinned headers** (`.listStyle(.plain)` + `pinnedViews`, or `LazyVStack(pinnedViews: [.sectionHeaders])` inside a `ScrollView`).

| Mode | Section header | Section content |
|---|---|---|
| **Day** | `Today` / `Yesterday` / `EEEE, MMM d` | Every entry, full row |
| **Month** | `MMMM yyyy` + summary chips (e.g. "31 entries · 4 poop · 1 vomit · 12 walks") | Entries listed, **collapsible**. Default: current month expanded, older collapsed |
| **Year** | `yyyy` + summary chips | **12 month rows** (not raw entries). Tapping a month row expands into its entries inline, or navigates to that month — pick expand-in-place to honor the "one screen" requirement |

- Section headers show a **count badge** and, in Month/Year, a mini heat strip: one dot per day colored by whether there was any `poop` entry flagged abnormal (red), normal (green), or none logged (gray). This makes the grouping actually useful rather than decorative.
- Empty state per mode. Pull-to-refresh triggers a sync (§6), not a re-fetch.
- Search field filters within the current grouping and keeps the sections intact.
- Performance requirement: must stay smooth at **10,000 entries**. Group lazily; do not build all sections eagerly in Year mode.

### 4.3 Entry Composer
Entry types (`EntryType` enum): `meal`, `water`, `walk`, `play`, `poop`, `pee`, `vomit`, `medication`, `grooming`, `training`, `weight`, `vetVisit`, `behavior`, `note`, `other`.

- Quick-add bar on Timeline: tappable chips for the 4 most-used types → creates an entry with `occurredAt = now` in one tap, then offers "Add detail".
- Full composer: type, timestamp (editable, defaults to now), notes, tags, up to **5 photos**, type-specific fields:
  - `meal`: food name, amount (g / cups), finished? (all / some / none)
  - `walk`: duration, distance (optional), energy level 1–5
  - `poop`: consistency 1–7 (Purina Fecal Scoring, with illustrations), color, contents flags (mucus, blood, foreign object, worms, undigested food)
  - `vomit`: appearance (undigested food, yellow bile, white foam, brown, red/blood, green, contains object), times in last 24h
  - `medication`: name, dose, given?
  - `weight`: kg/lb, auto-updates dog profile
  - `behavior`: behavior tags (limping, scooting, head shaking, excessive licking, panting, hiding, aggression, restlessness, lethargy, praying/stretch posture)
- **"Analyze with AI"** button appears on `poop`, `vomit`, and `behavior` composers when at least one photo is attached. It hands off to §7 and writes the result back into the entry.

### 4.4 Entry Detail
Read-only view of the entry, its photos (zoomable), and, if present, the **AIAnalysis card** (§7.8). Actions: edit, delete (soft delete), share as image/text.

### 4.5 Insights (light in v1)
- Poop consistency over time (line/scatter, 1–7).
- Frequency counts per type per week.
- Weight trend.
- "Flagged events" list — any entry where the AI or the manual fields hit a red flag (§7.9).
- Built with Swift Charts. Keep it to these four; do not scope-creep.

### 4.6 Settings
- Account: anonymous by default; "Back up my data" → Sign in with Apple, links the anonymous UID.
- **AI** (give it a real screen):
  - Shows the on-device bundle: vision + knowledge-base versions (always present, no action needed).
  - Which Tier-3 runner is active: "On-device (private, unlimited)" when the phone has a system model, otherwise "Free cloud explanations."
  - **Cloud AI toggle** — "Use free cloud AI for plain-language explanations." Off = on-device templates only, nothing leaves the phone. Explains exactly what's sent when on (§7.7). Not shown/needed on devices using the on-device system model.
  - On the cloud rung only: today's usage against the free per-user cap ("18 / 30 free AI explanations used today · resets tomorrow") and a clear exhausted state, so the limit is never a surprise.
  - (The photo "second opinion" path is disabled in v1 — see §7.5. No toggle ships for it.)
- Units (metric/imperial), notifications, export (JSON + CSV + a zip of media), delete all data.

---

## 5. Data Model

### 5.1 SwiftData `@Model` types

```swift
@Model final class Dog {
    @Attribute(.unique) var id: String            // UUID string, generated locally
    var name: String
    var breed: String?
    var sizeClass: String                          // SizeClass.rawValue
    var sex: String?
    var isNeutered: Bool
    var dateOfBirth: Date?
    var approximateAgeMonths: Int?                 // used when DOB unknown
    var weightKg: Double?
    var conditions: [String]
    var medications: [String]
    var foodNotes: String?
    var avatarAssetId: String?

    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
    var remoteId: String?                          // Firestore doc id (== id; keep field for clarity)
    var syncState: String                          // SyncState.rawValue

    @Relationship(deleteRule: .cascade, inverse: \JournalEntry.dog)
    var entries: [JournalEntry] = []
}

@Model final class JournalEntry {
    @Attribute(.unique) var id: String
    var dog: Dog?
    var type: String                               // EntryType.rawValue
    var occurredAt: Date                           // user-facing timestamp; ALL grouping uses this
    var notes: String?
    var tags: [String]

    // Type-specific payload, stored as JSON to avoid 15 nullable columns.
    // Decoded into a strongly-typed `EntryDetails` enum at the repository boundary.
    var detailsJSON: Data?

    @Relationship(deleteRule: .cascade, inverse: \MediaAsset.entry)
    var media: [MediaAsset] = []

    @Relationship(deleteRule: .cascade, inverse: \AIAnalysis.entry)
    var analyses: [AIAnalysis] = []

    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
    var syncState: String
}

@Model final class MediaAsset {
    @Attribute(.unique) var id: String
    var entry: JournalEntry?
    var localFilename: String                      // in Application Support/media/, NOT in the DB
    var remoteURL: String?
    var mimeType: String
    var widthPx: Int
    var heightPx: Int
    var byteSize: Int
    var capturedAt: Date
    var uploadState: String                        // pending | uploading | uploaded | failed
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
}

@Model final class AIAnalysis {
    @Attribute(.unique) var id: String
    var entry: JournalEntry?
    var mediaAssetId: String
    var subject: String                            // stool | vomit | behavior
    var modelBundleVersion: String                 // e.g. "vision-1.2.0+kb-1.0.0+llm-gemini-flash-free" (or "+llm-apple-fm" / "+llm-template")
    var resultJSON: Data                           // AnalysisResult, schema in §7.8
    var urgency: String                            // monitor | vetSoon | vetNow  (denormalized for querying)
    var confidence: Double                         // 0...1, denormalized
    var userFeedback: String?                      // helpful | notHelpful | wrong
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?
    var syncState: String
}

@Model final class OutboxItem {
    @Attribute(.unique) var id: String
    var entityType: String                         // dog | entry | media | analysis
    var entityId: String
    var operation: String                          // upsert | delete
    var payloadJSON: Data
    var attemptCount: Int
    var lastAttemptAt: Date?
    var lastError: String?
    var createdAt: Date
}
```

**Rules:**
- Binary media **never** goes in SwiftData. Files live in `Application Support/media/<assetId>.jpg`; the DB stores the filename only.
- Every syncable model carries `createdAt` / `updatedAt` / `deletedAt` / `syncState`. **Deletes are soft** (tombstones) so they propagate.
- `id` is generated **client-side** (UUID). This means an offline-created entry has a stable identity before it ever reaches Firebase, and Firestore doc IDs == local IDs. No ID remapping.
- Enums (`EntryType`, `SizeClass`, `LifeStage`, `Urgency`, `SyncState`) are Swift enums with `String` raw values; the models store the raw value for SwiftData/migration safety.

### 5.2 Firestore schema

```
users/{uid}
  dogs/{dogId}                      // mirrors Dog, minus syncState
    entries/{entryId}               // mirrors JournalEntry; detailsJSON stored as a nested map, not a string
      analyses/{analysisId}         // mirrors AIAnalysis; resultJSON stored as a nested map
  media/{assetId}                   // metadata only: entryId, dogId, storagePath, mime, size, dims, capturedAt
```

Cloud Storage: `users/{uid}/dogs/{dogId}/media/{assetId}.jpg`

**Security rules:** a user may read/write only under their own `uid`. Storage likewise. Write these rules; do not ship the default open rules.

**Indexes needed:** `entries` composite on `(deletedAt, occurredAt desc)` and `(type, occurredAt desc)`.

---

## 6. Sync Engine (offline-first)

**Principle: SwiftData is the single source of truth for the UI. Firebase is a replica.** The UI never awaits the network.

**Write path**
1. Mutation → write to SwiftData immediately, set `updatedAt = now`, `syncState = .pendingUpload`.
2. Append an `OutboxItem` in the *same transaction*.
3. UI updates via `@Query`. Done — user is unblocked.
4. `SyncEngine` drains the outbox in FIFO order when reachable (NWPathMonitor) and on app foreground / background task.
5. Media: upload the file to Cloud Storage first, get `remoteURL`, *then* upsert the entry doc. An entry doc must never reference a media path that isn't uploaded yet.
6. On success → `syncState = .synced`. On failure → exponential backoff (1s, 4s, 15s, 60s, 5m, cap 30m), `attemptCount++`. After 8 failures, mark `syncState = .failed` and surface it in Settings → "3 items failed to sync · Retry".

**Read path (pull)**
- On login and on foreground, query each collection for `updatedAt > lastSyncedAt(collection)` and merge. Persist `lastSyncedAt` per collection in `UserDefaults`.
- Also attach Firestore snapshot listeners while the app is foregrounded, for near-real-time multi-device updates. Listener writes go through the same merge path.

**Conflict resolution:** last-write-wins on `updatedAt`, per-record (not per-field). If `remote.updatedAt > local.updatedAt` and local is `.synced`, take remote. If local is `.pendingUpload`, **local wins** and we re-push. `deletedAt != nil` always wins over an update with an older timestamp.

**Clock skew:** trust the device clock for `occurredAt` (user intent) but use Firestore `serverTimestamp()` for `updatedAt` on write, and store the returned server value back locally. Document this; it is the one place where the naive approach breaks.

**Offline guarantee:** every feature except sync, Sign in with Apple, and the *cloud* Tier-3 prose works with the network off. Photo analysis still runs offline end-to-end via tiers 1+2 (observations, urgency, and a templated write-up). Write an XCUITest that runs create-entry → analyze photo → view timeline in airplane mode and asserts a complete templated `AIAnalysis` is produced.

---

## 7. The AI Subsystem

### 7.1 Honest framing (read this before implementing)

A single LLM "trained only on dog data" that reliably grades a photo of stool is not a realistic v1. What is realistic, and what this spec mandates, is a **three-tier pipeline**:

| Tier | Job | Tech | Size |
|---|---|---|---|
| **1. Vision** | Look at pixels. Output *structured attributes* (consistency, color, contents, posture, gum color). This is where the real visual judgment happens. | Fine-tuned image classifier(s), Core ML | 5–25 MB |
| **2. Knowledge** | Map attributes + dog context → candidate concerns, with vet-reviewed source text. Deterministic + retrieval. | Rules engine + RAG over a bundled SQLite KB | 2–10 MB |
| **3. Language** | Turn tiers 1+2 into a calm, plain-English explanation for *this specific dog*. Never invents facts; only rephrases retrieved content. | On-device system LLM if present, else free-tier cloud (§7.5), else template — **$0 either way** | 0 MB on device |

Tier 3 is **optional and degradable**. It runs in the cloud, so it needs a network connection — but tiers 1+2 run entirely on-device and produce a complete, templated result on their own. If the device is offline, or the call times out, or the user has opted out of cloud AI, the app **falls back to the Tier-2 template** and loses nothing but the polished prose. **Build tiers 1 and 2 first.** The app must be genuinely useful with the network off before Tier 3 is wired in.

> **Privacy design rule (this is the whole point of the three-tier split):** Tier 1 already turned the photo into structured attributes on-device. Tier 3 therefore sends **only text** — the structured findings, the retrieved KB passages, and the dog's profile. **In v1 the photo never leaves the phone**, and on devices with an on-device system model (§7.5) nothing leaves the phone at all. (A future opt-in "second opinion" path could send an image, but it ships disabled — see §7.5.)

### 7.2 `AnalysisEngine` orchestration

```swift
protocol AnalysisEngine {
    func analyze(image: CGImage,
                 subject: AnalysisSubject,       // .stool | .vomit | .behavior
                 context: DogContext) async throws -> AnalysisResult
}
```

Pipeline:
1. **Preprocess** — Vision: orient, center-crop to the detected subject, resize to model input, normalize. Reject if `qualityGate` fails (§7.4).
2. **Classify** — run the Core ML model(s) for the subject. Get attribute distributions + a scalar confidence per head.
3. **Rules** — deterministic red-flag evaluation (§7.9). This runs *before* the LLM and its output is authoritative; the LLM cannot downgrade an urgency the rules raised.
4. **Retrieve** — embed the attribute summary, cosine-search the KB, take top-k (k=4) passages.
5. **Generate** — if LLM available: prompt with the strict contract in §7.3. Else: fill a template from the retrieved passages.
6. **Validate** — parse the LLM's JSON; if it fails schema validation, retry once with a repair prompt; if it fails again, **fall back to the template**. Never show unparsed model output.
7. **Persist** — write `AIAnalysis`, attach to the entry.

Whole pipeline target: **< 800ms** for tiers 1+2 (the on-device result the user can always get). With the cloud Tier 3, budget a **6s timeout** on the network call; if it hasn't returned by then, ship the Tier-2 template result and quietly upgrade the card if the response arrives later. Show staged progress ("Looking at the photo…" → "Checking against your dog's profile…" → "Writing it up…"), because a silent spinner reads as a hang. The on-device stages must complete and render *before* the cloud call is awaited — the user should see observations and urgency immediately, with the prose filling in a beat later.

### 7.3 Dog context injection (this is what makes it "intelligent about small vs. big, pup vs. old")

Build a `DogContext` value type and pass it into **both** the rules engine and the LLM prompt:

```swift
struct DogContext {
    let sizeClass: SizeClass          // toy | small | medium | large | giant
    let lifeStage: LifeStage          // puppy | adolescent | adult | senior
    let ageMonths: Int?
    let weightKg: Double?
    let breed: String?
    let conditions: [String]
    let medications: [String]
    let recentRelevantEntries: [EntrySummary]   // last 7 days, same type — CRITICAL, see below
}
```

The context genuinely changes the output. Encode these as **rules**, not as hopeful prompting:

- **Puppy + diarrhea**: dehydration risk is materially higher → urgency escalates one level vs. an adult with identical stool. Parvo consideration if `ageMonths < 6` and vaccination status unknown.
- **Toy/Small breed + not eating + vomiting**: hypoglycemia risk → escalate.
- **Large/Giant + retching without producing vomit + distended abdomen + restlessness**: **GDV/bloat pattern → `vetNow`, hard-coded, non-overridable.** This is the single most important rule in the app.
- **Senior + any new-onset symptom**: lower the threshold for `vetSoon`.
- **Known condition present** (pancreatitis, IBD, diabetes, kidney disease): escalate matching symptoms one level.
- **`recentRelevantEntries`**: three loose stools in 24h is a different situation from one. The engine must count prior entries in the window and say so ("this is the 3rd loose stool you've logged in 24 hours"). *This is the feature that makes the journal and the AI worth having in the same app* — build it, don't skip it.

### 7.4 Capture UX (garbage in → garbage out)

The custom AVFoundation camera must:
- Enable **close/macro focus**; lock exposure on tap; torch toggle.
- Show a **framing overlay** with subject-specific guidance ("Fill the circle with the stool. Include something for scale if you can.").
- Optional **scale reference**: prompt the user to place a coin or their shoe in frame. If detected, the model can estimate size. Nice-to-have; gate behind a flag.
- Run a **quality gate** before analysis: blur (Laplacian variance), exposure (histogram clipping), and a "is this even a dog-relevant subject?" gatekeeper classifier. If it fails, refuse with a specific reason ("Too blurry — tap the subject to focus and hold still") rather than analyzing garbage and returning a confident wrong answer.
- Capture **3 frames** in a burst and pick the sharpest. Cheap, meaningfully improves results.
- Gallery path: same quality gate applies. Also strip GPS from EXIF before upload; keep the capture timestamp.

### 7.5 Tier 3 — LLM (zero-budget: this stage must never cost a penny)

**Hard constraint: M7 has a $0 budget. The spec below makes a charge structurally impossible, not merely unlikely.** Tier 3 is pure polish — tiers 1+2 already produce a complete, safe result (observations, urgency, red flags, and a templated write-up). So Tier 3 is allowed to fail, be unavailable, or be skipped entirely, and the app is still whole.

Keep the same abstraction so any runner is swappable:

```swift
protocol LLMRunner {
    var isAvailable: Bool { get }   // false when offline, opted-out, on an unsupported device, OR free quota is spent
    func generate(prompt: String, maxTokens: Int) async throws -> String
}
```

`ModelManager` selects a runner in this order — **each rung is $0**, and it falls to the next rung on any failure:

1. **On-device system model (preferred — free, private, infinitely scalable).** If the OS provides a free system LLM — **Apple Foundation Models** (Apple Intelligence) — use `AppleFoundationRunner`. Nothing leaves the device, there is no per-call cost, and it doesn't consume any shared cloud quota. This is *not* a bundled/downloaded model, so it doesn't reintroduce the download problem. On devices that have it, this is the whole story.
2. **Free-tier cloud, with NO billing account attached (best-effort).** Where no on-device model exists, use the **Gemini Developer API free tier** through **Firebase AI Logic** (select the *Gemini Developer API* backend, **not** the paid Vertex AI backend). No API key in the app; **App Check** (DeviceCheck/App Attest) guards the shared quota from abuse.
   - **The $0 guarantee: never attach a billing account / Cloud Billing to the Google project.** With no billing account, the API *cannot* charge you — once the free quota is used up it simply returns `429 RESOURCE_EXHAUSTED`. That error is not a problem; it's the designed fallback trigger (see rung 3). Do not "upgrade to paid to remove limits." Do not enable Cloud Billing "just in case." The absence of a billing account is the safety mechanism.
   - **Honest caveat — the free tier is a *per-project* quota shared by all users, not per-user.** For personal use or a small beta this is genuinely free and fine. It does **not** scale: with many users the daily project quota empties and everyone drops to rung 3 for the rest of the day. That's acceptable (still $0, still a working app), but don't mistake it for "free cloud AI for everyone."
   - **Free-tier data terms are looser than paid.** Assume Google may use free-tier request content to improve products. Therefore on this rung: **text-only, always** (structured findings + KB passages + dog profile — never the photo), and disclose it in the consent sheet (§7.7).
3. **On-device Tier-2 template (always available, always free).** Offline, opted-out, unsupported device, or `429` from rung 2 → render the templated write-up from the retrieved KB passages. No network, no cost, no failure mode.

**The "second opinion" image path is OFF in v1.** Sending a photo to a multimodal model both burns more quota and, on the free tier, has the data-use concern above. Leave the `LLMRunner`/prompt plumbing capable of it, but ship it disabled behind a flag; revisit only if you ever move to a paid tier with data-protection terms.

**Model.** On the cloud rung, use a fast, small free-tier Gemini model (Flash-class) — Tier 3 only rephrases retrieved text, so a small model is correct and stays well inside free limits. Pin the model name in remote config so you can change it without an app release. Verify the current free-tier model list and limits at build time (they change).

**Do not train or fine-tune an LLM.** That costs money and time you don't have. Prompt + retrieved passages are more than enough for a rephrasing task.

**Cost-safety controls (all free to build; build them in M7):**
- **No billing account** on the Google project (the primary guarantee, above).
- **App Check mandatory** — an unprotected free endpoint gets scraped and your shared quota vanishes.
- **Global daily kill-switch.** A single project-wide counter (Firestore) that stops issuing cloud calls once you're near the free-tier daily ceiling, so you glide into rung 3 gracefully instead of spraying `429`s. Remote-config the threshold.
- **Per-user courtesy cap (default 30/day)** so one user can't drain the shared free quota for everyone. Server-authoritative counter keyed by `uid` + **UTC day**, incremented atomically **before** the call; changing the device clock can't reset it.
- **Cached results never re-call** — re-opening an analyzed entry reads from the local DB and counts against nothing.
- **Hard `maxTokens`** on every call.

### 7.6 Tier 1 (vision) and Tier 2 (knowledge) build plan

**Tier 1 — classifiers.** One multi-head model per subject beats one giant model.
- Backbone: MobileNetV3-Large or EfficientNet-Lite0, ImageNet-pretrained, fine-tuned. Convert to Core ML (`coremltools`), quantize to int8. Target < 25 MB, < 100 ms inference.
- `StoolClassifier` heads: `consistency` (7-class, Purina scale), `color` (7-class: normal-brown, black/tarry, red-streaked, yellow/orange, green, gray/greasy, pale), `contents` (multi-label: mucus, frank blood, worms, foreign material, undigested food, hair).
- `VomitClassifier` heads: `type` (undigested food, bile/yellow, white foam, brown, red/blood, coffee-ground, green, contains foreign material).
- `BehaviorClassifier` heads: `posture` (normal, praying/prayer-position, hunched, head-pressing, scooting, lame/three-legged, tense), plus a `gumColor` head (pink/normal, pale/white, blue/gray, yellow, brick-red) — **gum color is the highest-value triage signal you can get from a photo; make it a first-class flow with its own guided capture screen.**
- Every head must output a **calibrated** confidence (temperature scaling on a held-out set). If max-class confidence < 0.55, the result is reported as "not confident" and the LLM tier is told to say so.
- **Data:** this is the real cost of the project. You need a labeled dataset — realistically 2–5k images per subject, labeled by or reviewed with a veterinary professional, with deliberate diversity across lighting, surfaces (grass/pavement/snow/carpet/tile), and dog size. Start by curating a small (~300/class) set to prove the pipeline, and ship v1 with a clearly-communicated confidence floor. **Do not ship a classifier you haven't measured.** Track per-class precision/recall; the metric that matters is *recall on the dangerous classes* (blood, black/tarry, coffee-ground vomit, pale/blue gums) — a missed red flag is far worse than a false alarm.
- **A gatekeeper head** ("is this a photo of stool / vomit / a dog at all?") prevents the app from confidently grading a photo of a sandwich.

**Tier 2 — knowledge base.** Bundle a vet-reviewed `knowledge.sqlite` in the app:
```sql
CREATE TABLE kb_passage (
  id TEXT PRIMARY KEY,
  subject TEXT,             -- stool | vomit | behavior | general
  attributes TEXT,          -- JSON: which attribute combos this passage applies to
  size_classes TEXT,        -- JSON array, or "*"
  life_stages TEXT,         -- JSON array, or "*"
  title TEXT,
  body TEXT,                -- 2-4 sentences, plain language
  urgency TEXT,             -- monitor | vetSoon | vetNow
  source TEXT,              -- citation; shown in the UI
  embedding BLOB            -- float32 vector
);
```
Retrieval: attribute-based SQL prefilter, then cosine similarity over embeddings, top-4. Embeddings generated offline at build time with a small sentence encoder; the same encoder ships as a Core ML model (~25–90 MB) for embedding the query at runtime. **Every passage must have a `source`, and the UI must display it.** If you can't cite it, it doesn't go in the KB.

### 7.7 Tier lifecycle & availability

- App ships with **Tier 1 + Tier 2 baked into the bundle** (< 150 MB total). These always work, on every supported device, **offline**, immediately after install. No download wall, no device-RAM gate — moving Tier 3 to the cloud removes all of the on-device model-management machinery (no `ModelManager` downloads, no SHA verification, no memory-unloading, no 6 GB-RAM requirement).
- Enhanced Tier-3 prose is available when a runner is (§7.5): an on-device system model, **or** the free-tier cloud when online + not opted-out + the shared daily quota and the per-user courtesy cap both have room. `LLMRunner.isAvailable` reflects all of it. When it's false, the Analyze flow **still works** with the Tier-2 template — never block or hide the feature. Note: on a device with an on-device system model, none of the cloud/quota conditions apply — it's always available and always free.
- **Quota/cap-exhausted state (the "show a message when it's used up" requirement).** When the free cloud quota (or the per-user cap) is spent, or a `429` comes back, the analysis still completes on-device: full observations, urgency, red flags, and a templated write-up all appear as normal — **nothing about safety degrades, a `vetNow` still fires**. The only difference is a calm, non-blocking notice on the result card:
  > *"Today's free AI explanations are all used up. This analysis is still complete — enhanced write-ups are back tomorrow."*
  Keep the copy reassuring, not alarming: the user hasn't lost the analysis, only the prose polish. Do **not** use a modal or a hard error; an inline banner on the card is right. This is the natural spot for a future "Upgrade for unlimited," but v1 ships **no paywall** — the fallback is simply the free template.
- Surface remaining per-user quota gently *before* exhaustion: once ≤ 3 remain that day, show a small "3 free AI explanations left today" hint on the Analyze screen so it isn't a surprise. (Hide this entirely on devices using the on-device system model — there's no cap there.)
- **One-time consent.** The first time the *cloud* rung would be used, present a short sheet: what's sent (structured findings + your dog's profile as text — **never your photos** in v1), where it goes (Google's Gemini free tier via Firebase), a note that free-tier content may be used by Google to improve their models, and a toggle to keep everything on-device only. Mirror the toggle in Settings → AI. The on-device system-model rung needs no such sheet (nothing leaves the phone).
- **Result caching.** Every analysis is persisted (`AIAnalysis`) and rendered from the local DB. Re-opening an entry never re-calls anything. "Re-analyze" is explicit and counts against the per-user cap.
- `AIAnalysis.modelBundleVersion` records the Tier-1/Tier-2 versions **and** which Tier-3 runner produced the prose (`+llm-apple-fm`, `+llm-gemini-flash-free`, or `+llm-template`), so results stay interpretable.

### 7.8 `AnalysisResult` schema (shared contract — Android must match this byte-for-byte)

```json
{
  "schemaVersion": 1,
  "subject": "stool",
  "capturedAt": "2026-07-14T09:31:00Z",
  "observations": [
    { "attribute": "consistency", "value": "5_soft_no_shape", "confidence": 0.81, "displayLabel": "Soft, holds little shape" },
    { "attribute": "color",       "value": "normal_brown",    "confidence": 0.93, "displayLabel": "Normal brown" },
    { "attribute": "contents",    "value": "mucus",           "confidence": 0.67, "displayLabel": "Mucus present" }
  ],
  "contextApplied": [
    "Puppy (4 months) — higher dehydration risk",
    "3rd loose stool logged in the last 24 hours"
  ],
  "possibleConcerns": [
    { "title": "Dietary indiscretion or sudden food change", "likelihood": "common",   "why": "Soft stool with mucus is frequently seen after a diet change or eating something unusual." },
    { "title": "Intestinal parasites",                        "likelihood": "possible", "why": "Puppies are commonly affected; mucus can accompany parasitic infection." }
  ],
  "urgency": "vetSoon",
  "urgencyReason": "Repeated loose stools in a puppy within 24 hours risks dehydration.",
  "suggestedActions": [
    "Make sure fresh water is always available.",
    "Note whether your puppy is still playful and eating.",
    "Book a vet appointment in the next 24–48 hours; bring a fresh stool sample."
  ],
  "watchFor": [
    "Blood in the stool",
    "Repeated vomiting",
    "Lethargy or refusal to drink"
  ],
  "sources": [ "Purina Fecal Scoring System", "AAHA Canine Life Stage Guidelines" ],
  "confidence": 0.74,
  "lowConfidence": false,
  "modelBundleVersion": "vision-1.0.0+kb-1.0.0+llm-gemini-flash-free",
  "disclaimer": "This is not a veterinary diagnosis..."
}
```

`urgency` ∈ `monitor` | `vetSoon` | `vetNow`. This is the field the UI keys its color and prominence off.

### 7.9 Safety (non-negotiable)

- **Hard-coded red flags** that force `vetNow` regardless of what any model says:
  - Stool: frank blood, black/tarry (melena).
  - Vomit: blood, coffee-ground appearance, repeated (>3 in 24h from the journal), unproductive retching.
  - Behavior: pale/white/blue/gray gums, head-pressing, suspected bloat pattern (see §7.3), collapse, seizure tag.
  - Puppy < 4 months with diarrhea + vomiting + lethargy.
- The LLM is **never allowed to lower** an urgency set by the rules engine. Enforce in code, post-generation. If the LLM's JSON says `monitor` and the rules say `vetNow`, the rules win and you log the disagreement.
- `vetNow` UI: full-width red card, "Find a vet near me" (opens Maps), "Call your vet" (if a number is saved in Settings). No AI prose above the fold — the action comes first.
- A **persistent, non-dismissible disclaimer** on every `AIAnalysis` card: *"PawJournal is not a veterinarian and cannot diagnose. When in doubt, contact your vet."*
- Every analysis has 👍 / 👎 feedback. Store it in `AIAnalysis.userFeedback` and sync it — that's your evaluation dataset for v2.
- Never claim certainty. The word "diagnosis" must not appear in any user-facing string except in the disclaimer.

---

## 8. Permissions & Privacy
- `NSCameraUsageDescription`, `NSPhotoLibraryAddUsageDescription` (PhotosPicker needs no read permission). Request at point of use, never at launch.
- Strip GPS EXIF from all images before storage/upload.
- Privacy manifest (`PrivacyInfo.xcprivacy`) declaring Firebase's data collection **and** that the free-tier cloud rung (Gemini Developer API via Firebase AI Logic) processes analysis **text** (no photos in v1).
- **Cloud AI disclosure:** the App Store privacy label and in-app consent (§7.7) must state that structured findings + the dog profile (text) are sent to a third-party model on the cloud rung, and that **free-tier content may be used by Google to improve their models**. In v1, photos are never sent to the cloud — say so plainly. The on-device system-model rung sends nothing off-device; reflect that distinction.
- Settings → "Delete all my data" must actually delete: local DB, media files, Firestore docs, Storage objects. (Cloud LLM calls are stateless per §7.5 — no separate per-user store to purge, provided you don't log prompts server-side; if your proxy logs, purge those too.)

---

## 9. Build Order (milestones for Claude Code)

Work in this order. Each milestone must build, pass tests, and be demoable on its own.

- **M1 — Foundation.** Xcode project, SwiftData stack, models, repositories, design system. Seed data generator (500 fake entries). No Firebase yet.
- **M2 — Timeline.** The Day/Month/Year grouped screen with pinned headers, collapsible sections, counts, search, empty states. Perf-test at 10k entries. *This is the app's spine — get it right before anything else.*
- **M3 — Composer + Entry Detail.** All entry types, quick-add, photo attach (gallery only), local media store.
- **M4 — Firebase + Sync.** Anonymous auth, Firestore mapping, outbox, conflict resolution, security rules. Airplane-mode XCUITest.
- **M5 — Camera + Quality Gate.** Custom AVFoundation capture, macro focus, framing overlay, blur/exposure gate, burst-pick-sharpest.
- **M6 — AI Tiers 1 & 2.** Core ML classifiers (start with a stub model that returns fixed outputs so the whole pipeline can be built and tested before real weights exist), rules engine, red flags, KB + retrieval, templated result rendering, `AIAnalysis` persistence, result card UI.
- **M7 — AI Tier 3 ($0).** `LLMRunner` protocol; `AppleFoundationRunner` (on-device, preferred) + free-tier Firebase AI Logic runner (**Gemini Developer API backend, no billing account on the project**); App Check; runner-selection ladder (on-device → free cloud → template); one-time consent + Settings toggle; prompt + JSON validation + repair; **template fallback on offline / opt-out / unsupported device / `429`**; global kill-switch + per-user courtesy cap; result caching. Photo "second-opinion" path stays disabled behind a flag.
- **M8 — Insights, Settings, Export, Sign in with Apple.** Polish.

**In M6, build against a stubbed classifier.** Do not let the ML dataset problem block the app's architecture.

---

## 10. Acceptance Criteria

1. Timeline switches Day → Month → Year in < 16 ms with 10,000 entries; sections are collapsible and show correct counts.
2. With the network disabled: create an entry with a photo, run an analysis, view it in the timeline. Re-enable the network → it appears in Firestore within 30s, exactly once.
3. Editing the same entry on two devices while both are offline, then reconnecting, converges to the later `updatedAt` on both, with no duplicates.
4. Analyzing a photo of a *sandwich* returns "I don't think this is a photo of stool" — not a confident stool grade.
5. A blurry photo is rejected at the quality gate with an actionable reason.
6. A stool photo with frank blood produces `vetNow` **with the network off** (rules run on-device, before any cloud call).
7. A Great Dane with `unproductive retching` + `distended abdomen` behavior tags produces `vetNow` with a bloat warning, and the cloud LLM cannot downgrade it.
8. Identical inputs to the iOS and Android builds produce the same `urgency` and the same `observations` (the LLM prose may differ).
9. In airplane mode, analyzing a photo still produces a complete `AIAnalysis` (observations + urgency + templated write-up). Re-enabling the network does **not** silently re-send the photo.
10. With the "Cloud AI" toggle off, no analysis ever makes a network request to the LLM; results come entirely from tiers 1+2.
11. When the free quota/cap is exhausted (or a `429` is returned), analyzing a photo still produces a complete result (observations + urgency + templated write-up), a `vetNow` red flag still fires, and the card shows the "free explanations used up" notice — no modal, no lost analysis. The per-user counter cannot be reset by changing the device clock.
12. **Budget guarantee:** the Google project has **no Cloud Billing account attached**, verified as part of release checklist; therefore no Tier-3 usage can produce a charge. On a device with an on-device system model, the cloud rung is never invoked at all.
13. Every `AIAnalysis` card shows a source citation and the disclaimer.

---

## 11. Open Questions for the Product Owner

1. **Where does the training data come from?** This is the project's critical path, not the app code. Is there a veterinary partner who can label images?
2. **Monetization & budget — decided for v1: free, and $0 to operate** (§7.5, §7.7). Tier 3 runs on-device where possible, else the Gemini **free tier with no billing account attached** (so it cannot bill), else the on-device template. This means: at scale, the shared free quota empties and users get templates instead of prose — a deliberate, acceptable $0 trade-off, not a bug. The only future decision is if/when you're ready to *spend* money: attaching billing to lift the shared quota, or a paid "unlimited" tier. Until then, **do not attach a Cloud Billing account to the project.**
3. Should `vetNow` results be able to generate a **PDF summary** to hand to a vet? (Strongly recommended for v2; the journal history is the differentiator.)
4. Multi-dog households: is a **shared/family account** on the roadmap? The schema above allows it; the auth flow doesn't yet.
5. Any jurisdictions of concern? Some regions regulate veterinary-adjacent advice; the disclaimer copy may need legal review before launch.
