#import <Foundation/Foundation.h>

// TwitchMods' settings. Reading one from NSUserDefaults takes about 0.02 ms,
// and some are read for every view laid out, network reply and chat message,
// so on/off values are kept in memory until a setting changes.
@interface TWABDefaults : NSUserDefaults
@end
