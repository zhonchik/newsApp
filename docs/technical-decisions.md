# Technical decisions for Current

This record describes architecture and implementation constraints inferred from the code, regression tests, repository instructions, and merged changes through `479fac2`. User-visible contracts are recorded in [Product decisions](product-decisions.md).

## T1. On-device architecture and Apple targets

Use SwiftUI and SwiftData for the iOS, iPadOS, and macOS app. Fetch feeds and articles from the client with URLSession. Parse RSS and Atom with XMLParser, use SwiftSoup for HTML and public Telegram previews, and run bundled Mozilla Readability in an isolated WebKit document. The standard workflow requires no hosted reader service or API key.

Generate the Xcode project from `project.yml`. `Current` uses automatic CloudKit configuration with provisioned entitlements. `CurrentLocal` uses `LOCAL_ONLY`, disables CloudKit, and has its own bundle identifier. The supported deployment targets are iOS 17 and macOS 14.

Evidence: [project.yml](../project.yml), [CurrentApp](../App/CurrentApp.swift), and [FeedService](../App/FeedService.swift).

## T2. Separate library metadata, cached payloads, and local reading history

Use SwiftData for subscriptions, article metadata and positions, and the last selected queue article. Derive story identity from the publisher URL by dropping fragments and known tracking parameters while preserving meaningful query items. Consolidate duplicates and filter duplicate identities from visible snapshots. Store chronological ordering for new arrivals through queue positions and first-open ordering through read positions.

Use the local disk cache for article bodies and media. Migrate legacy bodies in batches and preserve article links and metadata during cache eviction. Keep the active root, linked documents, and per-visit offsets in a separate, atomically written local reading-session file. Use distinct visit keys so repeated URLs and late scroll callbacks cannot overwrite another visit.

Evidence: [Models](../App/Models.swift), [LibraryWorker](../App/LibraryWorker.swift), [ArticleIdentity](../ReaderContent/ArticleIdentity.swift), [ReaderHistory](../App/ReaderHistory.swift), [ReaderState](../App/ReaderState.swift), and [LibraryCacheTests](../Tests/ReaderRuntimeTests/LibraryCacheTests.swift).

## T3. Keep expensive work off the UI path

Open the store and prepare startup content asynchronously. Check saved history and launch cache early, with a legacy body lookup available before a full library scan. Publish immutable snapshots from the library worker to the UI. Keep WebKit and UI operations on the main actor. Use actors for fetching, preparation, cache work, and background model access. Batch imports, coalesce concurrent refresh work, and guard against stale navigation and rendering results. Keep refresh and cache warmup off the critical path for displaying saved content.

Evidence: [CurrentApp](../App/CurrentApp.swift), [LibraryWorker](../App/LibraryWorker.swift), [ReaderState](../App/ReaderState.swift), [ArticlePreparation](../App/ArticlePreparation.swift), and merged PRs `#8` and `#9`.

Keep bulk feed processing off the main actor. Refresh status and unread-count changes should update the toolbar independently of the open article. Reuse the article presentation when its document and rendering settings are unchanged. Wait for a pause in scrolling before starting optional prefetch, and let on-demand article loads proceed independently of that pause.

Evidence for feed refresh isolation is in [ReaderState](../App/ReaderState.swift), [ReaderView](../App/ReaderView.swift), and [the feed-refresh regression test](../Tests/ReaderRuntimeTests/ReaderHistoryTests.swift).

The scrolling regression reported during PR #17 reinforces this constraint: language detection and hyphenation belong in background page preparation, with immutable results reused by the native view. Apply the [scrolling and rendering performance rules](../AGENTS.md#protect-scrolling-and-rendering-performance) to future rendering changes. This clarification follows the user's request to prevent recurrence; commit `99a1050` moves hyphenation out of view evaluation. On-device performance verification remains distinct from functional tests.

Scroll offsets are non-published bookkeeping; navigation continues publishing document changes. Serialize history snapshots and atomic writes on a dedicated actor, rejecting older revisions. Prepare attributed text alongside hyphenation and reuse it during view updates. Native images use declared proportions while loading, with a temporary 16:9 placeholder when dimensions are unknown, then adopt the decoded image’s intrinsic proportions. Following the user’s original-image request, prefer explicitly linked image files and the largest valid srcset candidate, retain the existing source when no original is identified, and use that original as the source for local resizing under T5. Keep the eager article stack for predictable scroll restoration; avoid repeated content preparation within it.

Schedule native photos and posters as they approach the viewport while preserving full article layout for scroll restoration. When opening at the top with a leading photo and a known display width, overlap its request with text preparation. WebKit assigns width-aware image URLs at document end so first-frame notification and deferred embeds can proceed independently. Keep article formatting and prefetch HTML parsing off the actor that serves visible image lookups. Publish only the current preparation result.

Evidence: the user's request to address all four rendering risks, [ReaderHistoryWriter](../App/ReaderHistory.swift), [ReaderPage](../App/ReaderPage.swift), and [NativeArticleView](../App/NativeArticleView.swift). Device profiling remains required to quantify scrolling improvements.

## T4. Share content rules across native and web rendering

Use format semantics and user settings for extraction, sanitization, and media normalization. Follow the feed-agnostic policy in [AGENTS.md](../AGENTS.md). Preserve story boundaries and run formatting and filtering against the document being presented. Reuse formatted bodies only when the source content, filters, and the cache state that actually affects the generated markup still match. Poster and video availability can change the markup. An ordinary photo entering the cache uses the same deferred URL and should reuse the formatted body.

