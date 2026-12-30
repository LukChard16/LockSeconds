// LockSeconds 1.0.0
//
// 锁屏时钟显示秒。目标环境：iPhone 14 Pro / iOS 16.4.1 / roothide arm64e。
//
// 本版是 LSTimeSeconds 0.0.5（作者 b4db1r3 & SINI，MIT；上游 bb91z/LSTimeSeconds）
// iOS 16 分支的逐行移植。目的只有一个：与实测满意的 0.0.5 外观完全一致。
//
// 上游 iOS 16 的真实做法（已从源码逐行核对，不是推测）：
//   1) 每秒把 CSProminentTimeView 的 _timeFormatter.dateFormat 改成带秒格式
//   2) 调无参 _updateTimeString，让系统自己重排（不覆盖文字、不换字体、不设颜色）
//   3) 在 CSProminentTimeView.layoutSubviews 里，把 _UIAnimatingLabel 的宽度设为
//      (文本实测宽 + 3) / 1.2，并水平居中
//   4) 全程不碰 label.font / textColor / attributedText
//
// 因此本版删除了 0.1.2 / 0.1.3 引入的所有自创渲染：
//   - 不再换字体（monospacedDigitSystemFont、SFUI 都已移除）
//   - 不再用 kern 补格宽，不再创建镜像 label
//   - 不再写 setOverrideString:，不再直接写 label.text
//   - 不再 hook setDate:
// 保留的只有工程外壳：手动 hook（不依赖 substrate）、NSTimer 驱动。
//
// 1.0.0 正式版：移除全部日志写入（不再创建/追加任何 .log 文件）。
//
// 与上游的差异：
//   - 0.1.5 起驱动回到 NSTimer(1.0s)，与上游一致。0.1.4 的 CADisplayLink(1Hz)
//     绑定屏幕刷新，锁屏下 ProMotion 在 1/10/60Hz 间切换，回调间隔不是恒定的
//     1s；再叠加 0.9s 门槛，就会出现“停一秒 / 连跳两秒”的观感
//   - 每秒把父类 _date 推进到当前时间，保证系统重排时拿到的是“现在”
//   - 布局前判断 frame 是否真的变了，避免无意义的重复布局
//   - 只刷新可见视图；首帧由 viewDidAppear / didMoveToWindow 立即补一次

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>

static NSHashTable *gLSTimeViews = nil;   // CSProminentTimeView
static NSTimer *gLSTimer = nil;           // 固定 1.0s 驱动（与上游同款）
static id gLSProxy = nil;
static BOOL gLSHooksInstalled = NO;

#pragma mark - 取值工具

static id LSCall0(id obj, NSString *selName) {
    if (!obj) return nil;
    SEL s = NSSelectorFromString(selName);
    if (![obj respondsToSelector:s]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(obj, s);
}

static id LSGetIvar(id obj, const char *name) {
    if (!obj) return nil;
    Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
    if (!iv) return nil;
    const char *type = ivar_getTypeEncoding(iv);
    if (!type || type[0] != '@') return nil;
    return object_getIvar(obj, iv);
}

// 沿继承链找 ivar（_date 在父类 CSProminentTextElementView 上）
static Ivar LSFindIvarInChain(Class cls, const char *name) {
    for (Class c = cls; c && c != [NSObject class]; c = class_getSuperclass(c)) {
        Ivar iv = class_getInstanceVariable(c, name);
        if (iv) return iv;
    }
    return NULL;
}

static id LSFindIvarByHint(id obj, const char *hint, Class wantClass) {
    if (!obj) return nil;
    for (Class cls = object_getClass(obj); cls && cls != [NSObject class]; cls = class_getSuperclass(cls)) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        id found = nil;
        for (unsigned int i = 0; i < count; i++) {
            const char *nm = ivar_getName(ivars[i]);
            if (!nm || !strstr(nm, hint)) continue;
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            id val = object_getIvar(obj, ivars[i]);
            if (wantClass && ![val isKindOfClass:wantClass]) continue;
            if (val) { found = val; break; }
        }
        if (ivars) free(ivars);
        if (found) return found;
    }
    return nil;
}

