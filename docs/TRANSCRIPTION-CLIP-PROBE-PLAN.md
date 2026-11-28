# Range Transcription

## Objective

Select a portion of the timeline, or a clip, and see its transcript. Words already recognized appear at once. Any part not yet recognized is transcribed, and only that part.

This is one operation: show the coverage a range already has, then fill its gaps. It has no separate per-clip transcript type, no separate temporary transcript mode for ordinary reusable media, and no promotion ladder. A clip's transcript is just a range query. Session-only results are an exception for streams whose evidence cannot safely support app-wide caching.

## Model

### Coverage is per source, results are per settings

- **Coverage** belongs to a recognized source: a media fingerprint, audio stream and channel. It is the set of source-time intervals for which some recognized result exists.
- **A result** is produced by one set of recognition settings: engine, model, language and diarization.

So one interval can be covered by several results, for example Parakeet and Qwen3. Coverage grows as ranges are filled. Whole-file transcription fills every interval.

Today coverage is one value per track (`TranscriptCoverage`, `TranscriptDocument.swift:18`), and a cached result must span the whole track: `TranscriptRecognitionCache.Artifacts.belongs(to:)` compares its duration with `track.duration` (`TranscriptRecognitionCache.swift:15-19`). Both must change:

- Add the recognized intervals to each track, each carrying its provenance (see Per-interval provenance).
- Accept cached results that cover only part of a track.

This lets the UI distinguish four states:

- Transcribed.
- Transcribing.
- Not transcribed.
- Transcribed with no words (no measurable audio activity, or audio activity with no recognized words, as reported by cached activity levels in `SidecarTranscript.swift`).

### Existing transcripts count as coverage

Whole-file transcripts that exist today, whether attached to a project or cached as whole-track results, count as coverage of their full interval. They are not converted to chunks or recognized again. Their word IDs and every edit that refers to them stay unchanged.

### Recognition runs in fixed source-aligned chunks

New recognition always runs on a fixed grid in source time, for example 30-second chunks with a few seconds of overlap on each side. A chunk is keyed by the existing per-track recognition key plus its position on the grid:

```text
(per-track recognition key, "chunk-v1", chunk length, overlap, chunk index)
```

The per-track recognition key already identifies the source and the settings. It is the digest of `keyValues` (`TranscriptJobProvider.swift:369-391`) plus the model revisions (`TranscriptJobProvider.swift:356-363`):

- PCM and session format versions,
- provider version (or shared cache revision),
- engine, model and language,
- effective diarization (off for isolated mics) and the expected speaker count,
- platform,
- stream evidence, staged channel and stream index.

It includes no project placement (offset), role or speaker label, so chunks are reusable across projects. It has no duration either. Whole-track results are matched on duration separately, by `belongs(to:)`, and a chunk is matched on its grid position instead. This key is distinct from the job session fingerprint (`TranscriptJob.swift:417-444`), which covers project placement and is not a cache key.

Stream evidence must describe the complete source stream and must not be replaced by evidence from only the staged chunk.

For Apple Speech without a shared cache revision, the platform value is the OS version string. After a macOS update, new fills therefore get new keys and sit next to chunks recognized under the earlier version. The coverage policy (any settings count as coverage) keeps the older chunks visible, and per-interval provenance records which version produced each.

### Streams without reusable evidence

Only streams with complete content evidence can use the app-wide store:

- The runner keeps recognition for other streams inside the job (`TranscriptJobRunner.swift:69-71`).
- The sidecar refuses to cache without fully indexed stream evidence (`SidecarTranscript.swift:60`).

Before the first fill on a stream without reusable evidence, index the stream to produce complete evidence. Show this as part of the fill's progress. If indexing fails or the media can't be fully indexed, keep the fill's results in a session-only cache. The pane and coverage strip label that coverage as not saved, and it is discarded when the project closes.

The grid fixes several problems at once.

