#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>

static NSString * const IKBeeKey = @"IKDualGram.BeegramEnabled";
static NSString * const IKRyukKey = @"IKDualGram.RyukGramEnabled";
static NSString * const IKPendingKey = @"IKDualGram.StartupPending";
static BOOL IKSafeMode = NO;

static const struct section_64 *IKFindSection(const struct mach_header_64 *mh, const char *wanted) {
    if (!mh || mh->magic != MH_MAGIC_64) return NULL;
    const uint8_t *p = (const uint8_t *)mh + sizeof(struct mach_header_64);
    for (uint32_t i = 0; i < mh->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)p;
            const struct section_64 *sec = (const struct section_64 *)(seg + 1);
            for (uint32_t j = 0; j < seg->nsects; j++) {
                if (strncmp(sec[j].sectname, wanted, 16) == 0) return &sec[j];
            }
        }
        p += lc->cmdsize;
    }
    return NULL;
}

static int IKImageIndexForBasename(NSString *basename) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *n = _dyld_get_image_name(i);
        if (!n) continue;
        NSString *name = [[NSString stringWithUTF8String:n] lastPathComponent];
        if ([name caseInsensitiveCompare:basename] == NSOrderedSame) return (int)i;
    }
    return -1;
}

// Feather maps every injected dylib before our manager gets a chance to decide
// which tweak is enabled.  C/C++ initializers can be deferred by changing the
// section type, but Objective-C +load methods are driven by __objc_nlclslist
// and would still execute while a tweak is OFF.  The patcher renames that
// section to __dg_nlclslist.  We replay those +load methods only when the user
// enables the corresponding tweak.
static Method IKOwnClassMethod(Class cls, SEL sel) {
    if (!cls || !sel) return NULL;
    Class meta = object_getClass((id)cls);
    if (!meta) return NULL;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(meta, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel) {
            found = methods[i];
            break;
        }
    }
    free(methods);
    return found;
}

static void IKRunDeferredClassLoad(Class cls, NSSet *deferred, NSMutableSet *done) {
    if (!cls) return;
    NSValue *key = [NSValue valueWithPointer:(__bridge const void *)cls];
    if ([done containsObject:key]) return;

    // Match Objective-C runtime ordering: a deferred superclass gets +load first.
    Class superCls = class_getSuperclass(cls);
    if (superCls) {
        NSValue *superKey = [NSValue valueWithPointer:(__bridge const void *)superCls];
        if ([deferred containsObject:superKey]) IKRunDeferredClassLoad(superCls, deferred, done);
    }

    Method loadMethod = IKOwnClassMethod(cls, @selector(load));
    if (loadMethod) {
        IMP imp = method_getImplementation(loadMethod);
        if (imp) {
            NSLog(@"[DualGram] Deferred +load -> %@", NSStringFromClass(cls));
            ((void (*)(id, SEL))imp)((id)cls, @selector(load));
        }
    }
    [done addObject:key];
}

static inline Class IKClassFromRawWord(uintptr_t raw) {
    if (!raw) return Nil;
    // Under ARC, converting an integer address directly to Class * is illegal.
    // Read the section as raw pointer-sized words and bridge each entry to Class.
    return (__bridge Class)((void *)raw);
}

static BOOL IKRunDeferredObjCLoads(const struct mach_header_64 *mh, intptr_t slide) {
    const struct section_64 *sec = IKFindSection(mh, "__dg_nlclslist");
    if (!sec || sec->size == 0) return NO;

    const uintptr_t *classWords = (const uintptr_t *)(uintptr_t)(sec->addr + slide);
    size_t count = (size_t)(sec->size / sizeof(uintptr_t));
    NSMutableSet *deferred = [NSMutableSet setWithCapacity:count];
    NSMutableSet *done = [NSMutableSet setWithCapacity:count];
    for (size_t i = 0; i < count; i++) {
        Class cls = IKClassFromRawWord(classWords[i]);
        if (cls) [deferred addObject:[NSValue valueWithPointer:(__bridge const void *)cls]];
    }

    NSLog(@"[DualGram] Running %zu deferred Objective-C +load classes", count);
    for (size_t i = 0; i < count; i++) {
        Class cls = IKClassFromRawWord(classWords[i]);
        IKRunDeferredClassLoad(cls, deferred, done);
    }
    return YES;
}

