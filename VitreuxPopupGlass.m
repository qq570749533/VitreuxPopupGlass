// VitreuxPopupGlass 最终版 — 电源主弹窗/确认框液态玻璃 + 动作行/按钮胶囊。
//
// 止崩基线（两次野指针崩溃实证）：
//   · 不递归扫整棵私有 Material 子树；行/按钮基于真机已知层级，取 StackView 有限两层；
//   · 窗口闸只认 rootVC=CSQuickWindowRootVC；确认框走单例 ivar 直取，不遍历视图树；
//   · 附着/插视图包 @try，附着前 IsLiveView 校验，每个目标只挂一次；
//   · 钩子回调内一律 dispatch_async 主队列下一轮 runloop，不重入布局引擎。
// 隔离闸：不碰手电/相机/电池条。纯 ObjC runtime，不链 Substrate；thin arm64e。

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <CoreFoundation/CoreFoundation.h>

#pragma mark - 外观参数（对齐电池胶囊定稿基线）

static const CGFloat kBlurRadius      = 5.0f;
static const CGFloat kTintAlpha       = 0.12f;
static const CGFloat kCardRadius      = 24.0f;
static const CGFloat kConfirmRadius   = 16.0f;
static const CGFloat kSpecularMin     = 0.22f;
static const CGFloat kSpecularBoost   = 0.40f;
static const CGFloat kBorderWidth     = 0.75f;

static const CGFloat kRowRadius       = 14.0f;
static const CGFloat kConfirmBtnRadius = 20.0f;
static const CGFloat kRowTintAlpha    = 0.12f;
static const CGFloat kRowBorderAlpha  = 0.16f;

static const NSTimeInterval kRescanDelay    = 0.35; // 进场动画定型后一次性补扫（秒）
static const NSTimeInterval kFallbackPeriod = 0.8;   // 兜底扫描周期（秒）

static const char kGlassTagKey;
static const char kCapsuleTagKey;

#pragma mark - 安全小工具

static BOOL SafeIsKind(UIView *v, Class c) {
    if (!v) return NO;
    @try { return [v isKindOfClass:c]; } @catch (id e) { return NO; }
}

static BOOL IsPlainContainer(UIView *v) {
    if (!v) return NO;
    if ([v class] == [UIView class]) return YES; // 纯容器快路，免 5 次 isKindOfClass
    if (SafeIsKind(v, [UIVisualEffectView class])) return NO;
    if (SafeIsKind(v, [UIStackView class])) return NO;
    if (SafeIsKind(v, [UIControl class])) return NO;
    if (SafeIsKind(v, [UILabel class])) return NO;
    if (SafeIsKind(v, [UIImageView class])) return NO;
    return YES;
}

static BOOL IsPopupRoot(UIViewController *rvc) {
    if (!rvc) return NO;
    @try {
        static Class rootCls = Nil; // 缓存类指针比对，免每次 NSStringFromClass 分配；未加载时下次重试
        if (!rootCls) rootCls = NSClassFromString(@"CSQuickWindowRootVC");
        if (!rootCls) return NO;
        Class c = [rvc class];
        while (c) {
            if (c == rootCls) return YES;
            c = class_getSuperclass(c);
        }
    } @catch (id e) {}
    return NO;
}

static NSArray<UIWindow *> *AllWindows(void) {
    NSMutableArray *a = [NSMutableArray array];
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        for (id scene in app.connectedScenes) {
            if ([scene respondsToSelector:@selector(windows)]) {
                for (UIWindow *w in [scene performSelector:@selector(windows)]) {
                    if (w) [a addObject:w];
                }
            }
        }
        [a addObjectsFromArray:app.windows];
        if ([app respondsToSelector:@selector(_windows)]) {
            NSArray *priv = [app performSelector:@selector(_windows)];
            for (id w in priv) { if (w) [a addObject:w]; }
        }
    } @catch (id e) {}
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:a.count];
    for (id w in a) { // 窗口数个位数，线性去重免 NSValue/NSSet 分配
        if (![out containsObject:w]) [out addObject:w];
    }
    return out;
}

