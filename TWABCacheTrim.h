#import <Foundation/Foundation.h>

// Size limits for the emote image caches on disk (Caches/TwitchAdBlock).
// Least recently used files go first; files are "used" when their
// modification date is refreshed on read.

// Bytes the emote image caches used at their last check (chat + picker), or
// 0 before the first check finishes.
unsigned long long twab_emoteImageCacheBytes(void);

// Adds a newly written file to the running totals (the folders are measured
// again at each trim, which corrects overwrites).
void twab_emoteImageCacheNoteWrite(BOOL picker, unsigned long long bytes);

// Deletes every cached emote image (Reload Emotes). Runs in the background.
void twab_clearEmoteImageCaches(void);

// Emote Storage setting: total MB, the choices, and a trim with the new
// limit right away (after the setting changes).
NSInteger twab_emoteStorageMB(void);
NSArray<NSNumber *> *twab_emoteStorageOptions(void);
void twab_emoteStorageChanged(void);

// Folder paths, created if missing.
NSString *twab_chatEmoteImageDir(void);
NSString *twab_pickerThumbDir(void);
