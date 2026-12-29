#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Text storage content that can give TextKit several elements in the place of one paragraph.
///
/// This is not in Swift, because a Swift override of `enumerateTextElements` breaks TextKit.
/// `NSTextLayoutManager` keeps a pointer to a `__block` variable on its stack while it goes
/// through the elements. Swift may copy the block that it gets, and always does so in a debug
/// build. That moves the variable to the heap, so TextKit no longer finds its text container,
/// and stops after the first paragraph. Here the block is only called, and never copied.
@interface ReplacingContentStorage : NSTextContentStorage

/// The elements to use instead of `element`, in the order of the text, or nil to keep it.
/// `used` is all of them at first. Change it to leave out those before `location`, or with
/// `reverse` those after it.
- (nullable NSArray<NSTextElement *> *)elementsInPlaceOf:(NSTextElement *)element
                                                    from:(nullable id<NSTextLocation>)location
                                                 reverse:(BOOL)reverse
                                                    used:(NSRange *)used
    NS_SWIFT_NAME(elements(inPlaceOf:from:reverse:used:));

@end

NS_ASSUME_NONNULL_END