// 本体单例包装对象：CSQuickWindow.sharedWindow（类方法）。不遍历视图树。
static id QuickHolder(void) {
    @try {
        static Class cw = Nil; // 每 0.8 秒兜底扫描都走这里，缓存类查找结果
        if (!cw) cw = NSClassFromString(@"CSQuickWindow");
        if (!cw) return nil;
        if ([cw respondsToSelector:@selector(sharedWindow)])
            return [cw performSelector:@selector(sharedWindow)];
    } @catch (id e) {}
    return nil;
}

static id HolderIvar(id holder, const char *name) {
    @try {
        if (!holder) return nil;
        static Class cachedCls = Nil; // 单调用点固定 ivar，缓存查找结果
        static Ivar cachedIv = NULL;
        Class cls = [holder class];
        if (cls != cachedCls) {
            cachedIv = class_getInstanceVariable(cls, name);
            cachedCls = cls;
        }
        if (!cachedIv) return nil;
        return object_getIvar(holder, cachedIv);
    } @catch (id e) {}
    return nil;
}

#pragma mark - 几何定位

static UIStackView *FindStackView(UIView *card);

// 主弹窗大卡（真机 5 按钮 370×483）。按钮可增减，卡高随行数变化：
// 每增减一个按钮约 ±70pt：1 按钮 ≈203，4 按钮 ≈413，8 按钮 ≈693。
// 0.0.22 的 240~620 只覆盖 2~6 个按钮，1 个和 8 个都认不出、整卡无玻璃。
// 故高度放宽到 140~860 覆盖 1~10 个按钮（仍小于整屏高），并要求卡内确有
// 动作行 StackView 防误认其它容器；扫描本身只在电源弹窗窗口内进行。
static BOOL IsCardGeometry(UIView *v) {
    if (!IsPlainContainer(v)) return NO;
    @try {
        CGFloat w = v.bounds.size.width, h = v.bounds.size.height;
        if (!(w >= 340.0f && w <= 400.0f && h >= 140.0f && h <= 860.0f)) return NO;
        UIStackView *sv = FindStackView(v);
        if (!sv) return NO;
        for (UIView *row in sv.subviews) {
            if (!row || row.hidden) continue;
            CGRect b = row.bounds;
            if (b.size.height >= 34.0f && b.size.height <= 60.0f &&
                b.size.width >= w * 0.6f) return YES;
        }
        return NO;
    } @catch (id e) { return NO; }
}

static UIView *FindCard(UIView *v, int depth) {
    if (!v || depth > 6) return nil;
    @try {
        if (IsCardGeometry(v)) return v;
        for (UIView *s in v.subviews) {
            UIView *r = FindCard(s, depth + 1);
            if (r) return r;
        }
    } @catch (id e) {}
    return nil;
}

#pragma mark - 玻璃视图（CABackdropLayer + 高光描边）

@interface LGPopupGlassView : UIView {
    CAGradientLayer *_specular;
    CALayer         *_specularMask;
    CAGradientLayer *_specularBoost;
    CALayer         *_boostMask;
}
@end

@implementation LGPopupGlassView

+ (Class)layerClass {
    static Class backdropCls = Nil;
    if (!backdropCls) backdropCls = NSClassFromString(@"CABackdropLayer") ?: [CALayer class];
    return backdropCls;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;
    @try {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor clearColor];
        self.opaque = NO;
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                UIViewAutoresizingFlexibleHeight;

        CALayer *layer = self.layer;
        [layer setValue:@NO  forKey:@"layerUsesCoreImageFilters"];
        [layer setValue:@YES forKey:@"windowServerAware"];
        [layer setValue:[NSString stringWithFormat:@"dylv.popupglass.p%d.g%u",
                         (int)getpid(), (unsigned)arc4random()] forKey:@"groupName"];
        [layer setValue:@"dylv.liqlite.popupglass" forKey:@"groupNamespace"];
        [layer setValue:@YES forKey:@"ignoresScreenClip"];
        [layer setValue:@1.0 forKey:@"scale"];

        [self attachGaussian];
        [self setupSpecular];
    } @catch (NSException *e) {}
    return self;
}

