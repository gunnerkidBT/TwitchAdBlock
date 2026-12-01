#import <Foundation/Foundation.h>

// obj[path[0]][path[1]]… for parsed JSON: nil if any step isn't a dictionary
// (JSON null is NSNull, and subscripting that throws).
static inline id twab_dig(id obj, NSArray<NSString *> *path) {
    for (NSString *key in path) {
        if (![obj isKindOfClass:NSDictionary.class]) return nil;
        obj = ((NSDictionary *)obj)[key];
    }
    return obj == (id)kCFNull ? nil : obj;
}
static inline NSString *twab_digString(id obj, NSArray<NSString *> *path) {
    id v = twab_dig(obj, path);
    return [v isKindOfClass:NSString.class] ? v : nil;
}
static inline double twab_digNumber(id obj, NSArray<NSString *> *path) {
    id v = twab_dig(obj, path);
    return [v isKindOfClass:NSNumber.class] ? [v doubleValue] : 0;
}