- **Reuse is automatic.** Moving a selection by one frame maps to the same chunks, so overlap reuse needs no special case.
- **The overlap replaces context padding.** No "outside the requested range" words need rendering.
- **Results appear incrementally,** one chunk at a time.
- **Whole-file and range transcription can share one code path** (Phase 3).
- **Cancellation and retry happen per chunk.**

Chunk results have an atomic publication lifecycle:

```text
requested → staging → recognizing → validating → published
```

Only a published result contributes to coverage. Cancellation, stale media, malformed provider output, and partial writes leave no covered interval.

Publication is an atomic rename of the finished artifact into `Results/<chunk key>/<digest>`. This follows the existing store, where each file is immutable and named by its content digest (`readArchive` checks digest == filename, `TranscriptRecognitionCache.swift:239-251`). Coverage is found by listing chunk directories. No separate mutable index is shared between the app, CLI and MCP processes. An in-memory or on-disk index may cache that listing, but it must be rebuildable from the directory and is never authoritative.

Only one artifact may claim a given chunk key. Publication takes an atomic claim for the key before making the artifact visible. A concurrent or later result for the same key is rejected as a duplicate or retained as an unselected diagnostic artifact. Coverage resolution always selects the claimed artifact, so directory order and filesystem timing cannot change the transcript shown.

The artifact holds only content-determined data: the words, activity levels, chunk identity and provider revision. Nothing time-varying, such as completion time, goes inside it, because that would change the digest. Use the file's modification date when a time is needed.

### Stitching

Each chunk's words are moved back to absolute source time. A provider timestamp of zero in the chunk starting at 01:12:30 means 01:12:30 in the source.

Where two adjacent chunks overlap, stitching **splices** them rather than merging word by word. The two chunks split and time the same speech differently (for example "gonna" against "going to", or shifted boundaries), so there is no reliable way to match a word in one chunk with its counterpart in the other.

1. Within the overlap, collect the gaps between words in both chunks: points where neither chunk has a word in progress.
2. Choose the gap nearest the boundary between the two chunk cores (the core is the chunk minus its overlap). Break ties toward the earlier time.
3. Take every word that ends at or before the cut from the earlier chunk, and every word that starts at or after the cut from the later chunk.
4. If the overlap has no common gap (continuous speech), cut at the core boundary instead. Take the earlier chunk's words whose midpoint is before the cut, and the later chunk's words whose midpoint is at or after it. Mark both words next to the cut as low confidence at the boundary.

The splice uses no confidence ranking and needs no matching of words between chunks. It depends only on the two chunks' content, so stitching the same chunks always gives the same words. Each side of the cut keeps the result with more context. Providers that return only cue-level timing are spliced the same way at cue boundaries, and the result is marked as cue precision.

### Word identity

Word IDs come from the provider today (`TranscriptNativeSession.Word.id`, `TranscriptNativeSession.swift:112-125`). Transcript edits refer to `attachment_id` and first and last word IDs (`TranscriptEdit.swift:22-42`). For chunked results:

- **Namespace provider IDs by chunk:** `<chunk key>/<provider word id>`. A cached chunk never changes, and stitching is deterministic, so these IDs stay stable as other chunks fill in around them.
- **Edits always anchor to word IDs.** Binding happens before any durable reference (see Binding) and adds every uncovered interval it needs with chunk-namespaced IDs. Every word an edit touches is therefore already in one attachment with an ID. No source-range fallback is needed. Existing attachment words stay authoritative and keep their IDs.

### Per-interval provenance

Today a document records one `provenance` (model, language), one `jobID` and one `fingerprint` (`TranscriptDocument.swift:337-368`). An attachment that combines a whole-file result with chunks from other settings cannot say which words came from which.

The per-track interval list (see Coverage) records provenance for each interval:

- the source-time range,
- the result key (a chunk key, or the whole-track recognition key),
- engine, model, model revision and language,
- whether speakers are reconciled.