- (void)attachGaussian {
    @try {
        static Class filterCls = Nil;
        if (!filterCls) filterCls = NSClassFromString(@"CAFilter");
        if (!filterCls) return;
        id blur = nil;
        if ([filterCls respondsToSelector:@selector(filterWithType:)])
            blur = [filterCls performSelector:@selector(filterWithType:) withObject:@"gaussianBlur"];
        if (!blur && [filterCls respondsToSelector:@selector(filterWithName:)])
            blur = [filterCls performSelector:@selector(filterWithName:) withObject:@"gaussianBlur"];
        if (!blur) return;
        [blur setValue:@(kBlurRadius) forKey:@"inputRadius"];
        [blur setValue:@YES forKey:@"inputNormalizeEdges"];
        self.layer.filters = @[blur];
    } @catch (NSException *e) {}
}

- (CAGradientLayer *)makeSpecularWithAlpha:(CGFloat)alpha overlay:(BOOL)overlay {
    CAGradientLayer *g = [CAGradientLayer layer];
    g.colors = @[(id)[UIColor colorWithWhite:1.0 alpha:alpha].CGColor,
                 (id)[UIColor clearColor].CGColor,
                 (id)[UIColor colorWithWhite:1.0 alpha:alpha].CGColor];
    g.locations = @[@0.0, @0.5, @1.0];
    g.startPoint = CGPointMake(0.8535, 0.1465);
    g.endPoint   = CGPointMake(0.1465, 0.8535);
    if (overlay) g.compositingFilter = @"overlayBlendMode";
    return g;
}

- (void)setupSpecular {
    @try {
        _specular = [self makeSpecularWithAlpha:kSpecularMin overlay:NO];
        _specularMask = [CALayer layer];
        _specularMask.backgroundColor = [UIColor clearColor].CGColor;
        _specularMask.borderColor = [UIColor blackColor].CGColor;
        _specular.mask = _specularMask;
        [self.layer addSublayer:_specular];

        _specularBoost = [self makeSpecularWithAlpha:kSpecularBoost overlay:YES];
        _boostMask = [CALayer layer];
        _boostMask.backgroundColor = [UIColor clearColor].CGColor;
        _boostMask.borderColor = [UIColor blackColor].CGColor;
        _specularBoost.mask = _boostMask;
        [self.layer addSublayer:_specularBoost];
    } @catch (NSException *e) {}
}

- (void)layoutSubviews {
    [super layoutSubviews];
    @try {
        CGRect b = self.bounds;
        CGFloat radius = self.layer.cornerRadius;
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _specular.frame = b; // 直接赋值，免每次布局建两个数组
        _specularBoost.frame = b;
        _specularMask.frame = b;
        _specularMask.cornerRadius = radius;
        _specularMask.borderWidth = kBorderWidth;
        _boostMask.frame = b;
        _boostMask.cornerRadius = radius;
        _boostMask.borderWidth = kBorderWidth;
        [CATransaction commit];
    } @catch (id e) {}
}

@end

#pragma mark - 附着

static BOOL IsLiveView(UIView *v) {
    if (!v) return NO;
    @try {
        if (v.hidden) return NO;
        if (!v.window && !v.superview) return NO;
        CGRect f = v.bounds;
        if (f.size.width < 100.0f || f.size.height < 40.0f) return NO;
        return YES;
    } @catch (id e) { return NO; }
}

// 玻璃层存在性自愈：只查直接子层，不递归；层被本体移除后允许下次重挂。
static BOOL HasGlassLayer(UIView *v) {
    @try {
        for (UIView *s in v.subviews) {
            if ([s class] == [LGPopupGlassView class]) return YES;
        }
    } @catch (id e) {}
    return NO;
}

