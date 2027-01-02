# Product decisions for Current

This record describes supported behavior inferred from the current code, regression tests, and merged changes through `479fac2`. The available onboarding chat covers development setup. Separate product chats were unavailable for review.

## P1. One persistent reading queue

- Combine RSS, Atom, and public Telegram subscriptions into one queue. The library starts empty and the reader presents one article at a time.
- Put read history first, ordered by first opening, followed by unread stories in persisted queue order. Append new arrivals and order each incoming refresh batch oldest first across feeds. Existing batches keep their positions. Opening a queue article marks it as read. The unread count reflects the loaded queue independently of article rendering, and **Go to first unread** jumps to its first unread entry; when none remain, the button opens the last article in queue order and is labeled **Go to last article**. Disable it only for an empty queue. This fallback follows the user’s request.
- A story keeps its identity across subscription deletion and re-addition. Tracking parameters alone do not make a second story. Meaningful query parameters can distinguish stories.

Evidence: [ReaderState](../App/ReaderState.swift), [LibraryWorker](../App/LibraryWorker.swift), [ReadHistoryTests](../Tests/ReaderContentTests/ReadHistoryTests.swift), [QueueAndRefreshTests](../Tests/ReaderContentTests/QueueAndRefreshTests.swift), and commits `e8efda8` and `de541d1`.

## P2. In-app links and resumable reading

- Allow skipping a failed article to the next queued article from either error view, marking the failed article read while retaining it in the queue. Use the existing read-first ordering and capture the next destination before updating read status. This follows the user’s revised request to preserve the previous reading behavior. Disable Skip article when no next article exists. This follows the user’s request to skip articles with errors.

- Article-load failures expose the failed article URL with Copy URL and Open in Browser controls, even while the previous article remains visible. Report HTTP response status codes when available, following the user’s request to diagnose otherwise inaccessible failed articles.

- Open article links inside the reader. **Original article** opens the source in the system browser. A failed linked load leaves the current page readable and reports the error.
- Swipe right or press Left Arrow to pop a linked visit. At the root, the same action moves to the previous queue article. Swipe left or press Right Arrow to advance the queue and clear the linked stack. **Home** returns to the root and clears its linked visits. Horizontal swipes over the inline video picture also navigate articles; vertical scrolling, fullscreen playback, and drags on the video control strip retain their media/scroll behavior.
- Save the active root, linked visits, article bodies, and a scroll offset for each visit locally across launches, including offline. Repeated visits to the same URL have independent offsets. Reloading a visit preserves its position. Selecting a different queue article discards the previous session. A temporarily incomplete library snapshot preserves the saved session.

Evidence: [ReaderState](../App/ReaderState.swift), [ReaderHistoryTests](../Tests/ReaderRuntimeTests/ReaderHistoryTests.swift), and merged PR `#16`. Older README notes about scroll offsets refer to behavior before this change.

## P3. Subscription settings and automatic updates

- On Telegram import, skip items whose message text contains the word “pinned” (case-insensitive) and whose HTML links to another article already known to the library, including earlier items imported in the same chronological batch. Both conditions are required, as explicitly requested by the user. Match links using normal article identity rules; leave RSS/Atom imports and previously saved records intact.

- List subscriptions alphabetically. Use dedicated screens for creation and editing. An existing subscription's name can change. Its type and address are displayed as read-only fields. Confirm deletion and retain saved articles.
- Pausing a subscription keeps its existing stories visible and continues collecting a hidden backlog. Resuming appends the backlog to the queue. Each subscription can hide user-entered repeated phrases in its reader presentation.
- Refresh automatically on startup, foreground activation, every five minutes while active, and when advancing past the end of the queue. Regular triggers share a one-minute cooldown. Keep the current selection during refresh. A successful refresh with zero arrivals is a success. Optional media prefetch failures leave a successful feed refresh successful.
- Pull down at the top of the reader, or scroll upward past the top on Mac, to reload the article. A failed reload keeps the available page readable.

Evidence: [SubscriptionsView](../App/SubscriptionsView.swift), [ReaderView](../App/ReaderView.swift), [ReaderState](../App/ReaderState.swift), [RefreshOutcomeTests](../Tests/ReaderContentTests/RefreshOutcomeTests.swift), and merged PR `#14`.

## P4. Preserve the article and its media