This is the same schema change as interval coverage, not a second one. Document-level `provenance` remains for existing single-result documents and is the fallback when a track has no interval list.

### Timeline mapping

A selection is a timeline range. It can cross several clips, files, trims or repeats of the same source material. To resolve it:

1. Map the selection into source segments (one per clip, each with its file, stream, channel and source range).
2. Map each segment to the chunks that cover it.
3. Find the chunks that are missing.

Each resolved segment carries its effective audio stream and channel. A selection crossing clips with different configured tracks becomes multiple source requests. The operation must not silently choose one stream for all clips.

`TranscriptProjection` already maps source time to timeline time through track origins and binding offsets (`TranscriptProjection.swift:549-634`). The display stitches each segment's words in timeline order, so the same source words appear once for each use.

There is no "program mode" that recognizes the mixed timeline audio as one stream. That output would not belong to any source, so it could never be reused.

## Storage, display and binding

### Where results live

Recognized chunks go in the app-wide results store, which is keyed by chunk key (or whole-track recognition key) and lives outside any project (`Application Support/MPCut/Transcript Claims/Results/<key>/`, `TranscriptRecognitionCache.swift:253-257`). Streams without reusable evidence are the exception (see Streams without reusable evidence). Filling a range therefore does not:

- modify the `.cut` file,
- advance the transcript revision,
- add edit history,
- require saving the project.

The same chunks serve every project that uses the same media.

### Display needs a new store-backed path

Today the transcript pane shows only project attachments:

- `LiveTranscriptController` builds its index from an attachment (`LiveTranscriptController.swift`, `IndexKey`).
- `TranscriptPane` picks among `controller.state.attachments`.

An attachment is content-addressed: `TranscriptAttachment.resultID` is `asset.sha256`, the digest of the encoded document, which is embedded in the project archive (`TranscriptStore.swift:4-27`).

Range transcription therefore needs a **store-backed live source** for the pane. It builds a `TranscriptIndex` from the coverage and results in the store for the project's media, without an attachment. Read-only actions work on it unchanged:

- search,
- play,
- copy quote,
- export.

### Binding happens when a durable reference is made

Some actions create references that must survive:

- a transcript edit,
- a named select made from words,
- an explicit **Attach Transcript**.

Such an action first **binds** the covered results. This creates or updates a `TranscriptAttachment` that snapshots a document of the coverage at that moment. Binding is a normal project mutation: it advances the revision, is recorded in history, and is undoable.

Later fills do not change a bound attachment, since its digest would change. Instead the pane shows **Update Attachment** whenever the store holds coverage that the attachment lacks. Binding again keeps the existing word IDs (see Word identity), so edits that refer to them stay valid.

When an attachment is updated, its existing words remain authoritative for intervals already present in the attachment. New store coverage is appended only for uncovered intervals. A newer result never silently replaces bound wording, timing, speaker assignments, or word IDs. Replacement is a separate explicit recognition action.

If a durable action selects a range with uncovered intervals, MPCut ensures those intervals first. Binding proceeds only after the required chunks are published, or reports the missing intervals and leaves the project unchanged if recognition fails or is cancelled.

## Coverage policy

- Show all existing coverage for the range, whatever settings produced it.
- Fill only the gaps, using the current default settings.
- Never recognize covered intervals again unless the user explicitly asks to transcribe again with different settings.
- If several results cover an interval, show the one bound to the project. If none is bound, show the result matching the current settings when available, then the most recently selected settings for that source in the current session. Keep the others available. Do not use filesystem listing order to choose a result.

## Speakers

Diarizing each chunk on its own gives inconsistent speaker IDs across chunks. Choose one approach for Phase 3:

1. Recognize range fills without diarization. Keep speaker labels for full transcription and for tracks with a known role (an isolated mic with a named speaker).
2. Diarize each chunk, then reconcile speakers across chunks with speaker embeddings, where the engine provides them.

