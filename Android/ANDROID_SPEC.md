# PawJournal — Android Native App Specification

> **Purpose of this document:** This is an implementation spec intended to be fed directly to Claude Code as the source of truth for building the Android app. It is self-contained; do not assume access to the iOS spec.
>
> **Cross-platform contract:** §7.8 (`AnalysisResult` JSON), §5.2 (Firestore schema), and §7.9 (safety rules) are shared with iOS and must match **exactly**. Everything else may differ idiomatically.

---

## 1. Product Overview

**PawJournal** is an offline-first Android app that lets a dog owner:

1. **Journal** day-to-day activities for one or more dogs (meals, walks, poop, vomit, medication, mood, weight, vet visits, notes, photos).
2. **Browse** that journal on a single screen that can be regrouped **by Day / Month / Year** without navigating away.
3. **Analyze** a photo (camera or gallery) of **dog stool, vomit, or a specific behavior/posture** using an **on-device AI model** that returns structured observations plus contextual guidance, adjusted for the dog's **size, breed, and age**.
4. **Sync** everything to Firebase when a network is available, while remaining fully functional offline.

### Non-goals (v1)
- No diagnosis. The app produces *observations* and *triage urgency*, never a medical diagnosis.
- No multi-user sharing / family accounts (schema must allow it later).
- No video analysis (still frames only).
- No Wear OS app.
- No cloud inference. All AI runs on-device.

---

## 2. Tech Stack (target versions; verify latest at build time)

| Concern | Choice |
|---|---|
| Language | Kotlin 2.x, coroutines + Flow |
| Min SDK | 26. On-device AI (tiers 1+2) runs on any supported device incl. low-RAM; no RAM gate now that Tier 3 is cloud. Cloud Tier 3 just needs a network connection — see §7.7 |
| Target SDK | Latest stable |
| UI | Jetpack Compose + Material 3 |
| Architecture | MVVM / UDF. `ViewModel` exposes an immutable `UiState`; repositories expose `Flow` |
| Local persistence | **Room** (with KSP), Kotlin `Flow` queries |
| Backend | Firebase: Auth (anonymous → optional Google Sign-In upgrade), Firestore, Cloud Storage |
| Networking/sync | Custom outbox + **WorkManager** (`CoroutineWorker`, network-constrained, exponential backoff) |
| Camera | CameraX (`Preview` + `ImageCapture` + `ImageAnalysis`) |
| Photo picker | `ActivityResultContracts.PickVisualMedia` (Photo Picker — no storage permission) |
| On-device classifier | **LiteRT** (TensorFlow Lite) via the `litert` / `tflite-support` libs, NNAPI + GPU delegate |
| LLM (Tier 3) | **$0 by design.** On-device Gemini Nano (AICore/ML Kit GenAI) where available → else Gemini Developer API **free tier** via Firebase AI Logic with **no billing account attached** (so it physically cannot charge) → else the on-device Tier-2 template. Behind an `LlmRunner` interface. See §7.5 |
| Embeddings / RAG | Small sentence encoder (LiteRT) → cosine search over a bundled Room/SQLite table (§7.6) |
| DI | Hilt |
| Navigation | Navigation Compose (type-safe routes) |
| Images | Coil 3 |
| Testing | JUnit5 + Turbine + MockK; Compose UI tests; Room in-memory DB tests |

**Third-party dependencies must be justified.** Allowed without asking: Firebase BOM (incl. Firebase AI Logic for Tier 3), Hilt, Room, CameraX, Coil, LiteRT. Anything else, ask first.

---

## 3. Module Architecture

Multi-module Gradle project (version catalog in `libs.versions.toml`, convention plugins in `build-logic/`):

```
:app                     // Application, MainActivity, nav graph, Hilt entry point
:core:model              // Pure Kotlin data classes + enums. NO Android deps
:core:database           // Room entities, DAOs, TypeConverters, migrations
:core:datastore          // Preferences DataStore (sync cursors, settings)
:core:network            // Firebase wrappers (Firestore/Storage/Auth)
:core:data               // Repositories, SyncEngine, Outbox, ConflictResolver, WorkManager workers
:core:designsystem       // Theme, typography, color, reusable composables
:core:ui                 // Shared composables that know about :core:model
:feature:onboarding
:feature:timeline        // THE main screen (§4.2)
:feature:composer
:feature:analyze         // camera → AI → result (§7)
:feature:insights
:feature:settings
:ai:common               // AnalysisEngine interface, DogContext, AnalysisResult
:ai:vision               // LiteRT classifiers + preprocessing
:ai:llm                  // LlmRunner interface + cloud (Gemini/Firebase AI Logic) impl + optional GeminiNano impl
:ai:knowledge            // RAG store + retrieval + rules engine + safety
:ai:models               // ModelManager: Tier-3 runner selection (system model → cloud → template), consent + cap state
```

**Layering rule:** `:feature:*` → `:core:data` → `:core:database` / `:core:network`. Features never touch Room entities or Firestore types directly — repositories map to `:core:model` domain types. `:ai:*` depends only on `:core:model`.

---

## 4. Screens

