// settingsdump.x
// TubeReplacer
//
// 14.x/15.x diagnostics: when the settings screen or the account panel appears, log the texts it shows, so a log says
// which rows (Sign in / Switch account / ...) the app built.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static void TRCollectTexts(UIView *v, NSMutableArray *out, int depth) {
    if (depth > 24 || [out count] > 80) return;
    NSString *t = nil;
    if ([v isKindOfClass:[UILabel class]]) t = [(UILabel *)v text];
    else if ([v isKindOfClass:[UIButton class]]) t = [(UIButton *)v titleForState:UIControlStateNormal];
    if ([t length]) [out addObject:t];
    else if ([v.accessibilityLabel length] && ![v isKindOfClass:[UIImageView class]]) [out addObject:[NSString stringWithFormat:@"{%@}", v.accessibilityLabel]];
    for (UIView *s in v.subviews) TRCollectTexts(s, out, depth + 1);
}

static void TRDumpScreen(UIViewController *vc, NSString *what) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSMutableArray *texts = [NSMutableArray array];
        if ([vc isViewLoaded]) TRCollectTexts(vc.view, texts, 0);
        NSLog(@"[TubeReplacer] screen %@ (%@): %@", what, NSStringFromClass([vc class]), [texts componentsJoinedByString:@" | "]);
    });
}

%hook YTSettingsViewController
-(void)viewDidAppear:(BOOL)a { %orig; TRDumpScreen((UIViewController *)self, @"settings"); }
%end
%hook YTAccountPanelViewController
-(void)viewDidAppear:(BOOL)a { %orig; TRDumpScreen((UIViewController *)self, @"account panel"); }
%end
%hook YTAccountPanelBodyViewController
-(void)viewDidAppear:(BOOL)a { %orig; TRDumpScreen((UIViewController *)self, @"account panel body"); }
%end