static NSDateFormatter *LSFindFormatter(id v) {
    if (!v) return nil;

    id f = LSCall0(v, @"timeFormatter");
    if ([f isKindOfClass:[NSDateFormatter class]]) return f;

    f = LSGetIvar(v, "_timeFormatter");
    if ([f isKindOfClass:[NSDateFormatter class]]) return f;

    f = LSFindIvarByHint(v, "ormatter", [NSDateFormatter class]);
    if ([f isKindOfClass:[NSDateFormatter class]]) return f;
    return nil;
}

// 上游只认直接子视图里的 _UIAnimatingLabel
static UILabel *LSAnimatingLabel(UIView *v) {
    if (!v) return nil;
    Class anim = NSClassFromString(@"_UIAnimatingLabel");
    for (UIView *sub in v.subviews) {
        if (anim && [sub isKindOfClass:anim]) return (UILabel *)sub;
    }
    return nil;
}

#pragma mark - 时间格式（跟随系统 12/24 小时制）

static NSString *LSCurrentFormat(void) {
    static NSString *cached = nil;
    static NSTimeInterval cachedAt = 0;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (cached && (now - cachedAt) < 60.0) return cached;

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    [df setLocale:[NSLocale currentLocale]];
    [df setDateStyle:NSDateFormatterNoStyle];
    [df setTimeStyle:NSDateFormatterShortStyle];
    NSString *sys = df.dateFormat ?: @"";

    if ([sys containsString:@"H"] || [sys containsString:@"k"]) {
        cached = @"HH:mm:ss";
    } else {
        cached = @"h:mm:ss";   // 上游同样不显示 AM/PM，避免文本过宽
    }
    cachedAt = now;
    return cached;
}

// 海报编辑/相册切换界面不干预，否则会把编辑器的预览时钟搞乱
static BOOL LSIsEditingPoster(UIView *view) {
    UIView *cur = view;
    while (cur) {
        SEL sel = NSSelectorFromString(@"usesEditingLayout");
        if ([cur respondsToSelector:sel]) {
            BOOL (*fn)(id, SEL) = (void *)objc_msgSend;
            if (fn(cur, sel)) return YES;
        }
        NSString *cls = NSStringFromClass([cur class]);
        if ([cls containsString:@"Editing"] || [cls containsString:@"Switcher"] || [cls containsString:@"Gallery"]) {
            return YES;
        }
        cur = cur.superview;
    }
    return NO;
}

#pragma mark - 写入（照抄上游：只设 formatter + 调系统刷新）

static void LSApplyTime(UIView *tv) {
    if (!tv || LSIsEditingPoster(tv)) return;

    @try {
        NSDateFormatter *tf = LSFindFormatter(tv);
        if (!tf) return;

        NSString *fmt = LSCurrentFormat();
        if (fmt && ![fmt isEqualToString:(tf.dateFormat ?: @"")]) {
            tf.dateFormat = fmt;
        }

        // 上游没写这一步，但 16.4.1 的 _updateTimeString 取的是内部 _date；
        // 不推进它，秒数会停在系统上次整分推进的时刻。
        Ivar di = LSFindIvarInChain(object_getClass(tv), "_date");
        if (di) {
            const char *t = ivar_getTypeEncoding(di);
            if (t && t[0] == '@') object_setIvar(tv, di, [NSDate date]);
        }

        SEL sel = NSSelectorFromString(@"_updateTimeString");
        if ([tv respondsToSelector:sel]) {
            ((void (*)(id, SEL))objc_msgSend)(tv, sel);
        }
    } @catch (NSException *e) {
        (void)e;
    }
}

#pragma mark - 布局（照抄上游 expectedLabelWidth: 与 layoutSubviews）

// 上游在 CSProminentTimeView 上 %new 了同签名方法；系统可能用它算宽
static float LSLabelWidth(id self, SEL _cmd, UILabel *label) {
    if (!label) return 0.0f;
    [label setNumberOfLines:1];
    UIFont *font = label.font;
    if (!font) return 0.0f;
    CGSize sz = [((label.text ?: @"") ) sizeWithAttributes:@{NSFontAttributeName: font}];
    return (float)(sz.width + 3.0);
}

static BOOL gLSInLayout = NO;

static void LSLayoutTimeView(UIView *v) {
    if (!v) return;

    UILabel *label = LSAnimatingLabel(v);
    if (!label) return;

    float natural = LSLabelWidth(v, @selector(expectedLabelWidth:), label);
    if (natural <= 0.0f) return;

    float newWidth = natural / 1.2f;
    float newX = (float)((v.bounds.size.width - newWidth) / 2.0);

    CGRect f = label.frame;
    if (fabs((double)(f.size.width - newWidth)) < 0.25 &&
        fabs((double)(f.origin.x - newX)) < 0.25) {
        return;
    }

    label.frame = CGRectMake(newX, f.origin.y, newWidth, f.size.height);
}

