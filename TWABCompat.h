#import <Foundation/Foundation.h>

// Twitch-update change detection (TWABCompat.m).
//
// 1. Every %hook class and method (TWABHookList.h, generated at build time)
//    is checked against the running Twitch: [TWAB-Compat] hooks …
// 2. Features mark the first time they actually do their job; that's kept
//    per Twitch version, so after an update the log lists what worked on
//    the last version but hasn't yet on this one.
// 3. GQL operation names the app sends are kept per Twitch version: new ones
//    are logged, and ones our code relies on that haven't been seen yet.

// A feature did its job (cheap after the first call per launch). Keys are
// short ids like "ad-strip"; any thread.
void twab_featureWorked(NSString *key);

// A request about to go out; GQL operation names are noted. Any thread.
void twab_compatNoteRequest(NSURLRequest *request);