- Keep the story's text, meaningful formatting, links, subtitles, bylines, captions, and relevant images. RSS and Atom discover links. Read article text and images exclusively from the publisher page, including after extraction failures. Exclude neighboring stories, site controls, semantic footers, and marked promotions while preserving ordinary article text.
- Preserve each publisher image placement in article order, including repeated photos, size variants, and their captions. Preserve repeated image placements in supplemental content as well. Center article photos horizontally within the available column without enlarging images beyond their intrinsic width, as requested by the user. Retain the original image within the managed cache budget. Both readers use locally sized display copies for supported still images and can reopen a cached display copy offline even after the original has been evicted.
- Give each article photo a separate preview button in both readers. Preserve the photo’s link. Fit the original to the available window on open, allow pinch zoom and panning, and suspend article navigation gestures until the preview closes. A saved display copy can serve as an offline fallback. This follows the user’s image preview request. See [ImagePreview](../App/ImagePreview.swift) and [ReaderView](../App/ReaderView.swift).
- Keep glossary definitions attached to their terms. Preserve intended Telegram repetition while removing duplicate preview containers. Support Telegram photos and public direct video when available. Preserve forwarded-message attribution from public preview metadata before the message text, including a source link when available; private sources remain plain text. For posts containing a reply preview, show the new message text first, then an in-app original-message link labeled with the source name when available, then the supplied quoted excerpt. Do not treat the quoted excerpt as the new message or its title. Public previews may truncate the excerpt; the link opens the original. This order follows the user’s requested clarification. On import and reload, place Telegram photos before the message text, preserving photo order and keeping videos after the text, as requested by the user. Existing cached posts adopt this order on refresh or reload.
- Use inline video controls with native fullscreen playback that retains the same player and position when entering or leaving fullscreen, as requested by the user. Enable fullscreen for the official YouTube embed as well. Collapse duplicate direct-video sources in Telegram previews and previously saved article bodies while retaining distinct clips. If playback of a cached video fails, retry its remote source; show a retry/error state when remote playback also fails. Configure iOS media playback audio so the silent switch does not mute article videos. Start direct video caching when playback begins. YouTube plays in its official embedded player. Show one player per video without duplicate raw video links, an added provider caption, or a separate app play button, as requested by the user. Show the player directly, without a separate tappable preview or app play overlay, as requested by the user. Direct videos retain their poster inside the built-in player until playback; YouTube uses the official player’s preview. Preserve descriptive linked text as plain prose and retain non-video YouTube links. Preserve readable content and source links when media is unavailable.
- Display direct videos at their original aspect ratio, using declared dimensions before playback when available and playback dimensions once known. Direct-video articles use the web reader’s built-in video controls and intrinsic poster/video sizing. Keep video preload disabled and begin caching on the play event. YouTube retains its provider-controlled embedded layout. Only load players for the current article, without autoplay. Keep them mounted while scrolling.

Evidence: [ArticleExtractionTests](../Tests/ReaderRuntimeTests/ArticleExtractionTests.swift), [ReaderContentTests](../Tests/ReaderContentTests/ReaderContentTests.swift), [ContentRulesTests](../Tests/ReaderContentTests/ContentRulesTests.swift), [VideoAndTelegramTests](../Tests/ReaderContentTests/VideoAndTelegramTests.swift), and [MediaCacheTests](../Tests/ReaderRuntimeTests/MediaCacheTests.swift).

## P5. Responsive reading and user controls

- Use 12-point side padding and the available safe-area width for landscape article viewports in both renderers. Keep the 680-point column cap and 24-point side padding in portrait. This follows the user’s request for narrower landscape margins.

- Enable the iPhone ProMotion opt-in (`CADisableMinimumFrameDurationOnPhone`) for both iOS editions, following the user’s request. Allow the system to select higher refresh rates on supported devices; this does not force or guarantee a sustained 120 fps. Device performance measurement remains required.

- Show the stored article publication time beside its date in both reader headers, using the device’s locale and time zone, as requested by the user.

- Keep the reader toolbar background transparent over the selected theme background, following the user’s request for greater transparency. Use a richer warm orange accent (#E87932), following the user’s request for more orange, for buttons and the app icon background, retaining the cream icon emblem. Extend the article viewport to the bottom of the screen in both renderers. This follows the user’s toolbar and article-area layout request.

- Use Apple’s default system typeface (SF Pro on iOS, iPadOS, and macOS) across native and web article content, including captions, headings, and tables, regardless of subscription type. Preserve semantic emphasis and heading sizes. The user chose this family to support an actual 350 weight in dark mode.
- Apply the reader’s regular text weight throughout each article, including captions, metadata, and links. Request weight 350 in dark mode and 400 in light mode or with Increased Contrast. Headings and explicit emphasis keep their semantic styling.

- Prefer a saved, readable article at launch and keep the previous page available while preparing a new one. Restore the reading session before network access can affect it.
- Offer independent light and dark text and background colors with previews and reset. Follow system appearance and accessibility settings. Settings groups subscriptions, colors, and cache controls.
- Show usage for the managed article and media cache. Default to 512 MiB and offer limits from 64 to 8192 MiB. Cache eviction preserves the saved library and its article links. Offline images and videos depend on cached availability.
- Offer a local-only edition for users without CloudKit provisioning and a CloudKit edition for library sync. The local reading session is distinct from the synced queue selection.

Evidence: [CurrentApp](../App/CurrentApp.swift), [ReaderAppearance](../App/ReaderAppearance.swift), [NativeArticleTests](../Tests/ReaderRuntimeTests/NativeArticleTests.swift), [NativeLayoutTests](../Tests/ReaderRuntimeTests/NativeLayoutTests.swift), [SettingsView](../App/SettingsView.swift), [ThemeSettings](../App/ThemeSettings.swift), and [project.yml](../project.yml).
