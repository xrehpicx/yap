# Changelog

## 0.1.101 · Dec 26, 2026

- **Meet Makima (formerly Lyla) — Multi-Step Journal Agent (macOS + iOS + CLI):** Renamed Lyla to Makima across iOS, macOS, and CLI (`"Hey Makima"` wake phrase, private `@makima` in any chat or group, and `yap makima`, while keeping legacy `@lyla` / `yap lyla` aliases). Rebuilt Makima on a shared 11-tool `YapJournalEngine` covering days, full-text search, meetings, ambient speech, people (with shared first-name disambiguation), open loops, notes, visual OCR photos, dictations, and encrypted Mesh chats, powered by a multi-step tool-calling loop, Grounding v2 citation validation + repair, active thread context, and `/v1/compute/chat` tool-call pass-through — strictly fail-closed under Privacy Lock with zero sealed-meeting leakage.
- **`yap journal` CLI (macOS):** Added structured, read-only `yap journal` commands (`day`, `search`, `meetings`, `meeting`, `ambient`, `people`, `loops`, `notes`, `photos`, `dictations`, `chats`) sharing the exact same engine, Privacy Lock fail-closed guard, and sealed-session boundaries as Makima.
- **Spaces 3D Gaussian Splat Adaptive Refinement & Export (iOS Builds 32–36 + macOS):** Added a pure Metal 3DGS SH0–SH3 renderer, on-device LiDAR splat capture with finer 1.4 cm voxelization, 6-NN per-splat adaptive tangent sizing + floater pruning (automatically eliminating dotted scanline grids on both new and already-saved Spaces without touching externally trained `.ply` files), `.ply` + `.yapscan` export, and fixed a false-positive Privacy Lock prompt when opening Spaces.
- **Yap for iOS `0.1.88` (Build 36):**
  - Ships Makima (Lyla → Makima rename, `"Hey Makima"`, multi-step 11-tool journal agent, encrypted Mesh chat recall, and Grounding v2 citations) plus adaptive 6-NN Gaussian splat refinement (auto-cleaning existing saved rooms too).

## 0.1.100 · Dec 25, 2026

- **Spaces AR & Yap Camera Single-Row Polish + Live AR Zoom (iOS):** Spaces AR now runs truly edge-to-edge full screen with a single-row Space & Dimension dropdown header (`Plan` + `X`), non-truncating round Update Map / Save Room and Snapshot controls flanking `+ Add Pin`, and pinch/pill zoom up to 5× in Spaces AR and 3× in Room Scanner (fail-closed under Privacy Lock). Yap Camera drops its second row in favor of one Spaces dropdown button beside `X`.
- **Private `@lyla` Trigger in Any Chat or Group (macOS + iOS):** Type `@lyla <question>` (with 1-tap `@Lyla` autocomplete) inside any 1-to-1 or group chat to invoke only your own local Lyla privately (`"Only you can see this"`), with live streaming, Stop, Send to Chat, Edit into Draft, and Open Lyla. Nothing leaves your device unless you explicitly send it.
- **Lyla On-Device Image Search (iOS):** Attach a photo inside Lyla chat to search your Yap journal by on-device OCR text and visual elements (fail-closed under Privacy Lock).
- **Always-Public `"Everyone"` Nearby Discovery by Default (macOS + iOS):** `Who Can Find You` now defaults to **Everyone** with no 10-minute auto-expiry and zero extra battery/radio cost versus Contacts Only; switch to Contacts Only or Nobody (Ghost) anytime.
- **macOS Desktop Screenshot Recovery & Agent Voice-Sort Verification (macOS):** Fixed `ChatShield` leaving macOS 26/27 windows un-screenshottable after switching away from the Chats tab by observing active tab visibility directly and swapping sticky windows on tab leave, window focus, and reopen. Rebuilt the People & Voices `"An agent sorted N voices"` approval queue with inline audio clip playback, transcript quotes, Voice ID match/mismatch badges, person filter chips, conversation jump links, and per-item or per-person Approve / Reassign / Not a Person / Undo controls.
- **Yap for iOS `0.1.88` (Build 31):**
  - Includes the edge-to-edge Spaces AR & Yap Camera single-row polish, live Spaces AR & Room Scanner zoom, private `@lyla` in any chat or group, on-device Lyla photo search, and always-public Everyone discovery by default.

## 0.1.99 · Dec 25, 2026

- **Spaces AR Relocalization & Compact Finder (iOS):** Fixed ARKit stalling in relocalization on RoomPlan maps by disabling incompatible mesh reconstruction during initial world-map matching, checking tracking state per-frame, and snapshotting the richest `ARWorldMap` during scanning. While locating a room, the camera stays inside a compact rounded finder card with clear guidance, **Open 3D Plan**, and **Use Here** (plus **Update Map** to refresh the anchor) before smoothly expanding to full-screen AR once matched.
- **Full Pin Studio & Post-Placement Editing (iOS + macOS):** Added a dedicated setup studio with live WYSIWYG previews for every pin type (Notes with 8 papers, 5 fonts, 5 layouts, 4 shapes, alignment, text size, and 10 accents; 3D Stickers with shape, color, and 4 finishes; Photos & Videos with 5 frames including Polaroid captions and video loop; Cut-Out Stickers with white die-cut outlines; and 3D Objects). Every attribute can be edited anytime afterward in the pin inspector with live 3D updates.
- **Messages Blur & iOS 26 UI Polish (iOS):** Chat messages now glide visibly blurred beneath both the header and bottom composer bar like iOS Messages, destructive swipe-to-delete badges render crisp red instead of white circles in dark mode, and Space/Dimension removal confirmations use centered alerts with explicit Cancel buttons.
- **Yap for iOS `0.1.88` (Build 30):**
  - Fixed the chat scroll-to-bottom button hit area, inset jump, and long-thread scroll geometry so it reliably reaches the bottom and hides on arrival.
  - Made the iOS 26 chat header and bottom composer blur genuinely translucent instead of milky/opaque.
  - Added easy **Clear Chat History** for Lyla from the `Lyla` header menu, `•••` menu, and swipe-left on Lyla in Chats, with a clean confirmation alert.
- **Yap for iOS `0.1.88` (Build 29):**
  - Includes the Spaces relocalization fix & compact finder card, full per-type Pin Studio & post-placement editing, blurred chat header/composer, and iOS 26 swipe/alert fixes.

## 0.1.98 · Dec 25, 2026

- **Spaces Camera-First Flow, Visual Pinning & Hybrid LiDAR Table Scanning (iOS + macOS):** Opening Spaces now jumps straight into your active Space and last Dimension in live AR camera view with a one-tap Space switcher, an inline Dimension strip (`+` without restarting AR), direct visual raycast pin placement and dragging, a Space & Dimension picker bar right inside Yap Camera, and RoomPlan + LiDAR depth/mesh fusion that captures cluttered worktables and counters far more reliably.
- **Lyla Chat Grounding & Everyday Questions (macOS + iOS):** Improved natural-language journal question understanding, cleaner search query extraction, concise citation-backed answers and lists, and stricter filtering against model thought leaks.
- **macOS Window Visibility, Screenshot Recovery & Top-Bar Polish:** Restored Cmd+Tab and Dock visibility whenever Yap's window is open, fixed macOS 27 sticky screenshot blocking so screenshots work immediately after leaving protected chats, and widened the top-bar tab pills with a dedicated Ambient divider.
- **Yap for iOS `0.1.88` (Build 28):**
  - Includes the camera-first Spaces experience, visual AR pin placement and dragging, Yap Camera Dimension picker bar, RoomPlan + LiDAR table fusion, and Lyla Chat grounding fixes.

## 0.1.97 · Dec 25, 2026

- **Lyla Chat Engine v2 (macOS + iOS):** Lyla now streams answers live with Stop always beside Send (and `⌘.` on Mac), follows up across turns with grounded citations, asks before running Shortcuts, and lets you choose who answers (`Mac → On-Device` on iPhone, `Yap’s Model → Apple Intelligence` on Mac) with fail-closed Privacy Lock cancellation and instant scrubbing when items are deleted mid-answer.
- **Meetings With Contacts & Circular Table UI (macOS + iOS):** Table Sessions now live inside Meetings as **With Contacts** — pick nearby contacts, see live seats around a true circular table, share a no-audio transcript card at the end with the people you actually chat with, and enforce one microphone at a time with instant Ghost Mode and Privacy Lock chime cancellation.
- **Native iOS 26 Chats Polish (macOS + iOS):** Refreshed Chats with Apple Messages–style bubbles, crisp vector delivery ticks, clean chat-list separators, and a native `+` attachment menu for photos, camera, moments, and files.
- **Contacts Hub, Profile Avatars, My Card & Sealed Voice Links (macOS + iOS):** Unified People & Contacts with real EXIF-stripped profile avatars across tabs, redesigned My Card and Yapper ID setup, and tap-to-confirm sealed voice-link sync.
- **Spaces RoomPlan Furniture Scanner & Camera Fix (macOS + iOS):** Scan rooms and furniture directly into encrypted 3D Spaces, fixed the blank black AR camera view, and ensured clean background teardown.
- **Yap for iOS `0.1.88` (Build 27):**
  - **Locked Camera Reliability:** Eliminates the blank black screen on Lock Screen camera launch with clear privacy-lock status states.
  - Includes Lyla Chat Engine v2, Meetings With Contacts, Native iOS 26 Chats, Contacts Hub & My Card, and Spaces RoomPlan Furniture Scanner.

