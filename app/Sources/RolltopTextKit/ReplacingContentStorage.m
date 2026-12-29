#import "ReplacingContentStorage.h"

@implementation ReplacingContentStorage

- (NSArray<NSTextElement *> *)elementsInPlaceOf:(NSTextElement *)element
                                           from:(id<NSTextLocation>)location
                                        reverse:(BOOL)reverse
                                           used:(NSRange *)used {
    return nil;
}

- (id<NSTextLocation>)enumerateTextElementsFromLocation:(id<NSTextLocation>)location
                                                options:(NSTextContentManagerEnumerationOptions)options
                                             usingBlock:(BOOL(NS_NOESCAPE ^)(NSTextElement *))block {
    BOOL reverse = (options & NSTextContentManagerEnumerationOptionsReverse) != 0;
    return [super enumerateTextElementsFromLocation:location
                                            options:options
                                         usingBlock:^BOOL(NSTextElement *element) {
        NSRange used = NSMakeRange(0, NSNotFound);
        NSArray<NSTextElement *> *elements = [self elementsInPlaceOf:element from:location reverse:reverse used:&used];
        if (!elements) return block(element);
        used = NSIntersectionRange(used, NSMakeRange(0, elements.count));
        for (NSUInteger i = 0; i < used.length; i++) {
            NSUInteger index = reverse ? NSMaxRange(used) - 1 - i : used.location + i;
            if (!block(elements[index])) return NO;
        }
        return YES;
    }];
}

@end