static BOOL IKRunModInitPointers(const struct mach_header_64 *mh, intptr_t slide) {
    const struct section_64 *sec = IKFindSection(mh, "__mod_init_func");
    if (!sec || sec->size == 0) return NO;
    // Managed copies have this section changed from S_MOD_INIT_FUNC_POINTERS to S_REGULAR.
    if ((sec->flags & SECTION_TYPE) == S_MOD_INIT_FUNC_POINTERS) {
        NSLog(@"[DualGram] Refusing to manually run an unpatched __mod_init_func section");
        return NO;
    }
    uintptr_t runtime = (uintptr_t)(sec->addr + slide);
    uintptr_t *items = (uintptr_t *)runtime;
    size_t count = (size_t)(sec->size / sizeof(uintptr_t));
    NSLog(@"[DualGram] Running %zu deferred mod_init functions", count);
    for (size_t i = 0; i < count; i++) {
        uintptr_t fn = items[i];
        if (!fn) continue;
        ((void (*)(void))fn)();
    }
    return YES;
}

static BOOL IKRunInitOffsets(const struct mach_header_64 *mh) {
    const struct section_64 *sec = IKFindSection(mh, "__init_offsets");
    if (!sec || sec->size == 0) return NO;
    // Managed copies have this section changed from S_INIT_FUNC_OFFSETS to S_REGULAR.
    if ((sec->flags & SECTION_TYPE) == S_INIT_FUNC_OFFSETS) {
        NSLog(@"[DualGram] Refusing to manually run an unpatched __init_offsets section");
        return NO;
    }
    const uint32_t *items = (const uint32_t *)((uintptr_t)mh + (uintptr_t)sec->offset);
    // sec->offset is a file offset, not a runtime VM address. For loaded images, use addr + slide.
    intptr_t slide = 0;
    uint32_t imageCount = _dyld_image_count();
    for (uint32_t i = 0; i < imageCount; i++) {
        if (_dyld_get_image_header(i) == (const struct mach_header *)mh) {
            slide = _dyld_get_image_vmaddr_slide(i);
            break;
        }
    }
    items = (const uint32_t *)(sec->addr + slide);
    size_t count = (size_t)(sec->size / sizeof(uint32_t));
    NSLog(@"[DualGram] Running %zu deferred init_offsets functions", count);
    for (size_t i = 0; i < count; i++) {
        uint32_t off = items[i];
        if (!off) continue;
        uintptr_t fn = (uintptr_t)mh + (uintptr_t)off;
        ((void (*)(void))fn)();
    }
    return YES;
}

static BOOL IKActivate(NSString *basename) {
    int idx = IKImageIndexForBasename(basename);
    if (idx < 0) {
        NSLog(@"[DualGram] %@ is not mapped. Add the managed dylib to Feather as a separate tweak.", basename);
        return NO;
    }
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header((uint32_t)idx);
    intptr_t slide = _dyld_get_image_vmaddr_slide((uint32_t)idx);
    BOOL didSomething = NO;
    // Objective-C +load runs before C/C++ initializers in the normal dyld path.
    // Reproduce that order for managed dylibs.
    if (IKFindSection(mh, "__dg_nlclslist")) didSomething |= IKRunDeferredObjCLoads(mh, slide);
    if (IKFindSection(mh, "__mod_init_func")) didSomething |= IKRunModInitPointers(mh, slide);
    if (IKFindSection(mh, "__init_offsets")) didSomething |= IKRunInitOffsets(mh);
    NSLog(@"[DualGram] %@ activation %@", basename, didSomething ? @"completed" : @"had no deferred startup work");
    return didSomething;
}