## 0.1.96 · Dec 24, 2026

- **Yap Spaces, Dimensions & Table Session (macOS + iOS):** Scan rooms into private encrypted 3D Spaces, switch between personal and shared Group Dimensions with pinned photos, audio, notes, and clips, host opt-in Spaces from your Mac, and gather around a live AR Table Session with Ghost Mode instant retraction, speaker highlights, and fail-closed Privacy Lock.
- **Offline Group Chats, No-Screenshots Protection, Chunked File Sharing & Shared Meetings (macOS + iOS):** Create peer-to-peer encrypted offline groups with signed epoch manifests and forward-only sender keys, protect sensitive threads with No Screenshots notices and shielded viewers, share large files over resumable 1 MB AEAD chunks, send photos straight from the camera, and share full meetings in chat.
- **Lyla Chat Inside Chats Tab (macOS + iOS):** Replaces Ask the Tape with Lyla pinned at the top of Chats so you can ask grounded questions over your local meetings and Ambient timeline with playable timestamp citations, end-to-end encrypted Mac compute fallback, and strict Privacy Lock isolation.
- **Visual Suite — Glimpse, Postcard, Day Sheet & Day Chord (macOS + iOS):** Turns your day into editorial cards — quick Glimpses, stamped two-sided Postcards, full Day Sheets, and an interactive Day Chord summary — while respecting Privacy Lock and forgotten moments.
- **Meeting Audio Streaming & Speaker-Track UI (macOS + iOS):** Stream encrypted meeting audio from your Mac to iPhone with per-speaker waveforms, clean playback arbitration, and zero unencrypted disk leaks.
- **Yap for iOS `0.1.88` (Build 26):**
  - **Heritage & Reel Camera Themes:** Two new editorial camera themes with matching viewfinder chrome and tactile shutter styling.
  - Includes Spaces, Dimensions & Table Session, Offline Groups & No Screenshots, Lyla Chat, Visual Suite (Glimpse, Postcard, Day Sheet, Day Chord), and Meeting Audio Streaming with speaker tracks.

## 0.1.95 · Dec 24, 2026

- **Offline Chats Tab — Voice Notes, Photos & Moments (macOS + iOS):** Opens the local-first encrypted Chats tab across iPhone and Mac with 1:1 text, AAC voice notes with playback arbitration, EXIF-stripped photos, direct Send-in-Chat from Ambient moments, automatic nearby Bonjour/AWDL delivery, strict fail-closed Privacy Lock & Ghost Mode silence, and zero iOS extension leakage.
- **Automatic E2EE Yapper ID, Contacts & Profile Photo Sync (macOS ↔ iOS):** Automatically keeps your Yapper ID, verified contact cards, and EXIF-stripped profile photos in sync between paired Macs and iPhones over sealed local handoff with fail-closed Privacy Lock and Privacy Mute enforcement.
- **Yap Server (Linux Compute Nodes) & Privacy Lock Detail Config (macOS + iOS + Node/Docker):** Run self-hosted `yap server` Linux GPU/CPU compute nodes (with Docker Compose presets for NVIDIA, ROCm, and CPU) paired over QR with pinned E2EE sessions for dictation, streaming, and meeting titles/briefs, plus granular iOS Privacy Lock detail settings ("Allow While Locked" for Your Macs and Linux Servers, both strictly off by default).
- **Yap for iOS `0.1.88` (Build 25):**
  - **Ambient Timeline Editorial Redesign:** Cleaner editorial day header, week strip, and moment cards with fail-closed Privacy Lock day filtering.
  - **Camera UI, Theme Picker, 60fps Viewfinder & Optics Pack B:** Redesigned camera deck and live theme picker, 60fps Metal viewfinder optimizations, Long Exposure, Manual Focus with focus peaking, exposure zebras, and a 3× focus loupe.
  - **Theme-Matched Locked Camera, Provenance & Search:** Matches your chosen camera theme on the Lock Screen capture extension, preserves locked provenance, and surfaces captured shots cleanly in search when unlocked.
  - **Dictation Bar Redesign, Scratchpad Drafts & Next-Message Prediction:** Refined Dictate bar with local Scratchpad drafts and post-send next-message prediction in Yap Keyboard (strictly respecting Privacy Lock and sensitive fields).

## 0.1.94 · Dec 24, 2026

- **Ghost Mode Pack B — Live BLE Nearby "Don't Record Me" Radio & Controls (macOS + iOS):** Broadcasts and detects anonymous 50-byte rotating Ghost Mode tokens over CoreBluetooth BLE with zero identity in advertisements, fresh per-read GATT frames, Control Center and live inline Bluetooth status controls, paused Ambient Listening state & status pill, and synchronous fail-closed teardown on Privacy Lock / Privacy Mute.
- **YapMesh Pack 1 — Offline E2EE Chat Core & 1:1 Local Transport Foundation (macOS + iOS):** Adds the cryptographic offline chat engine (`Noise_XXpsk0` peer links, pairwise Double Ratchet, sealed SQLite store with column AAD and `secure_delete`, store-and-forward carry routing, deterministic convergence, and cross-platform Bonjour/AWDL transport), gated behind a rehearsal flag ahead of the Chats UI, with strict fail-closed Privacy Lock & Ghost Mode silence and zero iOS extension leakage.
- **Yap for iOS `0.1.87` (Build 24):**
  - Includes Ghost Mode Pack B live CoreBluetooth radio, Control Center toggle, and paused Ambient Listening indicators.
  - Includes the YapMesh Pack 1 encrypted offline chat core and transport foundation (rehearsal-gated).

## 0.1.93 · Dec 23, 2026

- **Insane-Fast Global & All-Days Ambient Search (macOS + iOS):** Full-text FTS5 search across every day of Ambient Listening, meetings, dictations, photos, and notes with millisecond latency (⌘K global palette and ⌘F all-days Ambient search on Mac; dedicated search across tabs on iPhone), strict fail-closed Privacy Lock & screen-lock enforcement, and zero extension leaks.
- **Ghost Mode Pack A — Anonymous Nearby "Don't Record Me" Signal Foundation (macOS + iOS):** Cryptographic anonymous Ghost Mode protocol (`YapGhostFrame`, `YapGhostSession`, `YapGhostSettler`) with 50-byte rotating zero-identity frames, hold-and-drop settle windows, fail-closed Privacy Lock enforcement, and cross-platform parity.
- **Yap for iOS `0.1.87` (Build 23):**
  - **20 Keyboard Themes, 8 Glide Trails & Per-Button Function Keys:** Twenty curated editorial keyboard themes, eight customizable glide trail styles in eight colors, and independent per-button styling for Space, Delete, and Return — all within strict keyboard extension memory limits.
  - **Native iOS 26 Gallery, Photo & Video Viewer Overhaul:** Native UIKit zoomable media pager, unified All Photos grid, custom clip transport with audio-session arbitration, integrated Cut & Keep Stickers lifting, soft-delete Undo consistency, and frame-by-frame fail-closed Privacy Lock protection.
  - **Spotlight, Deep Links, Sync History Unlock & Reply Pad Wiring:** On-device CoreSpotlight indexing for meetings, marks, and whiteboard/slide captures (strictly purged under Privacy Lock), `yap://meeting/<uuid>?t=<sec>` and `yap://moment/<uuid>` deep links, automatic Sync History refresh on unlock and post-sync, encrypted Reach selection transport, and refined Reply Pad topic extraction.

## 0.1.92 · Dec 23, 2026

- **Yapper ID v1 Foundation & Per-Device Keys (macOS + iOS):** Cryptographic local-first identity (`YapperKeys`, `YapperCard`, `YapperRecovery`, `YapperHandoff`, `YapperPresence`, `YapperBook`) with printable Recovery Kits, sealed local handoff between your paired devices, anonymous rotating Ghost beacons, and strict fail-closed Privacy Lock enforcement.
- **60-Minute Mac Voice Clean-Up, Stateless Compute Exemption & Dual-Attached Photo Privacy (macOS + iOS):** Raises Clean Up Voices on Mac from 10 to 60 minutes (with 10-minute server deadline, client hang-up cancellation, and accurate length vs. size messages), allows stateless iPhone compute requests when the Mac Ambient Vault is locked without ever touching Mac data, and preserves dual-attached Meeting + Ambient photo privacy on Ambient Forget and Privacy Lock.
- **Yap for iOS `0.1.87` (Build 22):**
  - **Top 5 Apple SDK Quick Wins:** **Nod to Keep** (opt-in AirPods head gestures for Ambient marks), **Photo Keeper & Lens Smudge Hint** (on-device Vision cover ranking & smudge banner), **Cut & Keep Stickers** (lift stickers straight to Yap Keyboard with lock-safe rollback), **Shelf Tags** (automatic local topic tags for meetings), and **Ask the Tape** (private on-device `FoundationModels` Q&A over your transcripts with jump-to-line citations).
  - **Includes all Build 21 improvements:** Seamless E2EE People & Voiceprint Sync ("You" + named speakers), spacious 4-row Emoji Picker & crisp iOS 26 emoji search, Camera Optics & `.cube` Film Recipes, Catch-Up on Apple Intelligence, Silent & Fast Typing, and up to 200 synced Mac meetings.
  - **App Store Connect Siri/Shortcuts compliance fix:** Updated `Dictate to Pocket` intent description to pass ITMS-90626 validation cleanly.

