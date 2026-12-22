# iOS video QA

`scripts/ios_video_qa.sh` is run before every TestFlight cut. It builds Yap for the iOS
Simulator, records a tour of its main pages, checks the recording, and leaves a folder for a
reviewer to look through. It needs Xcode and nothing else.

```sh
scripts/ios_video_qa.sh --dry-run        # the plan; changes nothing
scripts/ios_video_qa.sh                  # on "Yap QA iPhone 16 Pro"
scripts/ios_video_qa.sh --disposable     # on a new simulator, deleted afterwards
scripts/ios_video_qa.sh --udid <UDID> --output-dir ~/yap-qa/build-13

# Build once, record again:
scripts/ios_video_qa.sh --derived-data ~/yap-qa/dd
scripts/ios_video_qa.sh --derived-data ~/yap-qa/dd --skip-build
```

Exit status: `0` passed, `1` a check failed, `2` refused, `3` could not run. With `2` or `3`
there is no report: treat it as not passed.

## The tour

Cold launch on Meetings, the Ambient deck, the Ambient timeline (scrolled by the link to its
newest photo), Vibes, Settings, Keyboard settings, the keyboard preview, and back to Meetings.
The pages are opened with Yap's own `yap://` links; `CHECKPOINTS` at the top of the script is
the list. Nothing is tapped, so the deck shows its device switcher and stays on "This iPhone";
the paired Mac's session is the card on the Meetings tab.

## The results

| File | What it is |
| --- | --- |
| `qa_summary.md` | The verdict, each check, and a table of the pages |
| `qa_report.json` | The same for a program, with `schema_version` |
| `yap-ios-qa.mp4` | The recording, H.264 |
| `screenshots/`, `keyframes/` | Each page as the simulator drew it, and as the video has it |

| Check | Fails when |
| --- | --- |
| `app_is_head` | The app was not built by this script from the current commit with `ios/` unchanged |
| `video_finalized`, `video_is_h264`, `video_covers_tour` | The movie is broken, in another codec, or too short |
| `every_page_reached` | Yap or a link gave up on the way; `run.stopped_at` says where |
| `no_blank_frames` | Between the status bar and the tab bar, 99.5% of a page is one shade |
| `pages_change` | A page looks like the one before it: a link went nowhere, or an alert covers it |
| `zero_crashes` | macOS has a new crash report of Yap or an extension that names this simulator. One that is damaged or names none is not counted |
| `clean_exit` | Yap was not one process from launch to quit |

A pass says that the pages open and are not blank. Whether they look right is for the reviewer.
It is a Debug build, with no microphone or camera behind it.

## Privacy

Yap runs in a home folder made for the run, on made-up data, with a stand-in for the paired Mac
on `127.0.0.1`. A small library loaded at launch points Yap there. Before recording, the script
checks that Yap really uses that folder, and stops if not. The report has no paths, names, log
messages or crash reports in it: only counts and, for a crash, the process, exception and signal
if they are on a fixed list (`UNKNOWN` if not). Two things to know:

- The simulator's Home Screen is in the first second of the video, with any widgets on it.
- Paired Computers & Sync is left out of the tour: it lists the real Macs on the network.

## Safety

- Every `simctl` call goes through an allowlist. `erase` is not on it. `shutdown` and `delete`
  work only on the simulator that run created with `--disposable`.
- `iPhone 18 Pro` (`0C0F9F75-…`) is refused even as a target. `Yap QA iPhone 16 Pro`
  (`A3B91195-…`) may be recorded on, and is never erased, shut down or deleted.
- The run is refused if Yap is already running on the simulator (`--replace-running` goes ahead)
  or if another run is using it.
- `--skip-build` is refused while `ios/` has uncommitted or new files. The app also has to be,
  file for file, the one this script built from the current commit; else `app_is_head` fails.
- The installed Yap is replaced by this build, with its data left alone. `yap://` links are
  allowed on that simulator, as answering "Open" once would.
- `--output-dir` has to be new or empty, with no `..` or symbolic link in it, and outside any
  git checkout. Only the process this script started is ever signalled.

## Tests

`scripts/test_ios_video_qa.sh` tests the options, the guards, the paths, the report and whole
runs against a stand-in for `xcrun`. It needs no simulator.