static UIWindow *IKKeyWindow(void) {
    UIApplication *app = UIApplication.sharedApplication;
    UIWindow *fallback = nil;

    // DualGram targets iOS 15+, so use the scene-based window API only.
    // UIApplication.windows is deprecated and Xcode 26 promotes that warning
    // to an error in the Theos build used by GitHub Actions.
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;

        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (scene.activationState != UISceneActivationStateForegroundActive &&
            scene.activationState != UISceneActivationStateForegroundInactive) {
            continue;
        }

        for (UIWindow *window in windowScene.windows) {
            if (window.isKeyWindow) return window;
            if (!fallback && !window.hidden && window.alpha > 0.0) fallback = window;
        }
    }

    // During very early startup there may not be a key window yet. The
    // UIWindowDidBecomeKeyNotification observer installed below will retry.
    return fallback;
}

static UIViewController *IKTopVC(void) {
    UIViewController *vc = IKKeyWindow().rootViewController;
    while (vc) {
        if (vc.presentedViewController) { vc = vc.presentedViewController; continue; }
        if ([vc isKindOfClass:UINavigationController.class]) { vc = ((UINavigationController *)vc).visibleViewController; continue; }
        if ([vc isKindOfClass:UITabBarController.class]) { vc = ((UITabBarController *)vc).selectedViewController; continue; }
        break;
    }
    return vc;
}

@interface IKDualPanel : UIViewController
@property(nonatomic,strong) UISwitch *bee;
@property(nonatomic,strong) UISwitch *ryuk;
@end

@implementation IKDualPanel
- (UIView *)row:(NSString *)name control:(UISwitch *)control {
    UIView *v = [UIView new]; v.translatesAutoresizingMaskIntoConstraints = NO;
    v.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor; v.layer.cornerRadius = 16;
    UILabel *l = [UILabel new]; l.translatesAutoresizingMaskIntoConstraints = NO; l.text = name;
    l.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    control.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:l]; [v addSubview:control];
    [NSLayoutConstraint activateConstraints:@[
        [v.heightAnchor constraintEqualToConstant:68],
        [l.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:18], [l.centerYAnchor constraintEqualToAnchor:v.centerYAnchor],
        [control.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-18], [control.centerYAnchor constraintEqualToAnchor:v.centerYAnchor]
    ]];
    return v;
}
- (void)viewDidLoad {
    [super viewDidLoad]; self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    UILabel *title=[UILabel new]; title.translatesAutoresizingMaskIntoConstraints=NO; title.text=@"DualGram Manager"; title.font=[UIFont systemFontOfSize:28 weight:UIFontWeightBold];
    UILabel *hint=[UILabel new]; hint.translatesAutoresizingMaskIntoConstraints=NO; hint.numberOfLines=0; hint.textColor=UIColor.secondaryLabelColor; hint.font=[UIFont systemFontOfSize:13];
    hint.text = IKSafeMode ? @"Safe Mode: tweaks were skipped because the previous managed startup did not finish." : @"Choose Beegram, RyukGram, both, or neither. OFF/OFF keeps both tweak startup paths dormant. Changes apply after reopening Instagram.";
    self.bee=[UISwitch new]; self.ryuk=[UISwitch new]; NSUserDefaults *d=NSUserDefaults.standardUserDefaults; self.bee.on=[d boolForKey:IKBeeKey]; self.ryuk.on=[d boolForKey:IKRyukKey];
    UIView *r1=[self row:@"Beegram" control:self.bee]; UIView *r2=[self row:@"RyukGram" control:self.ryuk];
    UIButton *save=[UIButton buttonWithType:UIButtonTypeSystem]; save.translatesAutoresizingMaskIntoConstraints=NO; [save setTitle:@"Save & Close Instagram" forState:UIControlStateNormal]; save.titleLabel.font=[UIFont systemFontOfSize:17 weight:UIFontWeightSemibold]; save.backgroundColor=UIColor.labelColor; [save setTitleColor:UIColor.systemBackgroundColor forState:UIControlStateNormal]; save.layer.cornerRadius=15; [save addTarget:self action:@selector(saveNow) forControlEvents:UIControlEventTouchUpInside];
    UIButton *close=[UIButton buttonWithType:UIButtonTypeSystem]; close.translatesAutoresizingMaskIntoConstraints=NO; [close setTitle:@"Close Panel" forState:UIControlStateNormal]; [close addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];
    for(UIView *v in @[title,hint,r1,r2,save,close]) [self.view addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:30],[title.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:22],[title.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-22],
        [hint.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:8],[hint.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],[hint.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [r1.topAnchor constraintEqualToAnchor:hint.bottomAnchor constant:25],[r1.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],[r1.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [r2.topAnchor constraintEqualToAnchor:r1.bottomAnchor constant:12],[r2.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],[r2.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],
        [save.topAnchor constraintEqualToAnchor:r2.bottomAnchor constant:26],[save.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],[save.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],[save.heightAnchor constraintEqualToConstant:54],
        [close.topAnchor constraintEqualToAnchor:save.bottomAnchor constant:12],[close.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor]
    ]];
}
- (void)saveNow { NSUserDefaults *d=NSUserDefaults.standardUserDefaults; [d setBool:self.bee.isOn forKey:IKBeeKey]; [d setBool:self.ryuk.isOn forKey:IKRyukKey]; [d synchronize]; exit(0); }
- (void)closePanel { [self dismissViewControllerAnimated:YES completion:nil]; }
@end