Until that is decided, mark speaker labels in range-filled results as unreconciled. A range result may report speaker activity without claiming that speaker IDs are consistent across chunks.

## GUI

### Triggers

- **Selection:** the In/Out marks. Dragging with the range tool already sets them (`EditorModel.selectRange`, `EditorModel.swift:2856-2871`), and so do the mark commands. Watching the marks covers both.
- **Clip:** a clip context-menu item, **Transcribe Clip**, uses the clip's timeline range. While the transcript pane is open, selecting a clip shows its covered words.
- **Gate:** marks also drive editing and export, so fill automatically only while the transcript pane is open. Automatic filling is on by default. One setting, **Transcribe selection automatically**, turns it off. With the pane closed, or with the setting off, **Transcribe Selection** (in the menu and as a shortcut) does the same thing on demand.

Start when the marks settle (on mouse-up or after a mark command), not during a drag.

### Behavior

1. The transcript pane scrolls to the selection and shows the words already covered right away.
2. Each missing chunk shows an inline "Transcribing…" placeholder, which is replaced when the chunk finishes.
3. When the selection changes, re-prioritize the queue toward the new range. Do not cancel running chunks merely because the selection moved. An explicit user cancellation cancels work that has not published, while completed chunks remain cached.
4. Use the last-used engine and language. Take the stream and channel from each clip's configured transcript track, falling back to the last-used stream only when a clip has none (see Timeline mapping). No sheet appears by default. Option-click or **Transcribe Selection With…** opens the settings.
5. For a very long selection (for example over 30 minutes), show the chunk count and progress in the status bar. Do not ask for confirmation.

### Coverage strip

Draw a thin strip under the timeline waveform:

- solid where transcribed,
- animated where transcribing,
- empty where not transcribed.

## CLI and MCP

Expose the same entry point:

```text
ensureTranscribed(target, range, options) -> coverage + words
```

Its parts:

- `target` is a source, or a timeline range or clip in a project.
- `range` is optional and defaults to everything.
- The result reports `covered`, `requested`, `filled`, `in_progress`, and `failed` intervals.
- For timeline targets, the result includes resolved source segments, their stream and channel choices, and the timeline occurrences they produce.

It never binds. Binding is a separate, explicit operation.

It follows the existing job pattern (`MCPAnalysisJobs.swift`):

- **MCP:** `ensureTranscribed` returns at once with the current coverage, the words already covered, and a job handle when any chunk is still pending. `in_progress` lists the pending intervals. Callers poll or wait on the job, and a final status reports the `filled` and `failed` intervals.
- **CLI:** blocks until every requested chunk is published or failed, prints progress, then prints the final result. `--no-wait` returns the MCP-style immediate result instead.

## Implementation phases

### Phase 1: core

- Add recognized intervals with per-interval provenance to transcript tracks, and make the cache accept results that cover part of a track.
- Treat existing whole-file results as full coverage.
- Add chunk keys derived from the per-track recognition key, bounded staging (seek to the chunk and decode only it), and restoration of absolute timestamps.
- Index streams that lack reusable evidence before their first fill, falling back to a session-only cache.
- Add splice stitching and chunk-namespaced word IDs.
- Add atomic chunk publication by rename into the digest-named store. Any listing index must be rebuildable.
- Add timeline range → source segments → missing chunks resolution, with each segment keeping its own stream and channel.
- Confirm attachment merge behavior preserves existing word IDs and bound wording.
- Tests:
  - offsets and clamping at media start and end,
  - splices at a common gap, and at the core boundary during continuous speech,
  - chunk keys unchanged across projects that place the same media differently,
  - a stream without reusable evidence (indexed first, or kept session-only),
  - one-frame selection changes reusing the same chunks,
  - stale media fingerprints,
  - selections across several clips and repeated source,
  - explicit cancellation before publication,
  - existing whole-file transcripts showing as covered with unchanged word IDs.

