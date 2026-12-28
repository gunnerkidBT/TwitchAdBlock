#import <Foundation/Foundation.h>

// Settings text in the app's language (translations/*.json), else the English
// given here.
NSString *twab_loc(NSString *key, NSString *english);

// While on, twab_loc gives the English text (settings search finds a row by
// its English name too). Main thread.
extern BOOL twab_locEnglish;

#define LOC(x, d) twab_loc(x, d)