Render supported content as native blocks and fall back to a sanitized WebKit document for richer markup such as tables and glossary popovers. Direct-video articles also use WebKit so built-in controls and posters share a persistent player with preload disabled; this implements the user’s request to remove separate previews. Keep publisher scripts disabled. Allow controlled YouTube embeds and route links through the reader's navigation policy. Apply scroll capture and restoration in both renderers.

After the current article displays, the reader may prepare the first official YouTube embed in each of the previous and next cached queue articles without autoplay. Use the [IFrame Player API](https://developers.google.com/youtube/iframe_api_reference#cueVideoById) to cue the video on readiness. A cued state confirms preparation, not thumbnail paint. Fall back to the standard embed if setup fails or times out. Keep the reader responsive while preparation runs. Native layouts mount each prepared player behind the reader at the article column width and transfer it to the matching block on its first layout. Additional players still wait until they approach the viewport. Web layouts keep the upcoming document mounted behind the current page. This can contact YouTube before selection. Keep mixed direct-video pages on the normal preparation path so poster and video cache decisions stay current. Reuse the mounted view only for matching content, filters, palette and render version. Defer other embeds and photos until selection and keep speculative work out of reading history and the saved formatted body. See [HybridArticleReader](../App/HybridArticleReader.swift) and [ReaderPresentationTests](../Tests/ReaderRuntimeTests/ReaderPresentationTests.swift).

Evidence: [ReaderPage](../App/ReaderPage.swift), [NativeArticleBody](../App/NativeArticleBody.swift), [ArticleWebView](../App/ArticleWebView.swift), [MediaCache](../App/MediaCache.swift), and [ReaderContent](../ReaderContent/ReaderContent.swift). Historical WebKit-only descriptions in the README predate the hybrid renderer.

## T5. Bound media caching and preserve working files on refresh

Apply least-recently-used eviction to managed content and media. Cap an individual cached media file at 80 MiB and also respect the available cache budget. Resolve normalized media URLs consistently across parsing, cache lookup, and rendering. After feed import, schedule image and poster warmup for new article URLs and revised Telegram posts. Repeated unchanged items skip warmup. Reloading article text reuses available media. Direct videos can stream and use byte-range requests for seeking, with background caching triggered by playback. Preserve cached media if forced refresh fails. YouTube player storage is separate from the managed cache.

Warm unread article bodies and their original images and posters with at most two articles in flight. Persist pending work separately from evictable payloads so retries can resume across launches and during iOS processing tasks. Failed attempts back off from one minute to thirty minutes until the story is cached or opened. Opening a story still allows its initial image pass to finish.

Evidence: [MediaCache](../App/MediaCache.swift), [MediaRequest](../ReaderContent/MediaRequest.swift), [MediaURL](../ReaderContent/MediaURL.swift), [NativeArticleView](../App/NativeArticleView.swift), and [MediaCacheTests](../Tests/ReaderRuntimeTests/MediaCacheTests.swift).

For display, look up the copy keyed by normalized original URL and a width bucket in device pixels. On a miss, use the cached original or download it once. Downsample supported single-frame images locally, preserve orientation and transparency, and keep the original subject to eviction. Coalesce simultaneous requests for the same source generation and width. Native views may display the bitmap as soon as downsampling finishes. Encode and persist it in the background, checking that the original still matches before publishing. WebKit receives a completed file with the correct media type. Preserve display copies on byte-identical refreshes.

The user-requested [image preview](../App/ImagePreview.swift) requests the original through the existing media cache only on demand. Decode it at stored dimensions off the main actor with orientation applied. If unavailable, try the cached inline width without another download. Both renderers share the preview outside the article gesture handlers. See [MediaCacheTests](../Tests/ReaderRuntimeTests/MediaCacheTests.swift) and [ReaderPresentationTests](../Tests/ReaderRuntimeTests/ReaderPresentationTests.swift).

Keep eviction bookkeeping bounded on the display path. A conservative usage bound can skip directory scans while the cache is within budget. Reconcile actual usage when enforcing the limit or reporting storage. Originals and display copies can be evicted independently.

Evidence for the image pipeline and its regressions is in [MediaCache](../App/MediaCache.swift), [NativeArticleView](../App/NativeArticleView.swift), [ReaderPage](../App/ReaderPage.swift), [ReaderPresentation](../App/ReaderPresentation.swift), [MediaCacheTests](../Tests/ReaderRuntimeTests/MediaCacheTests.swift), [LibraryCacheTests](../Tests/ReaderRuntimeTests/LibraryCacheTests.swift), and [NativeLayoutTests](../Tests/ReaderRuntimeTests/NativeLayoutTests.swift). The user reported improved rendering on PR #18. Device timing depends on the article, viewport, and cache state.

## T6. Validate behavior at the appropriate runtime

Preserve behavior-specific regressions with synthetic fixtures. Use `ReaderContentTests` for portable content, identity, queue, and retry behavior. Use `ReaderRuntimeTests` on macOS for Apple-framework paths such as extraction, media cache, layout, and persistence. CI runs the Swift package tests and builds both schemes for iOS Simulator and macOS. Real-device behavior and provisioned CloudKit sync require separate device validation.

The cloud onboarding workflow uses a separate Linux Swift package under `/workspace/.newsapp-setup` to run the checked-in content tests. Keep that configuration outside the application package.

Evidence: [AGENTS.md](../AGENTS.md), [Package.swift](../Package.swift), [validation workflow](../.github/workflows/validate.yml), and this task's cloud onboarding record.