### Phase 2: entry point and GUI

- Add `ensureTranscribed` and use it from the GUI, CLI and MCP.
- Add the store-backed live source for the transcript pane.
- GUI:
  - triggers from the marks and from clips,
  - the gate on the pane being open,
  - instant display of covered words, with gap placeholders,
  - queue re-prioritization,
  - the coverage strip.
- Add binding on the first durable reference, and **Update Attachment**.
- Verify that filling a range leaves the `.cut` file and transcript revision unchanged, and that binding changes them only through normal history.

### Phase 3: unification and polish

- Move whole-file transcription onto the chunk path.
- Decide and implement the speaker policy.
- Decide project binding for plain sequences (see open questions).

## Open questions

- **Bounded staging.** Confirm that the current staging (`TranscriptAudio.swift`, `transcript_pcm.c`) decodes the whole stream, and work out how much effort seeking to a chunk needs.
- **Results eviction.** Pruning seems to remove only abandoned claim lock files (`TranscriptRecognitionCache.swift:466-486`). Confirm whether `Results/` is subject to the storage cache limit or other eviction. The live source must handle eviction (the interval reverts to "not transcribed"). Bound attachments are unaffected, since they embed their document.
- **Recognition-key invariant.** Test that the per-track recognition key always includes complete source identity and stream evidence. A change to source identity must produce a different key even when project placement is unchanged.
- **Stream evidence scope.** Confirm that a track's `evidence` describes the whole stream and does not change with the staged range. If it does change, chunk keys must use the whole-stream evidence.
- **Indexing cost.** Measure how long producing complete stream evidence takes on a long recording. Fill latency matters, so for a two-hour file it decides whether indexing up front is acceptable or whether the session-only fallback becomes the common case.
- **Sequence project binding.** Adding transcripts to a plain `.sequence` project upgrades it to a `stillSequence` (`CutProject.swift:141-160`). Range filling avoids this because it never writes project state. Binding has three options:
  1. Accept the upgrade.
  2. Add transcript state to sequence projects.
  3. Keep bindings in a sidecar.
- **Chunk length.** 30 s with 3 s overlap is a starting point. Measure each engine's accuracy at boundaries and its per-chunk overhead before fixing the value. Length and overlap are part of the key, so changing them later only stops reuse of older chunks.
- **Engine context.** Check whether any engine loses accuracy without preceding text (for example language detection on short chunks). If one does, pin the language for range fills, or pass the previous chunk's text.

## Decisions to preserve

- Coverage is per source (fingerprint, stream, channel). Results are per settings.
- Chunk keys are the per-track recognition key plus grid geometry and chunk position. They never include project placement.
- Only atomically published chunks count as coverage. The digest-named store is authoritative, and any index is derived from it.
- Adjacent chunks are spliced at one cut point per overlap, never merged word by word.
- Every covered interval carries its own provenance.
- Edits anchor to word IDs only. Binding ensures every word an edit touches has one.
- Stream and channel are resolved per clip, never imposed across a selection.
- Existing whole-file transcripts count as coverage. They are not chunked again and their word IDs do not change.
- New recognition runs on a fixed source-aligned chunk grid.
- Recognized chunks live in the app-wide store. Filling a range never modifies the project.
- The pane can show store-backed coverage without an attachment. Binding happens on the first durable reference, through normal history.
- Absolute source timestamps are restored after recognition.
- Chunked word IDs are namespaced by chunk and stay stable.
- Existing coverage is shown whatever settings produced it. Only gaps are filled automatically.
- Per-clip transcripts are computed queries, never stored records.
- Existing bound words remain authoritative when store coverage grows. Updating an attachment appends uncovered intervals and preserves existing IDs.
- A chunk key has at most one selected published artifact. Duplicate results cannot be chosen by directory order.