## 0.1.91 · Dec 23, 2026

- **Seamless E2EE People & Voiceprint Sync (macOS ↔ iOS):** Automatically syncs your Voice ID ("You") and named speaker voiceprints over end-to-end encrypted local sync between Mac and iPhone, with fail-closed Privacy Lock enforcement and clean forget/sync-history propagation.
- **Catch-Up Overhaul & Apple Intelligence Default (macOS + iOS):** Faster, clearer Catch-Up summaries defaulting to on-device Apple Intelligence while strictly keeping forgotten and privacy-muted audio out of Catch-Up and Ambient voices.
- **Expanded Mac Meetings Sync (Up to 200 Meetings):** Raises the synced Mac meeting list cap from 30 to 200 so busy Ambient days never crowd out your meetings, with direct pull-to-refresh on the iOS Meetings tab.
- **Dictation Latency & Watchdog Safety:** Lower dictation turnaround latency and hardened audio/recognition watchdog recovery.
- **Yap for iOS `0.1.87` (Build 21):**
  - **Spacious 4-Row Emoji Picker & Sharp iOS 26 Emoji Search:** Expands the emoji grid to 4 full rows (9 across) with whole-row scroll snap, 2 clean bars, and disables iOS 26 scroll-edge blur so emoji search results stay sharp.
  - **Camera Optics & Craft (Pack A):** Adds Natural optics mode, custom `.cube` 3D film recipes with live Metal viewfinder preview, and 4:3 / 16:9 / 1:1 / 65:24 framelines with fail-closed Privacy Lock enforcement.
  - **Silent & Fast Typing Integrated:** Brings eyes-free reply pad, shorthand, murmur/whisper typing, and refined tactile keyboard controls.

## 0.1.90 · Dec 23, 2026

- **People & Voices Hub, Quick Sort & Sync History (macOS + iOS):** Dedicated People & Voices workspace for managing recognized speakers, quick sorting, and auditing or safely reverting synced history changes.
- **macOS System APIs Packs 1–3:** Adds Apple `FoundationModels` local polish, macOS `NSServices`, Force Touch triggers, Personal Voice support, Spotlight & Shortcuts integration, and a bundled `YapQuickLook.appex` preview extension.
- **Yap Visual Suite Pack A (`Day Look` 33³ LUTs & `Room Look`):** Editorial 33³ LUT looks for captured moments with hold-to-peek Original comparison and automatic Look Off for scanned documents.
- **Ambient Trace (Opt-In Private Place Context):** Enriches your local life journal timeline with private, on-device place context that stays strictly local and respects Privacy Lock.
- **Audio Engine Crash Protection, Bidirectional Sync Version Gate & Remote Mac Updates:** Wraps CoreAudio/AVAudioEngine hardware reconfigurations behind an Objective-C exception bridge (`YapObjCBridge`), gates incompatible Mac/iPhone sync peers before exchanging user data, and lets a paired iPhone trigger a verified Mac update remotely.
- **Xcode 26.3 / Swift 6.2.4 Compatibility & Contributor Docs:** Restores clean builds on Xcode 26.3+, documents Yap's life-journal vision and invariants in `CONTRIBUTING.md` and `AGENTS.md`, and updates PR/issue templates.
- **Yap for iOS `0.1.87` (Build 20):**
  - **Yap Camera Themes:** Choose between Plate, Light Meter, Grid, Glass, and Data Back camera decks with an interactive Theme Selector and fail-closed Privacy Lock enforcement.
  - **Live QR Scanner & Default UPI Launcher:** Detects QR codes directly in the viewfinder with one-tap native app and UPI payment launching.
  - **Share Extension (`YapShareExtension.appex`) & Gallery Upload:** Send photos and content into Yap from anywhere on iOS or import directly from your photo library.
  - **In-Keyboard Note Card & Custom Keyboard Haptics:** Capture quick notes without leaving your keyboard and enjoy refined tactile haptics.

## 0.1.89 · Dec 23, 2026

- **Phone Vibes Cover Art Sync Parity (macOS ↔ iOS):** Sends ETag-verified Vibes cover art over end-to-end encrypted phone sync so your iPhone displays the exact same editorial covers as your Mac, with strict ETag cache validation and automatic purging on cover removal or Privacy Lock.
- **Yap for iOS `0.1.87` (Build 19):**
  - **Best-in-Class Emoji Picker:** Always-visible **Recent** tab (opened by default once you have picks or pins, blending pins, recents, and most-used up to 48 with zero mid-tap jump), continuous multi-section scrolling with bidirectional category scrub, a dedicated Search pill with ~300 everyday/slang aliases, per-emoji skin tone memory (capped & Privacy Lock gated), and an anchored long-press popover with skin-tone slide-to-select and Pin/Unpin.
  - **Mobile Vibes 2.0 Editorial Redesign:** Magazine-style editorial Vibes view on iPhone with synced Mac cover art parity, generous typography, day navigation, and clean privacy lock gating.
  - **Yap Notes (Core + App):** Create, edit, and dictate structured notes with live checklists directly in Yap, backed by atomic local storage and full Privacy Lock protection.
  - **Speed-Adaptive Delete Scrub, Emoji Favourites Ribbon, Morphing Main Guess & Wide Social Spacebar:** Scrub back by words or characters smoothly by swipe speed, reach favourite emoji right beside your thumb, watch the primary word guess morph smoothly, and keep Space nearly full width in Instagram/social comment fields (`.twitter`) with a compact `@` key (long-press for `#`) that yields its gutter to Space.
  - **Raise-to-Talk & Flip-to-Pause Ambient (Default OFF):** Opt in under **Settings → Dictation** to raise your iPhone to dictate or flip it face-down to pause Ambient listening.

## 0.1.88 · Dec 23, 2026