### 4.1 Onboarding / Dog Profile
- Create dog: name, photo, breed (searchable + "Mixed/Unknown"), **size class** (Toy <5kg, Small 5–10kg, Medium 10–25kg, Large 25–45kg, Giant >45kg — auto-suggested from weight), sex, neutered, **date of birth** (or approximate age → derive `LifeStage`: Puppy <1y, Adult 1–7y, Senior 7y+, with a large-breed adjustment: Large/Giant become Senior at 6y), current weight, known conditions (free text + tags: allergies, pancreatitis, IBD, diabetes, kidney disease), current medications, food brand/type.
- These fields are **not cosmetic** — they are injected into every AI analysis (§7.3). Tell the user so: "This helps the AI give advice tuned to your dog."
- Multiple dogs supported. Dog switcher in the Timeline top app bar.

### 4.2 Timeline (main screen) — the grouping requirement

A **single screen** with a segmented button row pinned under the top app bar:

```
[ Day ] [ Month ] [ Year ]
```

- Backed by **one** Room `Flow<List<JournalEntry>>` for the selected dog, sorted by `occurredAt DESC`. Grouping happens in the ViewModel (a `combine` of the entries flow and the selected `GroupMode`), so switching modes is instant and does not re-hit the DB.
- Rendering: `LazyColumn` with `stickyHeader { }` per section.

| Mode | Section header | Section content |
|---|---|---|
| **Day** | `Today` / `Yesterday` / `EEEE, MMM d` | Every entry, full row |
| **Month** | `MMMM yyyy` + summary chips ("31 entries · 4 poop · 1 vomit · 12 walks") | Entries listed, **collapsible**. Default: current month expanded, older collapsed |
| **Year** | `yyyy` + summary chips | **12 month rows** (not raw entries). Tapping a month row expands its entries **in place** — this honors the "one screen" requirement |

- Section headers show a **count badge** and, in Month/Year, a mini heat strip: one dot per day, colored by whether any `poop` entry that day was flagged abnormal (red), normal (green), or none logged (gray). This makes the grouping useful rather than decorative.
- Collapse state is per-section, held in the ViewModel, and survives config changes (`SavedStateHandle`).
- Empty state per mode. Pull-to-refresh enqueues a sync (§6).
- Search filters within the current grouping, sections intact.
- **Performance requirement:** smooth at **10,000 entries**. Use stable `key`s in `LazyColumn`. In Year mode, do not materialize every entry — compute month aggregates with a Room aggregate query and load a month's entries only on expand.

### 4.3 Entry Composer
Entry types (`EntryType` enum): `MEAL`, `WATER`, `WALK`, `PLAY`, `POOP`, `PEE`, `VOMIT`, `MEDICATION`, `GROOMING`, `TRAINING`, `WEIGHT`, `VET_VISIT`, `BEHAVIOR`, `NOTE`, `OTHER`.

- Quick-add row on Timeline: chips for the 4 most-used types → one tap creates an entry at `now`, then offers "Add detail".
- Full composer: type, timestamp (editable, defaults to now), notes, tags, up to **5 photos**, type-specific fields:
  - `MEAL`: food name, amount (g / cups), finished? (all / some / none)
  - `WALK`: duration, distance (optional), energy 1–5
  - `POOP`: consistency 1–7 (Purina Fecal Scoring, with illustrations), color, contents flags (mucus, blood, foreign object, worms, undigested food)
  - `VOMIT`: appearance (undigested food, yellow bile, white foam, brown, red/blood, green, contains object), count in last 24h
  - `MEDICATION`: name, dose, given?
  - `WEIGHT`: kg/lb, auto-updates dog profile
  - `BEHAVIOR`: tags (limping, scooting, head shaking, excessive licking, panting, hiding, aggression, restlessness, lethargy, praying/stretch posture)
- **"Analyze with AI"** appears on `POOP`, `VOMIT`, `BEHAVIOR` when ≥1 photo is attached. It routes to §7 and writes the result back into the entry.

### 4.4 Entry Detail
Read-only entry + zoomable photos + the **AIAnalysis card** (§7.8) if present. Actions: edit, delete (soft), share.

### 4.5 Insights (light in v1)
- Poop consistency over time (1–7 scatter/line).
- Frequency per type per week.
- Weight trend.
- "Flagged events" — entries where AI or manual fields hit a red flag (§7.9).
- Compose charts (Vico, or hand-rolled Canvas — do not pull in a heavyweight charting lib for four charts). Keep to these four.

### 4.6 Settings
- Account: anonymous by default; "Back up my data" → Google Sign-In, links the anonymous UID.
- **AI Models** (give it a real screen):
  - Shows the on-device bundle: vision + knowledge-base versions (always present, no action needed).
  - Which Tier-3 runner is active: "On-device (private, unlimited)" when the phone has Gemini Nano, otherwise "Free cloud explanations."
  - **Cloud AI toggle** — "Use free cloud AI for plain-language explanations." Off = on-device templates only, nothing leaves the phone. Explains exactly what's sent when on (§7.7). Not shown/needed on Gemini Nano devices.
  - On the cloud rung only: today's usage against the free per-user cap ("18 / 30 free AI explanations used today · resets tomorrow") and a clear exhausted state, so the limit is never a surprise.
  - (The photo "second opinion" path is disabled in v1 — see §7.5. No toggle ships for it.)
- Units (metric/imperial), notifications, export (JSON + CSV + zipped media via `MediaStore` / SAF), delete all data.

---

## 5. Data Model

### 5.1 Room entities