static BOOL AttachGlassTo(UIView *target, CGFloat radius) {
    if (!target) return NO;
    @try {
        if (HasGlassLayer(target)) return NO;
        if (!IsLiveView(target)) return NO;

        objc_setAssociatedObject(target, &kGlassTagKey,
                                 (__bridge id)kCFBooleanTrue, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        UIView *tint = [[UIView alloc] initWithFrame:target.bounds];
        tint.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                UIViewAutoresizingFlexibleHeight;
        static UIColor *tintColor = nil;
        if (!tintColor) tintColor = [[UIColor colorWithWhite:1.0 alpha:kTintAlpha] retain];
        tint.backgroundColor = tintColor;
        tint.layer.cornerRadius = radius;
        tint.clipsToBounds = YES;

        LGPopupGlassView *glass = [[LGPopupGlassView alloc] initWithFrame:target.bounds];
        glass.layer.cornerRadius = radius;
        glass.layer.masksToBounds = YES;

        [target insertSubview:tint  atIndex:0];
        [target insertSubview:glass atIndex:0];
        [tint release];
        [glass release];
        return YES;
    } @catch (id e) {}
    return NO;
}

// 通用胶囊：半透明圆角背景垫最底层。主弹窗动作行与确认框按钮共用，参数化内缩/圆角/门槛。
static void AttachCapsule(UIView *row, CGFloat insetX, CGFloat insetY,
                           CGFloat radius, CGFloat minW, CGFloat minH) {
    if (!row) return;
    @try {
        if (objc_getAssociatedObject(row, &kCapsuleTagKey)) return;
        CGRect b = row.bounds;
        if (b.size.width < minW || b.size.height < minH) return;

        objc_setAssociatedObject(row, &kCapsuleTagKey,
                                 (__bridge id)kCFBooleanTrue, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        CGRect cf = CGRectMake(insetX, insetY,
                               b.size.width - 2.0f * insetX,
                               b.size.height - 2.0f * insetY);
        UIView *cap = [[UIView alloc] initWithFrame:cf];
        cap.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                               UIViewAutoresizingFlexibleHeight;
        static UIColor *rowColor = nil, *rowBorderColor = nil;
        if (!rowColor) {
            rowColor = [[UIColor colorWithWhite:1.0 alpha:kRowTintAlpha] retain];
            rowBorderColor = [[UIColor colorWithWhite:1.0 alpha:kRowBorderAlpha] retain];
        }
        cap.backgroundColor = rowColor;
        cap.layer.cornerRadius = radius;
        cap.layer.borderWidth = kBorderWidth;
        cap.layer.borderColor = rowBorderColor.CGColor;
        cap.clipsToBounds = YES;
        cap.userInteractionEnabled = NO;

        [row insertSubview:cap atIndex:0];
        [cap release];
    } @catch (id e) {}
}

// 在主卡/确认框内找唯一 UIStackView（真机层级：容器 → VVE + StackView）。
static UIStackView *FindStackView(UIView *card) {
    @try {
        for (UIView *s in card.subviews) {
            if (SafeIsKind(s, [UIStackView class])) return (UIStackView *)s;
        }
        for (UIView *s in card.subviews) {
            for (UIView *ss in s.subviews) {
                if (SafeIsKind(ss, [UIStackView class])) return (UIStackView *)ss;
            }
        }
    } @catch (id e) {}
    return nil;
}

// 主弹窗动作行：只取 StackView 直接子层，按几何判定，不递归扫子树。
static void AttachRowCapsules(UIView *card) {
    @try {
        UIStackView *sv = FindStackView(card);
        if (!sv) return;
        CGFloat cw = card.bounds.size.width;
        for (UIView *v in sv.subviews) {
            @try {
                if (!v || v.hidden) continue;
                CGRect b = v.bounds;
                if (b.size.height >= 34.0f && b.size.height <= 60.0f &&
                    b.size.width >= cw * 0.6f) {
                    AttachCapsule(v, 0.0f, 0.0f, kRowRadius, 120.0f, 30.0f);
                }
            } @catch (id e) {}
        }
    } @catch (id e) {}
}

#pragma mark - 确认框

// 确认框按钮胶囊：主 StackView → 按钮行 StackView → 内部按钮，下钻两层。
static void AttachConfirmButtons(UIView *confirm) {
    @try {
        UIStackView *sv = FindStackView(confirm);
        if (!sv) return;
        for (UIView *s in sv.subviews) {
            @try {
                // 标题区是普通 UIView，跳过；只下钻按钮行 StackView。
                if (!SafeIsKind(s, [UIStackView class])) continue;
                UIStackView *row = (UIStackView *)s;
                for (UIView *b in row.subviews) {
                    @try {
                        if (SafeIsKind(b, [UIStackView class]) || SafeIsKind(b, [UILabel class]) ||
                            SafeIsKind(b, [UIImageView class]) || SafeIsKind(b, [UIVisualEffectView class]))
                            continue;
                        AttachCapsule(b, 10.0f, 0.0f, kConfirmBtnRadius, 80.0f, 28.0f);
                    } @catch (id e) {}
                }
            } @catch (id e) {}
        }
    } @catch (id e) {}
}

// 确认框：直接从本体单例读 _confirmPopupView，不遍历视图树。
static BOOL AttachConfirmViaHolder(void) {
    @try {
        id holder = QuickHolder();
        if (!holder) return NO;
        id cv = HolderIvar(holder, "_confirmPopupView");
        if (!cv || ![cv isKindOfClass:[UIView class]]) return NO;
        UIView *confirm = (UIView *)cv;
        if (!IsLiveView(confirm)) return NO;
        BOOL attached = AttachGlassTo(confirm, kConfirmRadius);
        AttachConfirmButtons(confirm);
        return attached;
    } @catch (id e) {}
    return NO;
}

#pragma mark - 扫描与附着

static BOOL AttachPopupInWindow(UIWindow *w) {
    @try {
        if (!w) return NO;
        UIView *card = FindCard(w, 0);
        if (card && IsLiveView(card)) {
            BOOL attached = AttachGlassTo(card, kCardRadius);
            AttachRowCapsules(card);
            return attached;
        }
    } @catch (id e) {}
    return NO;
}

static BOOL g_scanning = NO;
static BOOL g_scanQueued = NO;
static BOOL g_rescanQueued = NO;
static void ScanPopups(void);

// 合并排队中的扫描：任意窗口挂载都触发时只排一次，执行时看到的是最新层级。
static void QueueScan(void) {
    if (g_scanQueued) return;
    g_scanQueued = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        g_scanQueued = NO;
        ScanPopups();
    });
}