#pragma mark - 注册与驱动

static void LSStartTimerIfNeeded(void);
static void LSStopTimer(void);

static void LSRegisterTimeView(UIView *v) {
    if (!v) return;
    if (!gLSTimeViews) gLSTimeViews = [NSHashTable weakObjectsHashTable];
    if (![gLSTimeViews containsObject:v]) {
        [gLSTimeViews addObject:v];
    }
    LSStartTimerIfNeeded();
}

static void LSUnregisterTimeView(UIView *v) {
    if (!v || !gLSTimeViews) return;
    [gLSTimeViews removeObject:v];
    if ([gLSTimeViews count] == 0) LSStopTimer();
}

// 只更新真正在屏幕上的视图；解锁后锁屏视图可能仍在层级里但不可见
static BOOL LSViewVisible(UIView *v) {
    if (!v || !v.window || v.hidden || v.alpha < 0.01) return NO;
    CGRect r = [v convertRect:v.bounds toView:v.window];
    return CGRectIntersectsRect(r, v.window.bounds);
}

static int LSUpdateAll(void) {
    int visible = 0;
    for (UIView *tv in [gLSTimeViews allObjects]) {
        if (!LSViewVisible(tv)) continue;
        LSApplyTime(tv);
        visible++;
    }
    return visible;
}

static void LSTick(void) {
    LSUpdateAll();
}

// NSTimer 走 target/selector，需要一个常驻对象
@interface LSTimerProxy : NSObject
@end

@implementation LSTimerProxy
- (void)fire:(NSTimer *)timer {
    LSTick();
}
@end

static void LSStartTimerIfNeeded(void) {
    if (gLSTimer) return;
    if ([gLSTimeViews count] == 0) return;

    if (!gLSProxy) gLSProxy = [[LSTimerProxy alloc] init];
    gLSTimer = [NSTimer timerWithTimeInterval:1.0
                                       target:gLSProxy
                                     selector:@selector(fire:)
                                     userInfo:nil
                                      repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:gLSTimer forMode:NSRunLoopCommonModes];

    // 立即触发一次：首帧锁屏不空等 1 秒；触发后重复计时器自动排到 +1.0s
    [gLSTimer setFireDate:[NSDate date]];
}

static void LSStopTimer(void) {
    if (gLSTimer) {
        [gLSTimer invalidate];
        gLSTimer = nil;
    }
}

#pragma mark - hook 函数

static IMP ls_origVCWillAppear = NULL;
static IMP ls_origVCDidAppear = NULL;
static IMP ls_origDidMove = NULL;
static IMP ls_origWillMove = NULL;
static IMP ls_origLayout = NULL;

static void ls_vcWillAppear(id self, SEL _cmd, BOOL animated) {
    if (ls_origVCWillAppear) ((void (*)(id, SEL, BOOL))ls_origVCWillAppear)(self, _cmd, animated);
    @try {
        UIView *v = ((UIViewController *)self).view;
        id tv = LSGetIvar(v, "_timeView");
        if ([tv isKindOfClass:[UIView class]]) {
            LSRegisterTimeView(tv);
            LSApplyTime(tv);
        }
        LSStartTimerIfNeeded();
    } @catch (NSException *e) { (void)e; }
}

static void ls_vcDidAppear(id self, SEL _cmd, BOOL animated) {
    if (ls_origVCDidAppear) ((void (*)(id, SEL, BOOL))ls_origVCDidAppear)(self, _cmd, animated);
    @try {
        UIView *v = ((UIViewController *)self).view;
        id tv = LSGetIvar(v, "_timeView");
        if ([tv isKindOfClass:[UIView class]]) {
            LSRegisterTimeView(tv);
            LSApplyTime(tv);
        }
        LSStartTimerIfNeeded();
    } @catch (NSException *e) { (void)e; }
}

static void ls_didMoveToWindow(id self, SEL _cmd) {
    if (ls_origDidMove) ((void (*)(id, SEL))ls_origDidMove)(self, _cmd);
    @try {
        UIView *v = (UIView *)self;
        if (v.window) {
            if (!LSIsEditingPoster(v)) {
                LSRegisterTimeView(v);
                LSApplyTime(v);
            }
        } else {
            LSUnregisterTimeView(v);
        }
    } @catch (NSException *e) { (void)e; }
}