```kotlin
@Entity(tableName = "dogs")
data class DogEntity(
    @PrimaryKey val id: String,            // UUID, generated client-side
    val name: String,
    val breed: String?,
    val sizeClass: String,                 // SizeClass.name
    val sex: String?,
    val isNeutered: Boolean,
    val dateOfBirth: Long?,                // epoch millis
    val approximateAgeMonths: Int?,
    val weightKg: Double?,
    val conditions: List<String>,          // TypeConverter → JSON
    val medications: List<String>,
    val foodNotes: String?,
    val avatarAssetId: String?,
    val createdAt: Long,
    val updatedAt: Long,
    val deletedAt: Long?,                  // soft delete tombstone
    val syncState: String                  // SyncState.name
)

@Entity(
    tableName = "journal_entries",
    foreignKeys = [ForeignKey(DogEntity::class, ["id"], ["dogId"], onDelete = CASCADE)],
    indices = [Index("dogId"), Index("occurredAt"), Index("type"), Index("deletedAt")]
)
data class JournalEntryEntity(
    @PrimaryKey val id: String,
    val dogId: String,
    val type: String,                      // EntryType.name
    val occurredAt: Long,                  // ALL grouping uses this
    val notes: String?,
    val tags: List<String>,
    val detailsJson: String?,              // type-specific payload; decoded to a sealed EntryDetails at the repo boundary
    val createdAt: Long,
    val updatedAt: Long,
    val deletedAt: Long?,
    val syncState: String
)

@Entity(tableName = "media_assets", indices = [Index("entryId")])
data class MediaAssetEntity(
    @PrimaryKey val id: String,
    val entryId: String,
    val localPath: String,                 // filesDir/media/<id>.jpg — bytes NEVER in the DB
    val remoteUrl: String?,
    val mimeType: String,
    val widthPx: Int,
    val heightPx: Int,
    val byteSize: Long,
    val capturedAt: Long,
    val uploadState: String,               // PENDING | UPLOADING | UPLOADED | FAILED
    val createdAt: Long,
    val updatedAt: Long,
    val deletedAt: Long?
)

@Entity(tableName = "ai_analyses", indices = [Index("entryId"), Index("urgency")])
data class AiAnalysisEntity(
    @PrimaryKey val id: String,
    val entryId: String,
    val mediaAssetId: String,
    val subject: String,                   // STOOL | VOMIT | BEHAVIOR
    val modelBundleVersion: String,        // "vision-1.0.0+kb-1.0.0+llm-gemini-flash-free" (or "+llm-gemini-nano" / "+llm-template")
    val resultJson: String,                // AnalysisResult, schema in §7.8
    val urgency: String,                   // MONITOR | VET_SOON | VET_NOW  (denormalized for querying)
    val confidence: Double,
    val userFeedback: String?,             // HELPFUL | NOT_HELPFUL | WRONG
    val createdAt: Long,
    val updatedAt: Long,
    val deletedAt: Long?,
    val syncState: String
)

@Entity(tableName = "outbox")
data class OutboxItemEntity(
    @PrimaryKey val id: String,
    val entityType: String,                // DOG | ENTRY | MEDIA | ANALYSIS
    val entityId: String,
    val operation: String,                 // UPSERT | DELETE
    val payloadJson: String,
    val attemptCount: Int,
    val lastAttemptAt: Long?,
    val lastError: String?,
    val createdAt: Long
)
```

**Rules:**
- Image bytes **never** go in Room. Files live in `filesDir/media/<assetId>.jpg`; the DB stores the path.
- Every syncable entity carries `createdAt` / `updatedAt` / `deletedAt` / `syncState`. **Deletes are soft** so they propagate.
- `id` is generated **client-side** (UUID) so an offline-created entry has a stable identity before it reaches Firebase. Firestore doc IDs == local IDs. No ID remapping, ever.
- Enums stored as `String` (`.name`), converted at the repository boundary. Never store ordinals.
- Write **explicit Room migrations** from day one. `fallbackToDestructiveMigration()` is banned in release builds.

### 5.2 Firestore schema (shared with iOS — must match exactly)

```
users/{uid}
  dogs/{dogId}                      // mirrors Dog, minus syncState
    entries/{entryId}               // mirrors JournalEntry; details stored as a nested map, not a JSON string
      analyses/{analysisId}         // mirrors AiAnalysis; result stored as a nested map
  media/{assetId}                   // metadata only: entryId, dogId, storagePath, mime, size, dims, capturedAt
```

Cloud Storage: `users/{uid}/dogs/{dogId}/media/{assetId}.jpg`

**Security rules:** a user reads/writes only under their own `uid`. Same for Storage. Write these; do not ship open rules.

**Indexes:** `entries` composite on `(deletedAt, occurredAt desc)` and `(type, occurredAt desc)`.

---

## 6. Sync Engine (offline-first)

**Principle: Room is the single source of truth for the UI. Firebase is a replica.** The UI never awaits the network. Do **not** use Firestore's own offline cache as the app's query layer — Room is needed anyway for grouping aggregates and local AI context lookups.