// 命中候选后，等进场动画定型再补扫一次，覆盖 bounds 渐变未稳的首帧。
static void ScheduleRescan(void) {
    if (g_rescanQueued) return;
    g_rescanQueued = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kRescanDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       g_rescanQueued = NO;
                       ScanPopups();
                   });
}

static void ScanPopups(void) {
    if (g_scanning) return;
    g_scanning = YES;
    @try {
        BOOL hit = NO;
        NSArray *wins = AllWindows();
        for (UIWindow *w in wins) {
            if (IsPopupRoot(w.rootViewController) && AttachPopupInWindow(w)) hit = YES;
        }
        if (AttachConfirmViaHolder()) hit = YES;
        if (hit) ScheduleRescan();
    } @catch (id e) {}
    g_scanning = NO;
}

// 事件驱动：window 挂载/移动时异步补一次扫描；回调内不重入布局引擎。
static IMP origDidMoveToWindow = NULL;
static void hookDidMoveToWindow(id self, SEL _cmd) {
    if (origDidMoveToWindow) ((void (*)(id, SEL))origDidMoveToWindow)(self, _cmd);
    QueueScan();
}

static NSTimer *g_fallback = nil;

__attribute__((constructor)) static void PopupGlassInit(void) {
    @try {
        Method m = class_getInstanceMethod([UIWindow class], @selector(didMoveToWindow));
        if (m) {
            origDidMoveToWindow = method_getImplementation(m);
            method_setImplementation(m, (IMP)hookDidMoveToWindow);
        }
    } @catch (id e) {}
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            ScanPopups();
            g_fallback = [NSTimer scheduledTimerWithTimeInterval:kFallbackPeriod repeats:YES
                block:^(NSTimer *t) { ScanPopups(); }];
        } @catch (id e) {}
    });
}
