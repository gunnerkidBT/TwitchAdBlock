#import <Foundation/Foundation.h>

// Safari requires a principal class; the extension itself is all JavaScript
// (Resources/content.js), so messages from it are just answered empty.
@interface SafariWebExtensionHandler : NSObject <NSExtensionRequestHandling>
@end

@implementation SafariWebExtensionHandler
- (void)beginRequestWithExtensionContext:(NSExtensionContext *)context {
    [context completeRequestReturningItems:@[] completionHandler:nil];
}
@end