- **Zero-Download Local Semantic Search (`NLEmbedding`):** Search Meetings and Ambient by meaning as well as exact words, with a subtle **Related** section below keyword matches, strictly in-memory vector caching, and full `AmbientVault` / Touch ID privacy gating.
- **100% Offline Bilingual Live Subtitles & Dictation Translation:** Translate dictations as you speak (Canary direct speech translation or Apple on-device Translation packs) and view live bilingual subtitles beneath Ambient and meeting turns—never touching the network and clearing immediately on lock or Forget.
- **Configurable AirPods Stem Pinch (Default OFF) & Live Mic Picker:** Opt in under **Settings → Meetings** to single-pinch mute/unmute or double-pinch to mark a moment with AirPods, and switch live meeting or Ambient microphones mid-session directly from the hardware deck.
- **Zero-Wi-Fi Mac ↔ iPhone Proximity Sync:** Pair and sync directly over Apple AWDL peer-to-peer Wi-Fi when away from shared Wi-Fi, with mutual-auth match codes, Keychain-pinned E2EE, and strict fail-closed multi-interface checks.
- **macOS Ambient ASR Parity, Speaker Adaptation & CLI Tools:** Brings ambient ASR parity, phonetic name callouts, diarization guards, speaker adaptation, and new `yap speakers` / `yap sync` CLI commands.
- **Pre-AI Deterministic Formatter Distillation:** Faster, cleaner pre-AI formatting with improved `?` voice-command handling and offline rule mining.
- **Yap for Android (PR #5) & APK CI:** Adds initial Yap for Android alongside automated GitHub Actions APK builds.
- **Yap for iOS `0.1.87` (Builds 17–18):**
  - **Two-Surface Camera (`Snap`/`Scan`) & Full-Bleed Live Text Media Viewer:** Dedicated **Snap** and **Scan** modes with one-tap keyboard delivery through the zero-permission Incoming Chip, plus a full-bleed Live Text viewer with synchronized transcript rail, non-destructive redaction, and per-item Touch ID lock.
  - **Offline Translation, Semantic Search, AirPods Stem Pinch & Live Mic Picker:** Full mobile parity for offline bilingual subtitles, keyboard live translate, semantic **Related** search, AirPods stem pinch (default OFF), and live mic switching.
  - **Live Ink, CoreHaptics & Zero-Wi-Fi Sync:** Live marked-text dictation with 3 CoreHaptics patterns, zero-permission Incoming Chips, silent field-aware lexicon, and AWDL peer-to-peer Mac sync.

## 0.1.87 · Dec 23, 2026

- **Caret Capsule, Selection Rewrite & Scan-to-Cursor:** The dictation pill now anchors directly beside your live text caret (`AXUIElement`) without stealing focus, lets you dictate a rewrite over selected text, and adds Continuity Camera **Scan-to-Cursor** to shoot text on your iPhone and insert it straight at your Mac caret (with safe Copy fallback on password/changed fields).
- **Full-Bleed Live Text Media Viewer:** Inspect synced iPhone photos, Quick Capture clips, and attachments in a full-bleed viewer with native Live Text selection, insert-to-cursor, filmstrip navigation, synchronized transcript rail, non-destructive black-box **Redaction** (stripping redacted words from OCR/search), and individual **Touch ID Lock** (`AmbientVault`).
- **Hardware Decks:** Ambient, live meetings and playback are drawn as tactile decks in three styles, each in Light and Dark: **Monolith Disc** (the default), **TE Composer** and **Alabaster**. Pick one in **Settings → Ambient**. In playback, drag the platter to move through a conversation, with its marks, photos and files pinned around the rim.
- **Quick Capture (`⌥⌘C` in a Yap window):** A floating panel with your camera, a screen-region key and a pocket for files. Snap a photo, record a clip of up to a minute without sound, or drop files in, and each is attached to the live meeting or to Ambient at that moment. The camera runs only while the panel is open.
- **Attachments in Ambient and Meetings:** Drop files of up to 100 MB each onto either one and they appear in the timeline where they were added. They stay on this Mac and follow the Ambient Vault, Forget, and deleting a meeting. Photos taken on a paired iPhone now appear in Ambient and meetings too.
- **Settings Search and Sound Packs:** Settings search ranks its results and opens the exact setting you click. Choose from 12 sound packs and preview them in Settings; a deck brings its matching pack unless you picked your own.
- **Dictation:**
  - Long dictations are polished clause by clause as you speak, so pausing and carrying on no longer throws away finished work.
  - Fixed a case where the last word could be cut off when microphone audio arrived late.
  - Names from the project you have open, and corrections you make after dictating, help Yap spell them right next time.
  - Rewrites that would change a number, a link, or a "not" are rejected.
  - Each dictation's audio is kept on this Mac for 24 hours so you can check it with **Play Recording** in History. No audio is kept when history is off or during Privacy Mute.
- **Meetings and Ambient:**
  - Music and singing are left out of transcripts, while recordings keep them. Typing no longer counts as speech.
  - If your microphone sounds poor in a meeting, Yap moves to a better one during a pause. A microphone you picked yourself stays.
  - Ambient no longer labels a voice as you without real evidence.
  - Yap's own sounds stay out of calls when they would play through the built-in speakers.
- **iPhone and Mac:** Sync is end-to-end encrypted when both devices support it. A paired iPhone can turn Ambient on, a meeting open on your iPhone can be picked up at the same spot on your Mac, and **Settings → Resources** shows what Yap uses on the iPhone.
- **Fixes:**
  - The dictation pill, the meeting chip and Yap's floating panels stay with you on every Desktop and over full-screen apps, also while Yap's window is open on another Desktop. Yap no longer shows a Dock icon while its window is open; open it from the menu bar, and it comes to the Desktop you are on.
  - The Quick Catch-Up and Speak an Image panels now move when you drag them by the header or any empty space.
- **Yap for iOS `0.1.87` (Builds 8–16):**
  - **Keyboard:** A full QWERTY keyboard with swipe typing, a spacebar trackpad, **Hold-Space Canvas** with 4 drag animations, Light and Dark themes, a minimal glass look, and drawers for extra tools.
  - **Meetings and Ambient:** Meetings opens first, with a redesigned mobile Ambient experience, a recorder deck, speakers told apart on the device, a cover for every meeting, and audio kept by default for playback.
  - **Experimental Silent Lip-Reading:** Dual TrueDepth + RGB lip-reading benchmark and opt-in quiet drawer trigger.
  - **Camera:** Photo and video with a lens dial, Undo right after a snap, and Yap's camera on the Lock Screen.
  - **Around iPhone:** Lock Screen and Home Screen widgets, the same three hardware decks, sound packs, Settings search, and control of your paired Mac's Ambient and meetings.

## 0.1.85 · Dec 20, 2026

- **Paired iPhone Remote Live Activity & Control (`GET /v1/remote/status`, `POST /v1/remote/action`):** Mirror and control this Mac’s active Ambient or Meeting session from a paired iPhone (Start Meeting, Mark, Catch-Up, Pause/Resume, Stop) with full `AmbientVault` lock redaction.
- **Streaming Compute Offload (`POST /v1/compute/stream/*`):** Stream iPhone dictation and Ambient/Meeting audio to your paired Mac over your local network for higher-accuracy recognition, while interactive Mac dictation always keeps priority (`503 busy` preemption with seamless iPhone fallback).
- **Dictation Pipeline Hardening:**
  - Spoken durations and measurements stay natural: *"past three hours"* and *"last three, four hours"* no longer abbreviate to `3 h` / `4 h`, while *"twenty four hours"* still becomes `24 hours` and currency, dates, and percentages still normalize.
  - Auto-learned global replacements for ordinary English words (such as `file → fal`) now heal automatically to context-only, while proper-noun and pinned dictionary rules are preserved.
  - Function-word phrases (`is this`, `a status`, `I am`, `to do`) are protected from collapsing into on-screen identifiers.
  - Stricter local LLM polish validation rejects paraphrasing and invented clauses while keeping punctuation, filler removal, and learned hints.
  - Preserves clarifying *"I mean"* questions, eliminates *"The the"* correction splices, protects email local-parts from inline-code backticks, and records `rawBeforePolish` in dictation history.

## 0.1.84 · Dec 20, 2026

- **Paired Mac Compute Offload:** Adds `GET /v1/compute/capabilities`, `POST /v1/compute/transcribe`, and `POST /v1/compute/polish`, plus an **Allow iPhone compute offload** toggle in **Settings → General → iPhone Sync**, letting paired iPhones use this Mac’s Parakeet + `YapFormatter-65M` + `YapRepair-22M` + MLX LLM with strict interactive-dictation preemption and low-priority LLM queueing.
- **Visual Media Sync (`POST /v1/media`):** Receives iPhone whiteboard/slide captures, Ambient photo moments, and real-photo Vibes Day Covers with EXIF/GPS stripping, `0700` storage, bounded 250 MB / 500-item quota, `momentId` superseding, prompt-injection-isolated Quick Catch-Up integration, and strict `AmbientVault` lock/cover suppression.

## 0.1.83 · Dec 20, 2026

- **Vibes & Album Art Sync for iPhone:** Adds `GET /v1/vibes` and ETag-cached `GET /v1/artwork/<id>` endpoints to `YapPhoneSyncServer`, syncing Day and Meeting Vibes, moods, sound tags, trends, persona, and Mac-generated album art covers to your paired iPhone with strict `AmbientVault` lock redaction.
- **Learned Correction Sync (`learnedCorrections`):** Adds last-write-wins sync of learned sound-alike corrections in `POST /v1/sync` for iPhone dictation correction parity.

## 0.1.82 · Dec 20, 2026

- **Quick Catch-Up Live Ambient Audio Tail:** Non-destructive on-demand fast ASR-only pass over uncommitted and finalizing Ambient audio so `5 / 10 / 15 min` Catch-Up always reflects what was just said up to the current second, with zero idle CPU or battery cost while honoring Privacy Mute, Ambient Vault, and muted peers.
- **iPhone Sync Tailscale Auto-Fill & Diagnostic Logs:** Automatically returns the Mac's Tailscale `100.x.x.x` address in `/v1/pair` and `/v1/sync` so iOS auto-fills *"Away From This Wi-Fi"*, displays both Wi-Fi and Tailscale addresses in Settings, and ingests paired iPhone diagnostic logs into `~/Library/Logs/yap/iphone.log` (5 MB rotation, metadata-only, zero transcripts).
- **Yap for iOS `0.1.82 (3)`:** Zero-app-open Dynamic Island Action Button dictation (`AudioRecordingIntent` + `Yap Dictate` ControlWidget), inline Live Activity Catch-Up bullets and Start Meeting control, quiet `Voice Ready` badge, real hardware Ambient/Meeting VAD capture, and automatic Tailscale host fill.

## 0.1.81 · Dec 20, 2026

- **Automatic Mac ↔ iPhone Sync & Action Button Auto-Paste:** Local-first Bonjour (`_yap-sync._tcp`) + Tailscale sync server (`YapPhoneSyncServer`) with 6-digit PIN pairing, Bearer token auth, bidirectional sync of Dictation History, Personal Vocabulary, Snippets (with a new macOS Snippets editor in **Settings → Vocabulary**), and recent Ambient/Catch-Up turns (respecting `AmbientVault` lock), plus `POST /v1/paste` so iPhone Action Button dictations paste directly into the Mac's focused non-password text field.
- **Yap for iOS `0.1.81 (2)`:** Native iOS 27 keyboard & app redesign, fixed iOS 18+/27 voice bridge + warm background session, Hold-to-Dictate + Globe auto-listen, Action Button `"Dictate & Copy with Yap"` + Mac Auto-Paste, Model Storage & Tiers (`Core`/`Smart`/`Studio`), Interactive Dynamic Island & Lock Screen Live Activities (`YapLiveActivity`), and `BGContinuedProcessingTask` background model downloads & session finalization.

## 0.1.80 · Dec 19, 2026

- **Quick Catch-Up (`5 / 10 / 15 min` Summary Keybind & Panel):** Configurable global shortcut in **Settings → Shortcuts** (supports single press, double/triple tap, and mouse clicks) + default `5 / 10 / 15 min` lookback picker. Opens a floating non-activating Catch-Up panel from any app summarizing recent active Meeting and Ambient turns locally (`yap-mlx` + instant extractive fallback), with live `5m / 10m / 15m` switching, collapsible transcript, Copy, Read Aloud (Phonon/Caramel-2), Open in Yap, and full `AmbientVault` / Touch ID privacy lock enforcement.
- **Yap for iOS (`ios/`):** Initial native iOS app + lightweight custom dictation keyboard extension (`YapKeyboard.appex`) with on-device `FluidAudio 0.18.7` Parakeet ASR (and Apple On-Device Speech fallback), local filler/self-repair formatting, Ambient & Meetings, and in-keyboard `5 / 10 / 15 min` Quick Catch-Up.

## 0.1.79 · Dec 19, 2026

- **Caramel-2 installer progress & cancel support:** Shows live stage status (`Setting up Python 3.12 runtime`, `Installing local MLX audio packages`, `Downloading Caramel-2 · MB / 2.4 GB · speed`, `Verifying checksums`, `Warming up`), a determinate progress bar during weight downloads, a working **Cancel** button (cleans up the entire subprocess group while keeping partial downloads for instant **Resume**), and real error messages if an install fails.

## 0.1.78 · Dec 18, 2026

- **LYLA Computer Control (Beta)** adds opt-in voice computer control, off by default under **Settings → LYLA assistant · Beta**. It pairs a local-first `<5 ms` T0 voice router (scrolling, editing and browser chords, window tiling, chained commands, repeat, app launch, Shortcuts, and `raycast://`) with push-based `AXLiveCache` UI and menu targeting that rejects ambiguous or stale targets.
- **Deterministic safety controls** run in `SafetyGate` outside any LLM: hard-blocking `AXSecureTextField`, password managers, Yap self-clicks, locked sessions, and disallowed URL schemes; requiring 10 s single-use confirmation tickets for sensitive actions, risky chords, and destructive shell patterns; supporting `Esc Esc` and `"stop"` emergency stops; and offering six modes (`Assist`, `Review`, `Background`, `Drive`, `Guide`, and `Dry Run`). Includes MIT attribution in `NOTICE` for patterns adapted from Glide.
- **FluidAudio `0.18.7`** upgrades from `0.18.4` with decode-time custom vocabulary biasing, tail-speech fixes, and tensor reuse.
- **Beta notes:** Requires Accessibility permission and Ambient listening. Tiers T0–T2 are active today, with T3/T4 screen-escalation modules staged for follow-up wiring.

## 0.1.77 · Dec 18, 2026

- **Live search (Beta)** now focuses on short spoken English questions and ranks relevant sentences and evidence more cleanly. Turn on **Also suggest related topics** in Settings → Ambient to include phrases from ordinary conversation.
- **Live search for meeting questions** is a separate opt-in in Settings → Meetings. Pick **On device** for local results or **Web on click** to open a browser search when you click it. Meeting questions never trigger automatic web requests.
- **Caramel-2 narration (Beta)** adds an opt-in local voice in **Settings → Models → Individual Models → Read Aloud Voice** on Apple silicon Macs running macOS 15 or later (separate download). Enable **Automatic tone and pauses** for Read Aloud, Narrate screen, and `yap speak --tts-engine caramel`. Phonon remains the default.

## 0.1.76 · Dec 16, 2026

- **WhatsApp dictation** keeps live previews append-only and verifies the final edit against the composer to prevent repeated endings. When the draft can’t be verified, Yap copies the dictation for review.
- **Formatting** cleans up more spoken false starts and approximate durations even when the optional polish pass misses its deadline.

## 0.1.75 · Dec 16, 2026

- **Meeting briefs** bring a summary, decisions, open questions, tasks and scheduled events into the meeting sidebar. Yap uses the local model on longer meetings and leaves custom agent panels alone.
- **Add to Reminders** saves open tasks to your default list. **Add to Calendar** adds scheduled events when you click it. Review names and dates before exporting.
- **Settings → Meetings** has two independent options for Apple Reminders. Automatically add tasks assigned to you in new briefs, or keep completion and reopening in sync for reminders added by Yap. Both start off. Titles, due dates and deletions stay separate. Your Apple account may sync exported items to other devices.
- **Mark as me** in the speaker editor or right-click menu lets you make a saved speaker your Voice ID. If you already have one, review the merge to keep your profile and combine compatible samples. Yap blocks unsafe merges and keeps uncertain labels unconfirmed.

## 0.1.74 · Dec 15, 2026

- **Vibes** opens with speaking time. Pick Participation, Delivery, Curiosity or Tone, or pin up to three stats of your own. Conversations and dictations keep separate pins. The top-right cards button opens your layouts and sharing tools.
- **Rhythm** lets you select a date or drag across a range to see the conversations and dictations behind a change. Use Shift and the arrow keys to extend your selection.
- **People** compares two speakers only in conversations they shared. Filter by one-on-one or group, see how much time other voices took, and open the original conversation. Sparse samples still show speaking time.
- **Live typing** can resume when recognition revises several earlier words and the draft stops advancing. Yap checks the active field and caret before recovering. It also checks for softer speech when an earlier preview goes stale.
- **Dictation** removes more unfinished restarts, including “it works pretty it works perfectly.”

## 0.1.73 · Dec 15, 2026

- **Ambient live search (Beta)** now offers Automatic answers. When you select it, Yap sends short factual questions to DuckDuckGo Instant Answers and English Wikipedia, then uses a local model to summarize a source for the chip. Expand to check the passage or open full results in your chosen browser search engine.
- Web search stays off by default. Previous web users keep On click. Nearby voices can trigger automatic searches and filters can miss private details. Choose Off or On click for private conversations.
- **Offline questions** use the downloaded Gemma 4 E2B model when selected. Yap asks it to skip uncertain answers. AI summaries and answers can still be wrong.
- **Live typing** checks the original draft again after manual input and gives rich editors more time to confirm a paste. It can preserve a corrected acronym when the final transcript agrees. If the draft cannot be verified, Yap keeps a clipboard backup.
- **Dictation** better protects ordinary phrases from being merged into similar code names on screen.

## 0.1.72 · Dec 15, 2026

- **Ambient live search (Beta)** can now answer short English questions using your downloaded on-device language model. Disable On-device answers in Settings → Ambient to keep only local references and any saved matches. AI answers can be inaccurate.
- **Optional web search** lets you review the suggested query in the expanded chip, then open results in your browser. DuckDuckGo is the default. Choose Google, Bing or Brave Search in Settings → Ambient. Web search is off by default and requires a click for each query.

## 0.1.71 · Dec 15, 2026

- **Live search (Beta)** surfaces a quiet, expandable result while you speak. Turn it on in Settings → Ambient. It matches English phrases against your Mac’s dictionaries and a small offline reference, without a wake word or web search.
- **Only my voice** adds matches from pinned Ambient conversations and bookmarked turns after a Voice ID check on macOS 15 or later. Open a match in Yap to see the passage. The chip keeps the transcript hidden.
- **Vibes** shows total speaking time for each person. Use Trends → Time for day, week and month totals, including short and solo conversations.

## 0.1.70 · Dec 15, 2026

- Screen context now protects everyday phrases such as “and it” from similar-sounding words elsewhere on screen.
- Long dictations get better sentence and paragraph breaks. Yap also preserves lowercase nouns after company abbreviations such as “Inc.” in “Acme Inc. workspace.”
- If live typing can only update the end of a draft, Yap checks for missed words earlier in the text before sending. If words still differ, it keeps a clipboard backup.

## 0.1.69 · Dec 15, 2026

- Learned spellings now check each repeated word separately. Short learned names need both strong audio evidence and nearby words from a previous correction. A later recognition pass can also correct an earlier preview even when both heard the same words.
- Live typing checks for text already in place and handles rich editors that report attachments, line breaks or trailing spaces differently. If Yap can’t verify the edit, it keeps a clipboard backup and explains why.

## 0.1.68 · Dec 15, 2026

- Close Speak an Image with one click, Escape, or **Cancel & Close** while an image is rendering or regenerating. Closing cancels that render and prevents a late result from replacing your clipboard.
- Settings now shows your saved model tier separately from free-space recommendations. If you haven’t picked a tier, Yap highlights the highest fully installed tier.

## 0.1.67 · Dec 15, 2026

- Dictation now finishes in one pass. If local polish runs late, Yap keeps the formatted text in place. Pressing Return during live typing or final transcription stops further automatic insertion and leaves the full text available to copy.
- Live typing posts words together as they arrive. The typing indicator updates immediately on release, and optional shimmer no longer holds up the next words.
- Todos filter out vague promises, questions and incomplete phrases, including older suggestions. Room conversations require a match to your speaker. On-device rewrites must keep the original action and use details from the conversation.

## 0.1.66 · Dec 14, 2026

- Click a speaker’s name in a transcript and choose **Mark only this turn as Unknown** to correct one line without changing the others.
- In **Hear this voice**, uncheck background audio or another person’s voice before saving or confirming. Unchecked turns become Unknown. Only the checked clips are eligible for Voice ID when you exclude a clip.
- New Voice ID clips remember their source turn. Correcting a turn removes its linked sample and prevents Yap from reusing a mixed voice sample.

## 0.1.65 · Dec 13, 2026

- Fixed missed one-word LYLA app commands when background speech makes the recording longer. With a speaker selected, Yap can use the recognized word’s timing to check both the word and the full recording against that speaker.
- If a noisy “Helium” command is misheard twice, Yap can retry locally with a short lead-in. Only an exact match to the full request can open the approved app.

## 0.1.64 · Dec 13, 2026

- LYLA now checks short, exact app names against both the whole recording and the word with its edges intact. This helps Voice ID when a word crosses microphone blocks. Other actions keep their existing speaker checks.
- For an enrolled “Helium” launcher, LYLA can retry a few isolated mishearings locally. The second pass still has to hear the exact name.
- Manage Commands now distinguishes an unrecognized phrase from a matched command blocked by the current window or speech level.

## 0.1.63 · Dec 13, 2026

- In LYLA’s Manage Commands, choose who can trigger each custom command. Pick Anyone, Only me or a saved speaker. Existing commands keep their settings.
- Voice ID runs locally on macOS 15+ after the phrase matches. Unclear voices and missing profiles skip the action. Longer phrases work best, and recordings can still match.
- Agents can list enrolled speakers with `yap lyla speakers` and propose commands with `--speaker me` or `--speaker ID`. Changes still need your approval.

## 0.1.62 · Dec 13, 2026

- LYLA checks short commands that fall across audio blocks. For noisy speech it can retry an exact one-word app launcher or two-word screen command locally, keeping the whole recording.
- Manage Commands shows the last listener check. Run `yap lyla status` for current state and session counts. These diagnostics keep no audio, transcripts or screen text.

## 0.1.61 · Dec 13, 2026

- LYLA now formats screen text for speech before reading it aloud. Both custom commands and “Hey Lyla, what’s going on?” handle Markdown, links, lists, units and version numbers locally. Saved messages keep their exact wording.
- Long passages now respect the voice model’s chunk limit even when punctuation comes late.

## 0.1.60 · Dec 13, 2026

- Open Trends in Vibes to compare your speech or a named speaker’s by day, week or month. Explore pace, airtime, words per turn, questions and chill using saved conversations. Your dictations appear separately.
- Choose Narrate screen in LYLA custom commands to hear the latest accessible reply or visible text in the focused window. Try “what is this” with Exact matching. “Hey Lyla” is optional.
- Choose Read text aloud to speak a message you save with the command. This works even with screen context off.
- Agents can propose either action with `yap lyla add --narrate-screen` or `--speak`. Review and approve it in Manage Commands.

## 0.1.59 · Dec 13, 2026

- Edit learned corrections in Settings → Vocabulary. Existing rules keep their context restrictions.
- Voice Vibes share cards now include matching local artwork when available. Sharing another speaker’s card can generate and save a cover for their vibe.
- See airtime and call counts alongside speaking pace. Vibes accounts for group size when describing participation.
- Circle rankings and awards now need 20 mood-tagged meeting turns, counting up to 15 per call toward eligibility. Early samples stay visible, and tied scores share a rank.

## 0.1.58 · Dec 13, 2026

- Live typing can resume after the recognizer changes several words. On release, Yap can replace a long draft in place when it can verify the exact text and selection.
- Fixed a missed spoken correction where two similar verbs ran together, as in “thanks for posting pasting it here.”
- “Mute myself” stays on across Nearby sessions and reconnects until you unmute. The menu still offers shorter mutes.
- Search saved Ambient conversations with `yap ambient search` by phrase, date and speaker, with timestamps and surrounding turns.
- `yap transcribe` now uses your dictation model, vocabulary and replacements by default. Use `--raw` to skip personalization and polish.
- Offline live typing runs fewer transcription passes during long pauses.
- Resource history now includes child processes that were missed and keeps its CPU measurements consistent while Settings is open.

## 0.1.57 · Dec 13, 2026

- Fixed a live typing bug that could drop everything you said after a pause. If Yap can’t safely finish the edit, it copies the full dictation and lets you know.
- Live typing shows words sooner and reuses a complete transcript when you release Fn.
- Fluid Speech Pro rechecks short dictations that sound like configured names, including “Helium,” when the first pass uses an unexpected spelling or alphabet.
- Fixed a crash when saving LYLA commands. The command editor now includes examples you can customize.
- LYLA recognizes shorter, quieter app commands more reliably. For common words, turn on “Require Hey Lyla” to avoid accidental launches.

## 0.1.56 · Dec 12, 2026

- Create hands-free commands in Settings → Ambient → LYLA assistant → Manage Commands. Run an Apple Shortcut, open an app or website, or run a fixed shell command.
- Say the whole command on its own or require “Hey Lyla” per command. Choose Exact or adjust how closely an English paraphrase must match. Test a whole phrase without running the action.
- Let an agent propose commands with `yap lyla add`. Review and approve new or changed actions in Yap before they can run.

## 0.1.55 · Dec 12, 2026

- Try LYLA in Settings → Ambient. Say “Hey Lyla, dictate…” in an empty field or “Hey Lyla, what’s going on?” to hear the focused window. Voice commands and voice-confirmed sending are separate opt-ins.
- Open Changelog from the Yap menu or Settings → General to search release notes offline.
- Hear more speech in Ambient speaker previews. Yap now ranks clips by how much speech falls inside the eight seconds you can play.
- Keep eligible Ambient audio when transcription fails, even across consecutive failures. Yap still skips audio it cannot safely check for muted speakers.

## 0.1.54 · Dec 12, 2026

- Switch tabs faster and keep the interface responsive while Yap prepares artwork, transcripts, search results and history.
- Listen before confirming a speaker in Ambient. Short, overlapping and provisional turns are available when clean samples are scarce. Unlocked recordings play from memory.
- Keep Nearby Ambient status consistent between Home and Ambient. Follow-ups now distinguish yesterday and older dates.
- Use the earlier-day arrow beside landscape artwork, see aligned cue rows and keep the original conversation layout with a softly blurred day cover.
- Fix stale meeting details, delayed conversation jumps, hidden-tab shortcuts and late unlock responses.

## 0.1.53 · Dec 12, 2026

- Yap uses less graphics memory during long Ambient sessions. Hidden tabs and background windows pause their animations.
- Idle transcription and language model helpers now release memory sooner.

## 0.1.52 · Dec 11, 2026

- Dictation recognizes more Apple product names and can learn from your Mac’s spelling dictionary, text replacements and repeated terms in Yap.
- Saying “send message” gives local text cleanup a little more time before Yap presses Return.
- Home keeps follow-ups above Meetings so the recording controls stay near the top.

## 0.1.51 · Dec 11, 2026

- Home puts meetings beside the recording controls and recent dictations. You can switch Home and Vibes layouts from their headers.
- Landscape covers fade into the window behind the controls. Yap keeps visited tabs ready when you switch back.

## 0.1.50 · Dec 11, 2026

- Fixed repeated clauses and broken contractions that could appear when you released the dictation key.

## 0.1.49 · Dec 11, 2026

- Reduced CPU use after meetings and improved cleanup as you finish dictating.

## 0.1.48 · Dec 10, 2026

- Fixed a mix-up that could show another meeting’s cover or background when switching meetings.

## 0.1.47 · Dec 10, 2026

- Nearby Ambient shows when someone nearby is using Ambient so you can ask to mute your voice.

## 0.1.46 · Dec 10, 2026

- Meeting covers now blend into the window background and tint nearby controls.

## 0.1.45 · Dec 10, 2026

- The model manager shows how much storage local models need and offers three download sizes.

## 0.1.44 · Dec 10, 2026

- Generate cover art on your Mac and describe an image aloud to create it with Speak an Image.

## 0.1.43 · Dec 10, 2026

- Live dictation updates more smoothly as Yap revises the words you’re speaking.

## 0.1.42 · Dec 10, 2026

- Turn on Type as you speak to see words appear in the active text field before you release the key.

## 0.1.41 · Dec 10, 2026

- Meetings finish processing faster, and collaborators catch up sooner when they join a session.

## 0.1.40 · Dec 9, 2026

- Reduced startup work and memory use by unloading idle speech models.

## 0.1.39 · Dec 9, 2026

- Live transcripts distinguish speakers as they talk. Ambient uses less power while listening.

## 0.1.38 · Dec 9, 2026

- Improved speaker recognition and how Ambient separates voices in conversations.

## 0.1.37 · Dec 9, 2026

- Select a person in Voice Vibes to see their individual report.

## 0.1.36 · Dec 9, 2026

- Local AI cleanup now starts while you’re still dictating to reduce the wait after you finish.

## 0.1.35 · Dec 9, 2026

- Yap includes a local language model helper for Apple Silicon.

## 0.1.34 · Dec 9, 2026

- Browse Ambient recordings by day and revisit saved moments in one place.

## 0.1.33 · Dec 9, 2026

- Ambient brings conversations, meetings and room sounds together on one timeline.

## 0.1.32 · Dec 9, 2026

- Share your Voice Vibes report as an image.

## 0.1.31 · Dec 9, 2026

- Voice Vibes introduces a Chill Score, voice profiles and seven ways to view your report.

## 0.1.30 · Dec 8, 2026

- Dictation turns more spoken numbers and expressions into written forms.

## 0.1.29 · Dec 8, 2026

- Zoom the multitrack timeline to inspect a short passage or fit the whole meeting.

## 0.1.28 · Dec 8, 2026

- Fixed a row of sound events that could take up too much space on the multitrack timeline.

## 0.1.27 · Dec 8, 2026

- Improved speaker separation in recordings with several voices and a silent system audio track.

## 0.1.26 · Dec 8, 2026

- Event Hooks can run local commands when Yap finishes tasks such as dictation or meeting transcription.

## 0.1.24 · Dec 8, 2026

- Install Yap’s local coding agent integrations from Settings.

## 0.1.23 · Dec 8, 2026

- Simplified the meeting list and made collaborative rooms easier to spot.

## 0.1.22 · Dec 8, 2026

- Improved dictation inserted in the middle of a sentence, voice commands, clipboard pasting and rejoining rooms.

## 0.1.21 · Dec 7, 2026

- Added optional always-on Ambient recording, support for longer sessions and controls for recording storage.

## 0.1.20 · Dec 7, 2026

- Improved overlapping speech in transcripts recorded with several microphones in the same room.

## 0.1.18 · Dec 7, 2026

- Automatic capture mode picks the audio source for a call or an in-person meeting.

## 0.1.17 · Dec 7, 2026

- Fixed timing drift between microphones in collaborative rooms.

## 0.1.16 · Dec 7, 2026

- Discover nearby Yap users and record a shared meeting with multiple microphones.

## 0.1.15 · Dec 7, 2026

- Choose from ten layouts for the stats header on Home.

## 0.1.14 · Dec 7, 2026

- **Native Multitrack + Scratchpad Meeting Workspace with Real Audio Waveforms:** Redesigned the Home & Meeting views in native SwiftUI with a live Notes scratchpad + transcript rail, a Today activity ribbon, and a Multitrack review timeline backed by real per-channel (`MIC` / `SYS`) RMS waveforms, `S` solo speaker filtering, scrubbing, and synchronized word-level karaoke highlighting during meeting audio playback (`audio.m4a`).
- **Resume Recording into Existing Meetings:** Resume recording directly into any completed or interrupted meeting from the review header, recovery view, or Meetings context menu — sample-aligning `mic/` and `sys/` channels across the resume boundary, preserving notes, speaker renames, and prior transcript turns, and regenerating combined playback audio on stop.
- **Pause/Mute Meeting Recording & Quick Notes Floating HUD Overlay:** Pause and resume meetings cleanly without injecting dead air, jot synced Quick Notes right from the floating meeting chip, drag the chip flush to any screen edge (fixed invisible left-side panel padding and left/right edge anchoring), and stop immediately in one click from the chip (fixing the truncated `"..."` stop button).
- **Empty Meeting Auto-Discard & Multi-Sample Speaker Profiles:** Automatically discards accidental silent meetings (`0` words & empty notes), adds speaker autocomplete + editable profiles + multi-sample voice signatures, and updates the macOS app icon to **Caret Halo**.
- **Stability & Dictation Accuracy Fixes:** Fixed a `SIGTRAP` crash in `MeetingBleedGate` when mic audio started at frame 0 or on short tail windows, prevented `YapFormatter-65M` from deleting `"I mean"` / `"you know"` on short sentences or after quoting verbs, and blocked local AI polish (`LFM2.5`) from inventing leading greetings (`"Hey, "`) or closers in chat apps.
- **213 passing Swift tests.**

## 0.1.13 · Dec 6, 2026

- **Home-integrated Meeting Notetaker & Speaker Diarization:** Record full online calls (`Online Call` dual-channel mic + CoreAudio system audio tap) or in-person discussions (`Room Mic`) directly from the **Home** tab with a live transcript, a Granola-style **Notes** scratchpad (`notes.md`), inline title & speaker renaming, transcript search, one-click Markdown/transcript copy, crash-resilient 60 s WAV chunking, and offline NVIDIA Nemotron 3 + WeSpeaker diarization.
- **Continue hands-free dictation into a Meeting Note:** When locked into hands-free dictation (`fn + Space` or double-tap `fn`), the bottom HUD pill now includes a one-click **Meeting** button that seamlessly promotes your in-progress recording into a live Meeting Note — preserving all audio already spoken, sample-aligning dual-channel capture, continuing the timer seamlessly on the floating meeting chip, and populating live transcript immediately.
- **Independent draggable Meeting Chip, global hotkey, voiceprint memory, & model setup:** Adds a separate draggable top-right `MeetingHUD` chip so hold-to-talk `fn` dictation keeps working simultaneously during meetings, a customizable global **Meeting toggle** shortcut in Settings → Hotkey, automatic cross-meeting speaker recognition via enrolled WeSpeaker voiceprints (`voiceprints.json`), and a one-click Home setup banner + background pre-download for diarization models (`yap-helper meeting-setup`).
- **Redesigned Settings → Speech Model & layout polish:** Groups speech models into **Speed & Accuracy** presets (**Instant**, **Fast & Light**, **Most Accurate**) with visual latency/accuracy metrics and live on-Mac median speed from your history, removes the redundant `Use` button on cached models, and fixes Settings & History scroll views to span the full window width.
- **Spoken `"dot"` filename snapping:** Spoken filenames like *"core ml data dot bin"* now snap cleanly to visible on-screen code/model filenames (`.bin`, `.mlmodelc`, `.wav`, `.log`, `.p8`, etc.).
- **Release & notarization docs (`RELEASING.md`) + 200 passing Swift tests.**

## 0.1.12 · Dec 6, 2026

- **Dictation accuracy & reliability overhaul:** Fixed streaming cold-start blank-output deadlocks (`LabNativeRNNT` / `LabStream`, gated by voiced-speech detection with zero no-speech hallucinations), replaced wall-clock speculative validity checks with a sample-clock `CaptureTimeline` + noise-floor-anchored quiet-speech threshold (`App` / `Recorder`), and added speculative pre-transcription during held silence for `fluid-speech-pro` and `fluid-speech-mini` (up to 15 s takes).
- **Safer text cleanup & vocabulary snapping:** Hardened `Formatter.restarts()`, `Formatter.fragments()`, `DisfluencyCleaner`, and `SentenceRepairer` against clause deletions, polarity flips, broken `"an"`/`"a"` articles, and code-switching word drops; stopped unverified screen-context distractors from overwriting everyday English words (`"start"` → `"Stuart"`, `"links"` → `"Linux"`) while keeping explicit user dictionary terms intact.
- **Opt-in local AI polish & formatting (`localPolish`):** Added a **Polish & format with local AI** toggle in Settings → Text and the menu bar (off by default) backed by the shared local `LFM2.5-1.2B` `llama-server` (`DictationRewriter`), with app-aware tone (`casual chat`, `email`, `technical`, `standard`), raw-speech formatting support, speculative pre-polish, and deterministic safety guardrails against chatbot drift, negation flips, or dropped numbers/code tokens.
- **Expanded test coverage:** 175 passing Swift tests covering speculative invariants, formatter safety, vocabulary snapping, and local AI rewrite guardrails.

## 0.1.11 · Dec 6, 2026

- **Sub-millisecond speculative streaming dictation (`parakeet-unified-streaming`):** Streams audio live via `Parakeet Unified 0.6B Streaming` with a forkable virtual-pad engine, Native Accelerate RNNT decoder, Apple Silicon AMX formatters (zero ANE contention), pre-armed `⌘V`, and speculative pre-flush during held silence so key-up → paste drops from ~350–450 ms to ~0–2 ms on normal pauses (~18 ms on tight releases).
- **Compact `fluid-speech-mini` model:** Adds Fluid Speech Mini (~253 MB ANE) as a lightweight English option alongside Fluid Speech Pro and Parakeet.
- **Audio & paste reliability upgrades (credited to FluidVoice & Handy):** Adds off-main serial `AVAudioEngine` retirement drain for faster Bluetooth A2DP recovery, `mach_absolute_time()` host-time boundary trimming, 45-tap Kaiser `vDSP` 3:1 FIR decimation, adaptive VAD release tail, and event-driven `NSPasteboardOwner` promised pasteboard receipts for reliable clipboard restoration and auto-send.
- **Local realtime clipboard-to-speech narration:** Adds menu-bar `Read Clipboard` / `Read Clipboard (Verbatim)` using `SpeechFormatter`, optional local `LFM2.5-1.2B` rewrite (`SpeechRewriter`), and Gradium `Phonon 31M` streaming playback (`Speaker`) with live HUD waveform and Esc/hotkey interruption.
- **Rich dictation timing telemetry:** Records per-take path (`speculative_hit`, `speculative_join`, `streaming`, `offline`), `keyUpMs`, `tailMs`, `asrMs`, `formatMs`, `insertMs`, `speculateMs`, `silenceAtKeyUpMs`, model, and focused app in `history.jsonl`.
- **Security, focus, updater, and reliability hardening:** Locks auto-send to the focused app/element captured at dictation end, hardens hotkey/modifier handling and Electron edit learning, improves atomic updater verification and CLI reliability, and expands tests to 164 passing cases.

## 0.1.10 · Dec 4, 2026

- **Fixed `fn` / Globe key opening the macOS Emoji Picker:** When `fn` is your dictation key, Yap now intercepts bare `fn` presses at the HID event tap and swallows them before macOS can pop up the Emoji & Symbols picker — even when no text input is focused.
- **Spoken hashtag & issue numbers + contextual screen-phrase fixes:** Spoken issue references like *"Finish hashtag 1, 2, 5, 4, 9"* now become `#12549`, and short misheard words flanked by matching on-screen words (*"Round or picker"* when *"Round org picker"* is on screen) snap cleanly to the on-screen spelling.
- **Fixed automatic learning from your edits in Electron & rich-text apps:** `EditObserver` now reads Chromium/Electron `contenteditable` fields (T3 Code, Slack, Linear, Notion, Chrome) via `AXTextMarkerRange` and child text nodes, normalizes non-breaking spaces and rendered backticks, watches for 30 s with retry, and safely learns contextual phrases + acoustic vocabulary terms even when a stop-word was misheard.
- **Lower memory footprint & smaller binary:** Stripped the release executable (`25 MB → 17 MB`), freed idle audio recording buffers and closed-window SwiftUI view trees, added `autoreleasepool` scopes around Core ML warm-up, and serialized startup model loading to avoid memory spikes.

## 0.1.9 · Dec 4, 2026

Thanks to [@nandanhere](https://github.com/nandanhere) for reporting the crash ([#2](https://github.com/xrehpicx/yap/issues/2)).

- **Fixed a crash on some Macs:** Yap could quit with a Metal error shortly after launch, usually around the first dictation, on macOS 26.6 with an M3 Pro. The formatter and YapRepair models let Core ML use the GPU, and preparing them there could abort the app. Both now run only on the Neural Engine and CPU, which is also faster: on an M4 Max, formatting takes 2.9 ms at the median instead of 7.2 ms, and 4.7 ms instead of 15.7 ms at p90.
- **Faster first dictation after launch:** both models now make one throwaway prediction while Yap starts, so the first take no longer pays for Core ML's setup. Before, that setup added up to about 1.3 s.

## 0.1.8 · Dec 1, 2026

Thanks to [@AR13570](https://github.com/AR13570) for all of this release ([#1](https://github.com/xrehpicx/yap/pull/1)), their first contribution.

- **Up to five hotkeys:** keep fn and add more keys or shortcuts alongside it, such as Right ⌥ or ⌃⌥Space. Any of them starts a dictation. Add them in Settings, where they sit on one line (click + to add, click a key to change it, hover it to remove it, and each preset chip adds or removes its key), or with `yap hotkey add <keys>` and `yap hotkey remove <keys>`.
- **Double-tap for hands-free:** double-tap the dictation key, whichever it is, to start a hands-free take. Holding fn (or another modifier hotkey) and tapping Space still works too. Tap it again, or click the pill's stop button, to finish.
- **New sounds:** a short mechanical click when a take starts and a softer one when it ends, replacing Tink and Pop. A double tap answers its second tap with a brighter click as hands-free turns on.
- **Mouse buttons as hotkeys:** the middle button and the side buttons (`middle_click`, `mouse_back`, `mouse_forward`), alone or with modifiers. They are stored in the new `extraHotkeys` config key, and existing configs keep working unchanged.

## 0.1.7 · Nov 29, 2026

- **Comprehensive spoken self-corrections (single, inline, chained, and multi-correction clips):**
  - Supports all natural spoken repair cues (`I mean`, `I meant`, `sorry`, `actually`, `wait`, `no`, `no wait`, `wait no`, `actually no`, `my bad`, `or rather`, `make it`, `scratch that`) without wiping the whole sentence when only a single slot or phrase was revised.
  - Adds inline mid-sentence parenthetical repairs (*"Can you send it to John, sorry, Sarah, before standup?"*), delayed interior slot repairs (*"Let's meet on Tuesday in the conference room. I mean Wednesday."*), `"not X"` retractions without `"I mean"` (*"Update App.swift, not App.swift, Updater.swift."*), trailing `"X, I mean."` / `"X, sorry."`, and multi-step chained or independent corrections inside a single voice clip.
  - Upgraded `YapRepair-22M` to v2 with multi-pass 3-attempt false-start collapse and equal-length 1-slot uncued revisions (*"Meet me at 5. Meet me at 6."*, *"Open the settings tab. Open the history tab."*) while keeping parallel multi-platform commands (*"Let's test it on macOS 14. Let's test it on macOS 15."*) and two-step instructions untouched.
  - Prevented `Vocabulary.unifyWithinNote` from rewriting prose verbs like `"Update"` into code filename stems like `"Updater"` (from `Updater.swift`), and prevented stray sentence breaks after dotted code filenames.

## 0.1.6 · Nov 29, 2026

- **Phrase & slot-level `"I mean …"` self-corrections:** Handles spoken mid-phrase corrections like *"Is there season three in Chainsaw Man? In I mean season two in Chainsaw Man?"* → *"Is there season two in Chainsaw Man?"*, *"Let's meet on Tuesday at 5. I mean Wednesday at 5."*, and *"Send it to John. I mean Sarah."* before filler cleanup strips `"I mean"`.

## 0.1.5 · Nov 29, 2026

- **Uncued sentence-level self-corrections (`YapRepair-22M`):** Bundled a fast (~2 ms) 22M int8 Core ML cross-encoder alongside `YapFormatter-65M` so when you start a sentence, change your mind, and immediately restate it without saying "scratch that" (e.g. *"Can you run auto update? Can you create an auto-update thing…"*), Yap cleanly drops the false start while keeping legitimate multi-step instructions untouched. Zero overhead on single-sentence dictations.

## 0.1.4 · Nov 29, 2026

- **Built-in auto-updater & update notifications:** Yap checks GitHub Releases automatically and notifies you when a new version is out via a macOS notification, a slim in-window banner, and an "Update to …" item in the menu bar. **Install & Restart** verifies both the SHA-256 checksum and Developer ID signature (same team ID) before swapping the bundle. Opt into **Install updates automatically** in Settings ▸ Updates (or `yap config set autoUpdate true`) to install silently when you've been idle for ~90 seconds so dictation is never interrupted.
- **Improved spoken self-correction handling:** Catches cross-punctuation verbatim restarts (`"Fix the crash. Fix the crash that happens when..."`), dangling abandoned clauses (`"Can you add an option to? Can you add a setting..."`), and unambiguous spoken retraction cues (`"wait, no,"`, `"no, wait,"`, `"actually, no,"`, `"never mind,"`), plus sentence-atomic neural repair decoding in `DisfluencyCleaner`.
- Aligned `yap-helper batch-eval` / `batch-transcribe` formatting order with live dictation.

## 0.1.3 · Nov 28, 2026

- An on/off switch at the top of the menu turns Yap off without quitting: the hotkey goes back to macOS, the screen is not read, and the microphone is released. The model stays loaded, so switching back on is instant. Also `yap on` and `yap off`; `yap status` and `yap doctor` show it. The setting survives restarts.
- The menu's status line lines up with the items below it.
- Text on screen no longer rewrites everyday words. With `YAP_CODESIGN_IDENTITY` in a terminal, "I don't know" came out as "IDENTITY know"; a phrase now has to be close in letters as well as sound, and contractions are read as whole words.
- A name on screen that sounds exactly like an everyday word is checked against the audio, so "cloud" can become Claude when Claude is on screen. A corrected name keeps its possessive.
- Formatting removes "like" as a filler, cut-off words ("th if" → "if"), phrases started twice ("you should you should" → "you should"), "that okay, …", a trailing "I mean" or "basically", and "So" opening a sentence. "Gonna" becomes "going to", and measurements are written in digits ("thirty-five minutes" → "35 minutes").
- FluidAudio 0.18.4.
- For contributors: `yap-helper batch-eval` runs many recordings through the app's own steps, and `scripts/eval-wispr.py` scores them against reference transcripts with and without text on screen.

## 0.1.2 · Nov 28, 2026

- Improved paragraph breaks and recognition of compound words and spoken corrections.

## 0.1.1 · Nov 28, 2026

- Added on-device formatting for longer dictations, including sentence breaks and balanced quotes.

## 0.1.0 · Nov 28, 2026

First release.

- Hold-to-talk dictation with NVIDIA Parakeet on the Neural Engine, about 50 ms from release to text.
- Pastes into the focused text field, or copies when nothing editable has focus.
- Formatting: filler words, stutters, spoken and natural lists, numbers said in pieces ("seven two seven" → 727), "new line", "new paragraph", "scratch that", spoken punctuation.
- Screen context: names and jargon visible on screen are checked against the audio and spelled right, with no added delay unless a correction is made. Identifiers such as RE-727 or python3 are matched exactly.
- Hands-free mode (hold fn, tap Space) with a stop button.
- Auto-send: press Return after pasting, per app or everywhere.
- Menu bar app with status, recent dictations, and quick settings.
- `yap` CLI: start, stop, doctor, hotkey, model, config, send, transcribe, history, logs, login item.