@interface IKGestureTarget : NSObject
+ (instancetype)shared;
- (void)gesture:(UILongPressGestureRecognizer *)g;
@end
@implementation IKGestureTarget
+ (instancetype)shared { static IKGestureTarget *o; static dispatch_once_t once; dispatch_once(&once, ^{o=[IKGestureTarget new];}); return o; }
- (void)gesture:(UILongPressGestureRecognizer *)g { if(g.state!=UIGestureRecognizerStateBegan) return; UIViewController *top=IKTopVC(); if(!top || [top isKindOfClass:IKDualPanel.class]) return; IKDualPanel *p=[IKDualPanel new]; p.modalPresentationStyle=UIModalPresentationPageSheet; [top presentViewController:p animated:YES completion:nil]; }
@end

static void IKInstallGesture(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w=IKKeyWindow(); if(!w) return;
        static char kGestureKey;
        if (objc_getAssociatedObject(w, &kGestureKey)) return;
        UILongPressGestureRecognizer *g=[[UILongPressGestureRecognizer alloc] initWithTarget:[IKGestureTarget shared] action:@selector(gesture:)];
        g.numberOfTouchesRequired=3; g.minimumPressDuration=0.05; g.cancelsTouchesInView=NO;
        [w addGestureRecognizer:g]; objc_setAssociatedObject(w,&kGestureKey,g,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    });
}

static void IKClearPendingLater(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSUserDefaults *d=NSUserDefaults.standardUserDefaults; [d setBool:NO forKey:IKPendingKey]; [d synchronize];
    });
}

__attribute__((constructor)) static void IKDualGramStart(void) {
    @autoreleasepool {
        NSUserDefaults *d=NSUserDefaults.standardUserDefaults;
        IKSafeMode=[d boolForKey:IKPendingKey];
        BOOL bee=[d boolForKey:IKBeeKey], ryuk=[d boolForKey:IKRyukKey];
        if (!IKSafeMode && (bee || ryuk)) {
            [d setBool:YES forKey:IKPendingKey]; [d synchronize];
            if (bee) IKActivate(@"Beegram.dylib");
            if (ryuk) IKActivate(@"RyukGram.dylib");
            IKClearPendingLater();
        } else if (!bee && !ryuk) {
            [d setBool:NO forKey:IKPendingKey]; [d synchronize];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeKeyNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *n){ IKInstallGesture(); }];
            IKInstallGesture();
        });
    }
}
