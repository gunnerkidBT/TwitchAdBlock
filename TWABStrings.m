#import "TWABStrings.h"
#import "TWABStringsTable.h"

BOOL twab_locEnglish;

// Same language the app itself runs in, so the settings match the screens
// around them ("es", "es-MX" -> es; Traditional Chinese -> zh-Hant).
static NSDictionary<NSString *, NSString *> *twab_loadStrings(NSString *app) {
    for (size_t i = 0; i < sizeof(kStringTables) / sizeof(kStringTables[0]); i++) {
        NSString *lang = @(kStringTables[i].lang);
        if (![app isEqualToString:lang] && ![app hasPrefix:[lang stringByAppendingString:@"-"]]) continue;
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        for (const TWABString *s = kStringTables[i].strings; s->key; s++) m[@(s->key)] = @(s->text);
        return m;
    }
    return @{};
}

static NSDictionary<NSString *, NSString *> *twab_strings(void) {
#ifdef TWAB_TEST_SERVER
    // Test runs look at the settings in another language without changing the phone's.
    extern NSUserDefaults *tweakDefaults;
    NSString *test = [tweakDefaults stringForKey:@"TWTestLanguage"];
    if (test.length) return twab_loadStrings(test);
#endif
    static NSDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = twab_loadStrings(NSBundle.mainBundle.preferredLocalizations.firstObject ?: @"en"); });
    return d;
}

NSString *twab_loc(NSString *key, NSString *english) {
    return (twab_locEnglish ? nil : twab_strings()[key]) ?: english;
}