**Write path**
1. Mutation → write to Room immediately, `updatedAt = now`, `syncState = PENDING_UPLOAD`.
2. Insert an `OutboxItemEntity` in the **same `@Transaction`**.
3. UI updates via `Flow`. User is unblocked.
4. Enqueue a unique `SyncWorker` (`ExistingWorkPolicy.KEEP`) with a `NetworkType.CONNECTED` constraint. Also enqueue a periodic worker (15 min) as a safety net.
5. Media: upload the file to Cloud Storage **first**, get `remoteUrl`, **then** upsert the entry doc. An entry doc must never reference an un-uploaded media path.
6. Success → `syncState = SYNCED`. Failure → `Result.retry()`; WorkManager handles exponential backoff. After 8 attempts → `syncState = FAILED`, surfaced in Settings as "3 items failed to sync · Retry".

**Read path (pull)**
- On sign-in and on app start, query each collection for `updatedAt > lastSyncedAt[collection]` and merge. Persist the cursor per collection in DataStore.
- While the app is foregrounded, attach Firestore snapshot listeners for near-real-time multi-device updates; listener results go through the **same** merge path.

**Conflict resolution:** last-write-wins on `updatedAt`, per-record. If `remote.updatedAt > local.updatedAt` **and** local is `SYNCED` → take remote. If local is `PENDING_UPLOAD` → local wins and is re-pushed. `deletedAt != null` beats an older update.

**Clock skew:** `occurredAt` uses the device clock (it encodes user intent). `updatedAt` is written with Firestore `FieldValue.serverTimestamp()` and the server value is written back locally. Document this; it is the one place the naive approach breaks.

**Offline guarantee:** every feature except sync, Google Sign-In, and the *cloud* Tier-3 prose works with the network off. Photo analysis still runs offline end-to-end via tiers 1+2 (observations, urgency, and a templated write-up). Write an instrumented test that runs create-entry → analyze photo → view timeline in airplane mode and asserts a complete templated `AiAnalysis` is produced.

---

## 7. The AI Subsystem

### 7.1 Honest framing (read this before implementing)

A single LLM "trained only on dog data" that reliably grades a photo of stool is not a realistic v1. What is realistic, and what this spec mandates, is a **three-tier pipeline**:

| Tier | Job | Tech | Size |
|---|---|---|---|
| **1. Vision** | Look at pixels. Output *structured attributes* (consistency, color, contents, posture, gum color). The real visual judgment happens here. | Fine-tuned image classifier(s), LiteRT | 5–25 MB |
| **2. Knowledge** | Map attributes + dog context → candidate concerns with vet-reviewed source text. Deterministic rules + retrieval. | Rules engine + RAG over a bundled SQLite KB | 2–10 MB |
| **3. Language** | Turn tiers 1+2 into calm, plain-English guidance for *this specific dog*. Never invents facts; only rephrases retrieved content. | On-device Gemini Nano if present, else free-tier cloud (§7.5), else template — **$0 either way** | 0 MB on device |

Tier 3 is **optional and degradable**. It runs in the cloud, so it needs a network connection — but tiers 1+2 run entirely on-device and produce a complete, templated result on their own. If the device is offline, the call times out, or the user has opted out of cloud AI, the app **falls back to the Tier-2 template** and loses nothing but the polished prose. **Build tiers 1 and 2 first.** The app must be genuinely useful with the network off before Tier 3 is wired in.

> **Privacy design rule (this is the whole point of the three-tier split):** Tier 1 already turned the photo into structured attributes on-device. Tier 3 therefore sends **only text** — the structured findings, the retrieved KB passages, and the dog's profile. **In v1 the photo never leaves the phone**, and on Gemini Nano devices (§7.5) nothing leaves the phone at all. (A future opt-in "second opinion" path could send an image, but it ships disabled — see §7.5.)

### 7.2 `AnalysisEngine` orchestration

```kotlin
interface AnalysisEngine {
    suspend fun analyze(
        bitmap: Bitmap,
        subject: AnalysisSubject,          // STOOL | VOMIT | BEHAVIOR
        context: DogContext
    ): Result<AnalysisResult>
}
```

Pipeline:
1. **Preprocess** — orient (EXIF), center-crop to the detected subject, resize to model input, normalize.
2. **Quality gate** — reject blurry/dark/irrelevant images before inference (§7.4).
3. **Classify** — run the LiteRT model(s) for the subject → attribute distributions + calibrated confidence per head.
4. **Rules** — deterministic red-flag evaluation (§7.9). Runs **before** the LLM. Its output is authoritative.
5. **Retrieve** — embed the attribute summary, cosine-search the KB, take top-k (k=4).
6. **Generate** — if the LLM is available, prompt with the strict JSON contract. Else fill a template from the retrieved passages.
7. **Validate** — parse the LLM JSON; on schema failure, retry once with a repair prompt; on second failure, **fall back to the template**. Never show unparsed model output to the user.
8. **Persist** — write `AiAnalysisEntity`, link to the entry, enqueue for sync.

On-device inference on `Dispatchers.Default`; the cloud call on `Dispatchers.IO`. **Never** on the main thread. Whole pipeline target: **< 1s** for tiers 1+2 (the on-device result the user can always get). With the cloud Tier 3, budget a **6–8s timeout** on the network call; if it hasn't returned by then, ship the Tier-2 template result and quietly upgrade the card if the response arrives later. Show staged progress ("Looking at the photo…" → "Checking against your dog's profile…" → "Writing it up…") — a silent spinner reads as a hang. The on-device stages must render **before** the cloud call is awaited, so the user sees observations and urgency immediately.

### 7.3 Dog context injection (this is what makes it "intelligent about small vs. big, pup vs. old")