static void ls_willMoveToWindow(id self, SEL _cmd, id newWindow) {
    if (ls_origWillMove) ((void (*)(id, SEL, id))ls_origWillMove)(self, _cmd, newWindow);
    @try {
        if (newWindow == nil) LSUnregisterTimeView((UIView *)self);
    } @catch (NSException *e) { (void)e; }
}

static void ls_layoutSubviews(id self, SEL _cmd) {
    if (ls_origLayout) ((void (*)(id, SEL))ls_origLayout)(self, _cmd);

    // 改 label.frame 可能反向触发布局；加哨兵，递归回来直接返回
    if (gLSInLayout) return;
    gLSInLayout = YES;
    @try { LSLayoutTimeView((UIView *)self); }
    @catch (NSException *e) { (void)e; }
    @finally { gLSInLayout = NO; }
}

#pragma mark - 安装

// 只替换「该类的自有方法」：继承来的方法会在子类新增覆盖，绝不改父类
static IMP LSHookExisting(Class cls, SEL sel, IMP newImp) {
    if (!cls || !sel) return NULL;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NULL;

    Class super = class_getSuperclass(cls);
    Method ms = super ? class_getInstanceMethod(super, sel) : NULL;
    if (ms && method_getImplementation(ms) == method_getImplementation(m)) {
        IMP superImp = method_getImplementation(ms);
        const char *types = method_getTypeEncoding(ms);
        if (class_addMethod(cls, sel, newImp, types)) return superImp;
        return NULL;
    }
    return method_setImplementation(m, newImp);
}

static void LSScanViewTree(UIView *v, NSMutableArray *out) {
    if (!v) return;
    if ([NSStringFromClass([v class]) containsString:@"CSProminentTimeView"]) {
        [out addObject:v];
    }
    for (UIView *sub in v.subviews) LSScanViewTree(sub, out);
}

static void LSScanExistingViews(void) {
    @try {
        NSMutableArray *found = [NSMutableArray array];
        for (UIWindow *w in [UIApplication sharedApplication].windows) {
            LSScanViewTree(w, found);
        }
        for (UIView *v in found) {
            LSRegisterTimeView(v);
            LSApplyTime(v);
        }
    } @catch (NSException *e) {
        (void)e;
    }
}

static void LSInstallHooks(void) {
    if (gLSHooksInstalled) return;

    Class tv = objc_getClass("CSProminentTimeView");
    Class vc = objc_getClass("CSProminentDisplayViewController");
    if (!tv || !vc) return;   // CoverSheetKit 还没加载，等下一轮

    gLSHooksInstalled = YES;

    ls_origVCWillAppear = LSHookExisting(vc, @selector(viewWillAppear:), (IMP)ls_vcWillAppear);
    ls_origVCDidAppear  = LSHookExisting(vc, @selector(viewDidAppear:), (IMP)ls_vcDidAppear);

    ls_origDidMove  = LSHookExisting(tv, @selector(didMoveToWindow), (IMP)ls_didMoveToWindow);
    ls_origWillMove = LSHookExisting(tv, @selector(willMoveToWindow:), (IMP)ls_willMoveToWindow);
    ls_origLayout   = LSHookExisting(tv, @selector(layoutSubviews), (IMP)ls_layoutSubviews);

    // 上游在 iOS 16 分支 %new 了 expectedLabelWidth:，系统可能用它算时钟宽度
    if (!class_getInstanceMethod(tv, @selector(expectedLabelWidth:))) {
        class_addMethod(tv, @selector(expectedLabelWidth:), (IMP)LSLabelWidth, "f@:@");
    }

    // 等 1 秒让首帧布局完成，再补登记一次已存在的实例
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        LSScanExistingViews();
    });
}

static void LSInstallRetry(int attempt) {
    LSInstallHooks();
    if (!gLSHooksInstalled && attempt < 20) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            LSInstallRetry(attempt + 1);
        });
    }
}

#pragma mark - 入口

__attribute__((constructor))
static void LockSecondsInit(void) {
    @autoreleasepool {
        // 延迟到启动稳定后再装，避免在 dyld 阶段触发类初始化
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            LSInstallRetry(0);
        });
    }
}
