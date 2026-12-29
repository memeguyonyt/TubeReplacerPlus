#import "YTRPConverterListController.h"
#import <Preferences/PSSpecifier.h>

@implementation YTRPConverterListController
- (id)specifiers {
    if (_specifiers == nil) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Converter" target:self];
    }
    return _specifiers;
}
@end