```kotlin
data class DogContext(
    val sizeClass: SizeClass,              // TOY | SMALL | MEDIUM | LARGE | GIANT
    val lifeStage: LifeStage,              // PUPPY | ADOLESCENT | ADULT | SENIOR
    val ageMonths: Int?,
    val weightKg: Double?,
    val breed: String?,
    val conditions: List<String>,
    val medications: List<String>,
    val recentRelevantEntries: List<EntrySummary>   // last 7 days, same type — CRITICAL
)
```

The context must genuinely change the output. Encode these as **rules in the rules engine**, not as hopeful prompting:

- **Puppy + diarrhea** → materially higher dehydration risk → escalate urgency one level vs. an adult with identical stool. Consider parvo if `ageMonths < 6` and vaccination status is unknown.
- **Toy/Small + not eating + vomiting** → hypoglycemia risk → escalate.
- **Large/Giant + unproductive retching + distended abdomen + restlessness** → **GDV/bloat pattern → `VET_NOW`, hard-coded, non-overridable.** This is the single most important rule in the app.
- **Senior + any new-onset symptom** → lower the threshold for `VET_SOON`.
- **Known condition** (pancreatitis, IBD, diabetes, kidney disease) → escalate matching symptoms one level.
- **`recentRelevantEntries`** — three loose stools in 24h is a different situation from one. The engine must count prior entries in the window and say so ("this is the 3rd loose stool you've logged in 24 hours"). *This is the feature that justifies having the journal and the AI in the same app.* Build it; do not skip it.

### 7.4 Capture UX (garbage in → garbage out)

CameraX capture screen must:
- Enable close focus; tap-to-focus with exposure lock; torch toggle.
- Show a **framing overlay** with subject-specific guidance ("Fill the circle with the stool. Include something for scale if you can.").
- Optional **scale reference** — prompt the user to place a coin or a shoe in frame. Gate behind a flag; nice-to-have.
- Run a **quality gate** via `ImageAnalysis` before capture is even allowed: blur (Laplacian variance), exposure (histogram clipping), and a **gatekeeper classifier** ("is this stool / vomit / a dog at all?"). Show a live "Hold still — too blurry" hint. On failure, refuse with a specific, actionable reason rather than confidently grading garbage.
- Capture a **3-frame burst** and pick the sharpest. Cheap; meaningfully better results.
- Gallery path: same quality gate. Strip GPS EXIF before storage/upload; preserve the capture timestamp.

### 7.5 Tier 3 — LLM (zero-budget: this stage must never cost a penny)

**Hard constraint: M7 has a $0 budget. The spec below makes a charge structurally impossible, not merely unlikely.** Tier 3 is pure polish — tiers 1+2 already produce a complete, safe result (observations, urgency, red flags, and a templated write-up). So Tier 3 is allowed to fail, be unavailable, or be skipped entirely, and the app is still whole.

Keep the same abstraction so any runner is swappable:

```kotlin
interface LlmRunner {
    val isAvailable: Boolean   // false when offline, opted-out, on an unsupported device, OR free quota is spent
    suspend fun generate(prompt: String, maxTokens: Int = 512): String
}
```

`ModelManager` selects a runner in this order — **each rung is $0**, and it falls to the next rung on any failure:

1. **On-device system model (preferred — free, private, infinitely scalable).** Where the OS provides a free system LLM — **Gemini Nano via AICore / ML Kit GenAI** on supported Pixel/Samsung devices — use `GeminiNanoRunner`. Nothing leaves the device, there is no per-call cost, and it doesn't consume any shared cloud quota. It's *not* a bundled/downloaded model, so no download problem. On devices that have it, this is the whole story.
2. **Free-tier cloud, with NO billing account attached (best-effort).** Where no on-device model exists, use the **Gemini Developer API free tier** through **Firebase AI Logic** (select the *Gemini Developer API* backend, **not** the paid Vertex AI backend). No API key in the app (it's trivially extracted from an APK); **App Check** (Play Integrity) guards the shared quota from abuse.
   - **The $0 guarantee: never attach a billing account / Cloud Billing to the Google project.** With no billing account, the API *cannot* charge you — once the free quota is used up it simply returns `429 RESOURCE_EXHAUSTED`. That error is not a problem; it's the designed fallback trigger (rung 3). Do not "upgrade to paid to remove limits." Do not enable Cloud Billing "just in case." The absence of a billing account is the safety mechanism.
   - **Honest caveat — the free tier is a *per-project* quota shared by all users, not per-user.** For personal use or a small beta this is genuinely free and fine. It does **not** scale: with many users the daily project quota empties and everyone drops to rung 3 for the rest of the day. That's acceptable (still $0, still a working app), but it isn't "free cloud AI for everyone."
   - **Free-tier data terms are looser than paid.** Assume Google may use free-tier request content to improve products. So on this rung: **text-only, always** (structured findings + KB passages + dog profile — never the photo), disclosed in the consent sheet (§7.7).
3. **On-device Tier-2 template (always available, always free).** Offline, opted-out, unsupported device, or `429` from rung 2 → render the templated write-up from the retrieved KB passages. No network, no cost, no failure mode.

**The "second opinion" image path is OFF in v1.** Sending a photo to a multimodal model both burns more quota and, on the free tier, has the data-use concern above. Leave the plumbing capable of it, but ship it disabled behind a flag; revisit only on a paid tier with data-protection terms.

**Model.** On the cloud rung, use a fast, small free-tier Gemini model (Flash-class) — Tier 3 only rephrases retrieved text, so a small model is correct and stays well inside free limits. Pin the model name in Remote Config so you can change it without an app update. Verify the current free-tier model list and limits at build time (they change).

**Do not train or fine-tune an LLM.** That costs money and time you don't have. Prompt + retrieved passages are more than enough for a rephrasing task.

**Cost-safety controls (all free to build; build them in M7):**
- **No billing account** on the Google project (the primary guarantee, above).
- **App Check (Play Integrity) mandatory** — an unprotected free endpoint gets scraped and your shared quota vanishes.
- **Global daily kill-switch.** A single project-wide counter (Firestore) that stops issuing cloud calls once you're near the free-tier daily ceiling, so you glide into rung 3 gracefully instead of spraying `429`s. Remote-config the threshold.
- **Per-user courtesy cap (default 30/day)** so one user can't drain the shared free quota for everyone. Server-authoritative counter keyed by `uid` + **UTC day**, incremented atomically **before** the call; changing the device clock can't reset it.
- **Cached results never re-call** — re-opening an analyzed entry reads from Room and counts against nothing.
- **Hard `maxTokens`** on every call.

### 7.6 Tier 1 (vision) and Tier 2 (knowledge) build plan

**Tier 1 — classifiers.** One multi-head model per subject beats one giant model.
- Backbone: MobileNetV3-Large or EfficientNet-Lite0, ImageNet-pretrained, fine-tuned. Export to LiteRT, int8-quantized. Target **< 25 MB, < 100 ms** with the NNAPI/GPU delegate (fall back to CPU/XNNPACK).
- `StoolClassifier` heads: `consistency` (7-class, Purina scale), `color` (7-class: normal-brown, black/tarry, red-streaked, yellow/orange, green, gray/greasy, pale), `contents` (multi-label: mucus, frank blood, worms, foreign material, undigested food, hair).
- `VomitClassifier` head: `type` (undigested food, bile/yellow, white foam, brown, red/blood, coffee-ground, green, contains foreign material).
- `BehaviorClassifier` heads: `posture` (normal, praying/prayer position, hunched, head-pressing, scooting, lame/three-legged, tense) **plus a `gumColor` head** (pink/normal, pale/white, blue/gray, yellow, brick-red) — **gum color is the highest-value triage signal available from a photo. Give it a first-class guided-capture flow of its own.**
- Every head outputs a **calibrated** confidence (temperature scaling on a held-out set). If max-class confidence < 0.55, the result is reported as low-confidence and the LLM tier is instructed to say so plainly.
- **Data is the real cost of this project, not the app code.** You need a labeled dataset — realistically 2–5k images per subject, labeled by or reviewed with a veterinary professional, deliberately diverse across lighting, surfaces (grass/pavement/snow/carpet/tile), and dog size. Curate ~300/class first to prove the pipeline end-to-end. **Never ship a classifier you haven't measured.** The metric that matters is **recall on the dangerous classes** (frank blood, black/tarry stool, coffee-ground vomit, pale/blue gums) — a missed red flag is far worse than a false alarm. Tune thresholds accordingly.
- A **gatekeeper head** ("is this stool / vomit / a dog at all?") stops the app confidently grading a photo of a sandwich.

**Tier 2 — knowledge base.** Bundle a vet-reviewed SQLite DB (as a Room prepopulated DB, `createFromAsset`):

```sql
CREATE TABLE kb_passage (
  id TEXT PRIMARY KEY,
  subject TEXT,             -- STOOL | VOMIT | BEHAVIOR | GENERAL
  attributes TEXT,          -- JSON: which attribute combos this passage applies to
  size_classes TEXT,        -- JSON array, or "*"
  life_stages TEXT,         -- JSON array, or "*"
  title TEXT,
  body TEXT,                -- 2-4 sentences, plain language
  urgency TEXT,             -- MONITOR | VET_SOON | VET_NOW
  source TEXT,              -- citation; MUST be shown in the UI
  embedding BLOB            -- float32 vector
);
```

Retrieval: SQL prefilter on attributes/size/life-stage, then cosine similarity over embeddings, top-4. Embeddings are generated **at build time** with a small sentence encoder; the same encoder ships as a LiteRT model (~25–90 MB) to embed the runtime query. **Every passage must have a `source`, and the UI must display it. If you can't cite it, it doesn't go in the KB.**

### 7.7 Tier lifecycle & availability

- The app ships with **Tier 1 + Tier 2 in the APK/AAB** (keep the base install small; total < 150 MB). These always work, on every supported device, **offline**, immediately after install. Moving Tier 3 to the cloud removes all on-device model-management machinery — no `ModelManager` downloads, no SHA verification, no `filesDir/models/`, no memory-unloading, no 6 GB-RAM gate, and it works fine on low-RAM devices.
- Enhanced Tier-3 prose is available when a runner is (§7.5): on-device Gemini Nano, **or** the free-tier cloud when online + not opted-out + the shared daily quota and the per-user courtesy cap both have room. `LlmRunner.isAvailable` reflects all of it. When it's false, the Analyze flow **still works** with the Tier-2 template — never block or hide the feature. On a device with Gemini Nano, none of the cloud/quota conditions apply — it's always available and always free.
- **Quota/cap-exhausted state (the "show a message when it's used up" requirement).** When the free cloud quota (or the per-user cap) is spent, or a `429` comes back, the analysis still completes on-device: full observations, urgency, red flags, and a templated write-up all appear as normal — **nothing about safety degrades, a `VET_NOW` still fires**. The only difference is a calm, non-blocking notice on the result card:
  > *"Today's free AI explanations are all used up. This analysis is still complete — enhanced write-ups are back tomorrow."*
  Keep the copy reassuring, not alarming: the user hasn't lost the analysis, only the prose polish. Use an inline banner on the card, **not** a dialog or a hard error. This is the natural home for a future "Upgrade for unlimited," but v1 ships **no paywall** — the fallback is simply the free template.
- Surface remaining per-user quota gently *before* exhaustion: once ≤ 3 remain that day, show a small "3 free AI explanations left today" hint on the Analyze screen. (Hide it entirely on Gemini Nano devices — there's no cap there.)
- **One-time consent.** The first time the *cloud* rung would be used, show a short sheet: what's sent (structured findings + your dog's profile as text — **never your photos** in v1), where it goes (Google's Gemini free tier via Firebase), a note that free-tier content may be used by Google to improve their models, and a toggle to keep everything on-device only. Mirror the toggle in Settings → AI. The Gemini Nano rung needs no such sheet (nothing leaves the phone).
- **Result caching.** Every analysis is persisted (`AiAnalysisEntity`) and rendered from Room. Re-opening an entry never re-calls anything. "Re-analyze" is explicit and counts against the per-user cap.
- `AiAnalysisEntity.modelBundleVersion` records the Tier-1/Tier-2 versions **and** which Tier-3 runner produced the prose (`+llm-gemini-nano`, `+llm-gemini-flash-free`, or `+llm-template`), so results stay interpretable.

### 7.8 `AnalysisResult` schema (shared contract — iOS must match this byte-for-byte)

```json
{
  "schemaVersion": 1,
  "subject": "STOOL",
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
  "urgency": "VET_SOON",
  "urgencyReason": "Repeated loose stools in a puppy within 24 hours risks dehydration.",
  "suggestedActions": [
    "Make sure fresh water is always available.",
    "Note whether your puppy is still playful and eating.",
    "Book a vet appointment in the next 24–48 hours; bring a fresh stool sample."
  ],
  "watchFor": ["Blood in the stool", "Repeated vomiting", "Lethargy or refusal to drink"],
  "sources": ["Purina Fecal Scoring System", "AAHA Canine Life Stage Guidelines"],
  "confidence": 0.74,
  "lowConfidence": false,
  "modelBundleVersion": "vision-1.0.0+kb-1.0.0+llm-gemini-flash-free",
  "disclaimer": "This is not a veterinary diagnosis..."
}
```

`urgency` ∈ `MONITOR` | `VET_SOON` | `VET_NOW`. The UI keys its color and layout prominence off this field.

### 7.9 Safety (non-negotiable)

- **Hard-coded red flags** that force `VET_NOW` regardless of what any model says:
  - Stool: frank blood; black/tarry (melena).
  - Vomit: blood; coffee-ground appearance; repeated (>3 in 24h, counted from the journal); unproductive retching.
  - Behavior: pale/white/blue/gray gums; head-pressing; suspected bloat pattern (§7.3); collapse; seizure tag.
  - Puppy < 4 months with diarrhea + vomiting + lethargy.
- **The LLM may never lower an urgency set by the rules engine.** Enforce this in code, after generation. If the LLM's JSON says `MONITOR` and the rules say `VET_NOW`, the rules win, and you log the disagreement for later analysis.
- `VET_NOW` UI: full-width error-container card, "Find a vet near me" (implicit `Intent` to Maps), "Call your vet" (if a number is saved). **No AI prose above the fold — the action comes first.**
- A **persistent, non-dismissible disclaimer** on every analysis card: *"PawJournal is not a veterinarian and cannot diagnose. When in doubt, contact your vet."*
- 👍 / 👎 feedback on every analysis, stored in `userFeedback` and synced — that is your evaluation dataset for v2.
- The word "diagnosis" must not appear in any user-facing string except in the disclaimer. Never claim certainty.

---

## 8. Permissions & Privacy
- `CAMERA` only. Use the **Photo Picker** (`PickVisualMedia`) so **no storage permission** is needed. Request `CAMERA` at point of use, never at launch, with a rationale.
- `POST_NOTIFICATIONS` (SDK 33+) only if reminders are enabled.
- Strip GPS EXIF from every image before storage/upload.
- Complete the Play Data Safety form honestly (Firebase collects identifiers; photos are uploaded to Storage; **the free-tier cloud rung (Gemini Developer API via Firebase AI Logic) processes analysis text — no photos in v1**).
- **Cloud AI disclosure:** the in-app consent (§7.7) and Data Safety form must both state that structured findings + the dog profile (text) are sent to a third-party model on the cloud rung, and that **free-tier content may be used by Google to improve their models**. In v1, photos are never sent to the cloud — say so plainly. The Gemini Nano rung sends nothing off-device; reflect that distinction.
- Settings → "Delete all my data" must actually delete: Room DB, media files, Firestore docs, Storage objects. (Cloud LLM calls are stateless per §7.5 — no separate per-user store to purge, provided your proxy doesn't log prompts; if it does, purge those too.)
- No analytics SDK beyond Firebase Crashlytics in v1.

---

## 9. Build Order (milestones for Claude Code)

Work in this order. Each milestone must build, pass tests, and be demoable on its own.

- **M1 — Foundation.** Multi-module Gradle skeleton, version catalog, Hilt, Room schema + migrations, repositories, design system. Seed-data generator (500 fake entries). No Firebase yet.
- **M2 — Timeline.** The Day/Month/Year grouped screen with sticky headers, collapsible sections, counts, search, empty states. Benchmark at 10k entries. *This is the app's spine — get it right before anything else.*
- **M3 — Composer + Entry Detail.** All entry types, quick-add chips, photo attach (Photo Picker only), local media store.
- **M4 — Firebase + Sync.** Anonymous auth, Firestore mapping, outbox, WorkManager, conflict resolution, security rules. Airplane-mode instrumented test.
- **M5 — CameraX + Quality Gate.** Custom capture, tap-to-focus, framing overlay, live blur/exposure hints, burst-pick-sharpest.
- **M6 — AI Tiers 1 & 2.** LiteRT classifiers (**start with a stub classifier returning fixed outputs** so the full pipeline can be built and tested before real weights exist), rules engine, red flags, KB + retrieval, templated result rendering, `AiAnalysis` persistence, result card UI.
- **M7 — AI Tier 3 ($0).** `LlmRunner` interface; `GeminiNanoRunner` (on-device, preferred) + free-tier Firebase AI Logic runner (**Gemini Developer API backend, no billing account on the project**); App Check (Play Integrity); runner-selection ladder (on-device → free cloud → template); one-time consent + Settings toggle; prompt + JSON validation + repair; **template fallback on offline / opt-out / unsupported device / `429`**; global kill-switch + per-user courtesy cap; result caching. Photo "second-opinion" path stays disabled behind a flag.
- **M8 — Insights, Settings, Export, Google Sign-In.** Polish.

**In M6, build against a stubbed classifier.** Do not let the ML dataset problem block the app's architecture.

---

## 10. Acceptance Criteria

1. Timeline switches Day → Month → Year with no dropped frames at **10,000 entries** (verify with Macrobenchmark); sections collapse and show correct counts.
2. With the network disabled: create an entry with a photo, run an analysis, view it in the timeline. Re-enable the network → it appears in Firestore within 30s, **exactly once** (no duplicates from WorkManager retries).
3. Editing the same entry on two devices while both are offline, then reconnecting, converges to the later `updatedAt` on both, with no duplicates.
4. Analyzing a photo of a *sandwich* returns "I don't think this is a photo of stool" — not a confident stool grade.
5. A blurry photo is rejected at the quality gate with an actionable reason.
6. A stool photo with frank blood produces `VET_NOW` **with the network off** (rules run on-device, before any cloud call).
7. A Great Dane with `unproductive retching` + `distended abdomen` behavior tags produces `VET_NOW` with a bloat warning, and the cloud LLM cannot downgrade it.
8. Identical inputs to the Android and iOS builds produce the **same `urgency` and the same `observations`** (LLM prose may differ).
9. In airplane mode, analyzing a photo still produces a complete `AiAnalysis` (observations + urgency + templated write-up), on a 4 GB-RAM mid-range phone. Re-enabling the network does **not** silently re-send the photo.
10. With the "Cloud AI" toggle off, no analysis makes a network request to the LLM; results come entirely from tiers 1+2.
11. When the free quota/cap is exhausted (or a `429` is returned), analyzing a photo still produces a complete result (observations + urgency + templated write-up), a `VET_NOW` red flag still fires, and the card shows the "free explanations used up" notice — no dialog, no lost analysis. The per-user counter cannot be reset by changing the device clock.
12. **Budget guarantee:** the Google project has **no Cloud Billing account attached**, verified on the release checklist; therefore no Tier-3 usage can produce a charge. On a Gemini Nano device, the cloud rung is never invoked at all.
13. Every analysis card shows a source citation and the disclaimer.
14. No ANR: no inference, no file I/O, and no Firebase/cloud-AI call on the main thread (verify with StrictMode in debug builds).

---

## 11. Open Questions for the Product Owner

1. **Where does the training data come from?** This is the project's critical path, not the app code. Is there a veterinary partner who can label images?
2. **Monetization & budget — decided for v1: free, and $0 to operate** (§7.5, §7.7). Tier 3 runs on-device (Gemini Nano) where possible, else the Gemini **free tier with no billing account attached** (so it cannot bill), else the on-device template. This means: at scale, the shared free quota empties and users get templates instead of prose — a deliberate, acceptable $0 trade-off, not a bug. The only future decision is if/when you're ready to *spend* money: attaching billing to lift the shared quota, or a paid "unlimited" tier. Until then, **do not attach a Cloud Billing account to the project.**
3. Should `VET_NOW` results generate a **PDF summary** to hand to a vet? (Strongly recommended for v2 — the journal history is the real differentiator over a generic AI chatbot.)
4. Multi-dog households: is a **shared/family account** on the roadmap? The schema allows it; the auth flow doesn't yet.
5. Any jurisdictions of concern? Some regions regulate veterinary-adjacent advice; the disclaimer copy likely needs legal review before launch.
