#import <Foundation/Foundation.h>

// Send Logs helpers: keep the log readable and short.

// One stream request (playlist, segment, probe…). Master playlists are logged
// in full and mark a stream being opened; for everything else the first of
// each kind per stream is logged and the rest are counted into a summary line
// once a minute. `via` names the hook ("__NSURLSessionLocal", "routed via
// proxy", "NOT routed"…).
void twab_logRequest(NSString *via, NSURL *url);

// A stream playlist was read for ad markers (counted into the stream summary).
// Only playlists that go through a proxy can be read; direct ones go straight
// to the video engine.
void twab_notePlaylistChecked(BOOL hasAds);

// The player stalled after it had started, or fell behind live (both counted
// into the stream summary).
void twab_notePlayerStall(double seconds);
void twab_notePlayerBehind(void);

// ─── Status snapshot ────────────────────────────────────────────────────────
// Each feature registers a one-line summary of where it stands (what's loaded,
// what's still waiting, what failed). Changed lines are logged as
// [TWAB-Status] at every log save (every 2 minutes and on going to the
// background), and the whole set heads every Send Logs file, so a report shows
// what was stuck even when nothing logged an error. Providers run on the main
// thread; keep them cheap and never include chat text or names.
void twab_statusRegister(NSString *name, NSString *(^provider)(void));
// Shown in the Send Logs header only, never logged on change (for lines
// that change often or matter only when reading a report).
void twab_statusRegisterHeaderOnly(NSString *name, NSString *(^provider)(void));
// "name: summary" lines, in registration order. Main thread.
NSArray<NSString *> *twab_statusLines(void);
// Logs the lines that changed since the last call. Main thread.
void twab_logStatusChanges(void);
