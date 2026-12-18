// LSFloatingBubble — LiveStore 悬浮球模块
// 宿主进程注入（开发者设置「向 LiveStore 自身加载模块」），客人进程不动作。
// 运行时反射查找本体桥接类 LSFloatingHostBridge（与本体并行开发，接口见下方
// 协议约定，全部 respondsToSelector 守卫）；旧版 LiveStore 无桥接时降级为
// 自建窗口只显示悬浮球与设置，菜单内桥接功能置灰标注不可用，不崩。
// 诊断日志：Documents/LSFloatingBubble.log
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - 基础：宿主判断 / 文件日志

static BOOL LSFBIsHostProcess(void) {
    return [[NSBundle mainBundle].bundleIdentifier hasPrefix:@"com.livestore.app"];
}

static NSString *LSFBDocumentsDir(void) {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
}

/// 文件日志 Documents/LSFloatingBubble.log，追加写，可发回定案。
static void LSFBLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void LSFBLog(NSString *format, ...) {
    va_list args; va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[LSFloatingBubble] %@", message);
    static NSDateFormatter *formatter;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
    });
    NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                      [formatter stringFromDate:[NSDate date]], message];
    NSString *path = [LSFBDocumentsDir() stringByAppendingPathComponent:@"LSFloatingBubble.log"];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) {
        [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    [handle seekToEndOfFile];
    [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [handle closeFile];
}

#pragma mark - 桥接接口约定（本体 LSFloatingHostBridge，运行时反射）

// 仅作编译期类型约定：实际对象由 NSClassFromString(@"LSFloatingHostBridge")
// +sharedBridge 取得，调用前逐个 respondsToSelector 守卫，缺失即置灰不可用。
@protocol LSFloatingHostBridgeProtocol <NSObject>
@optional
- (UIWindow *)createFloatingWindowWithSize:(CGSize)size;
- (void)setFloatingWindowHidden:(BOOL)hidden;
- (void)destroyFloatingWindow;
- (NSArray<NSDictionary *> *)guestApps;   // bundleId/name/iconPath/running/favorite
- (void)launchGuestWithBundleId:(NSString *)bundleId;
- (void)restartGuestWithBundleId:(NSString *)bundleId;
- (void)returnHome;
- (NSString *)currentGuestBundleId;
- (void)setDockHandleHidden:(BOOL)hidden; // 替代模式：隐藏本体 Dock 把手
// 替代现有 UI/功能（多任务/JIT/回环/续签/安装）
- (NSDictionary *)jitStatus;
- (void)setJITEnabled:(BOOL)enabled;
- (NSDictionary *)loopbackStatus;
- (void)setLoopbackEnabled:(BOOL)enabled;
- (NSArray<NSDictionary *> *)multitaskWindows; // bundleId/name/title/minimized/running
- (void)bringWindowToFrontWithBundleId:(NSString *)bundleId;
- (void)closeWindowWithBundleId:(NSString *)bundleId;
- (void)minimizeAllWindows;
- (void)triggerRenewal;
- (NSDictionary *)renewalStatus;
- (void)openInstall;
- (void)openSettings; // 若本体提供则优先于 livestore://settings 深链
@end

static NSString *const kLSFBGuestDidChangeNotification = @"LSFloatingGuestDidChangeNotification";
static NSString *const kLSFBHostDidBecomeActiveNotification = @"LSFloatingHostDidBecomeActiveNotification";

#pragma mark - 设置（NSUserDefaults 持久化）

static NSString *const kLSFBKeySize = @"LSFloatingBubble.size";
static NSString *const kLSFBKeyOpacity = @"LSFloatingBubble.opacity";
static NSString *const kLSFBKeyCornerRatio = @"LSFloatingBubble.cornerRatio";
static NSString *const kLSFBKeyColorIndex = @"LSFloatingBubble.colorIndex";
static NSString *const kLSFBKeyIconIndex = @"LSFloatingBubble.iconIndex";
static NSString *const kLSFBKeyBlur = @"LSFloatingBubble.blurEnabled";
static NSString *const kLSFBKeyShadow = @"LSFloatingBubble.shadowEnabled";
static NSString *const kLSFBKeyShadowStrength = @"LSFloatingBubble.shadowStrength";
static NSString *const kLSFBKeyEdgeSnap = @"LSFloatingBubble.edgeSnapEnabled";
static NSString *const kLSFBKeyDoubleTap = @"LSFloatingBubble.doubleTapAction"; // 0 回首页 1 展开 2 无
static NSString *const kLSFBKeyReplaceDock = @"LSFloatingBubble.replaceDockEnabled";

static void LSFBRegisterDefaults(void) {
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{
        kLSFBKeySize: @56.0,
        kLSFBKeyOpacity: @0.92,
        kLSFBKeyCornerRatio: @0.5,
        kLSFBKeyColorIndex: @0,
        kLSFBKeyIconIndex: @0,
        kLSFBKeyBlur: @YES,
        kLSFBKeyShadow: @YES,
        kLSFBKeyShadowStrength: @0.35,
        kLSFBKeyEdgeSnap: @YES,
        kLSFBKeyDoubleTap: @0,
        kLSFBKeyReplaceDock: @NO,
    }];
}

static CGFloat LSFBSettingFloat(NSString *key) {
    return [[NSUserDefaults standardUserDefaults] floatForKey:key];
}
static BOOL LSFBSettingBool(NSString *key) {
    return [[NSUserDefaults standardUserDefaults] boolForKey:key];
}
static NSInteger LSFBSettingInt(NSString *key) {
    return [[NSUserDefaults standardUserDefaults] integerForKey:key];
}
static void LSFBSetSetting(id value, NSString *key) {
    [[NSUserDefaults standardUserDefaults] setObject:value forKey:key];
}

/// 背景色预设：0 跟随系统玻璃（无染色），其余为染色。
static NSArray<UIColor *> *LSFBColorPresets(void) {
    static NSArray<UIColor *> *colors;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        colors = @[
            UIColor.clearColor, // 0 系统玻璃占位，实际不染色
            [UIColor colorWithRed:0.04 green:0.52 blue:1.00 alpha:1],
            [UIColor colorWithRed:0.69 green:0.32 blue:0.87 alpha:1],
            [UIColor colorWithRed:1.00 green:0.18 blue:0.33 alpha:1],
            [UIColor colorWithRed:1.00 green:0.58 blue:0.00 alpha:1],
            [UIColor colorWithRed:0.20 green:0.78 blue:0.35 alpha:1],
            [UIColor colorWithRed:0.11 green:0.11 blue:0.12 alpha:1],
            [UIColor colorWithRed:0.95 green:0.95 blue:0.97 alpha:1],
        ];
    });
    return colors;
}

static NSArray<NSString *> *LSFBIconSymbols(void) {
    return @[@"circle.grid.2x2.fill", @"house.fill", @"bolt.fill",
             @"star.fill", @"square.stack.3d.up.fill", @"command"];
}

#pragma mark - 悬浮球视图

/// 玻璃悬浮球：外层承载阴影，内层裁剪圆角；模糊/染色/图标/透明度按设置。
@interface LSFBBubbleView : UIView
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) UIView *tintView;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UIView *runningDot;
- (void)applyAppearance;
@end

@implementation LSFBBubbleView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = UIColor.clearColor;
        self.overrideUserInterfaceStyle = UIUserInterfaceStyleUnspecified; // 深浅色跟随系统
        _blurView = [[UIVisualEffectView alloc]
            initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
        _blurView.userInteractionEnabled = NO;
        _blurView.clipsToBounds = YES;
        [self addSubview:_blurView];
        _tintView = [UIView new];
        _tintView.userInteractionEnabled = NO;
        _tintView.clipsToBounds = YES;
        [self addSubview:_tintView];
        _iconView = [UIImageView new];
        _iconView.contentMode = UIViewContentModeScaleAspectFit;
        _iconView.userInteractionEnabled = NO;
        [self addSubview:_iconView];
        _runningDot = [UIView new];
        _runningDot.backgroundColor = [UIColor colorWithRed:0.20 green:0.78 blue:0.35 alpha:1];
        _runningDot.userInteractionEnabled = NO;
        _runningDot.hidden = YES;
        [self addSubview:_runningDot];
        [self applyAppearance];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.blurView.frame = self.bounds;
    self.tintView.frame = self.bounds;
    CGFloat iconSide = MIN(self.bounds.size.width, self.bounds.size.height) * 0.48;
    self.iconView.frame = CGRectMake((self.bounds.size.width - iconSide) / 2,
                                     (self.bounds.size.height - iconSide) / 2,
                                     iconSide, iconSide);
    if (LSFBSettingBool(kLSFBKeyShadow)) {
        CGFloat corner = LSFBSettingFloat(kLSFBKeySize) * LSFBSettingFloat(kLSFBKeyCornerRatio);
        self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds
                                                           cornerRadius:corner].CGPath;
    }
    CGFloat dot = 10;
    self.runningDot.frame = CGRectMake(self.bounds.size.width - dot - 3, 3, dot, dot);
    self.runningDot.layer.cornerRadius = dot / 2;
}

- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    if (previousTraitCollection.userInterfaceStyle != self.traitCollection.userInterfaceStyle) {
        [self applyAppearance]; // 深浅色切换刷新图标/染色对比
    }
}

- (void)applyAppearance {
    CGFloat size = LSFBSettingFloat(kLSFBKeySize);
    CGFloat corner = size * LSFBSettingFloat(kLSFBKeyCornerRatio);
    self.alpha = LSFBSettingFloat(kLSFBKeyOpacity);
    self.layer.cornerRadius = corner;
    self.blurView.layer.cornerRadius = corner;
    self.tintView.layer.cornerRadius = corner;
    self.blurView.hidden = !LSFBSettingBool(kLSFBKeyBlur);

    NSInteger colorIndex = LSFBSettingInt(kLSFBKeyColorIndex);
    NSArray<UIColor *> *presets = LSFBColorPresets();
    if (colorIndex <= 0 || colorIndex >= (NSInteger)presets.count) {
        // 系统玻璃：无模糊时退回系统材质色，保证仍可见
        self.tintView.backgroundColor = LSFBSettingBool(kLSFBKeyBlur)
            ? UIColor.clearColor
            : [UIColor.secondarySystemBackgroundColor colorWithAlphaComponent:0.92];
        self.iconView.tintColor = UIColor.labelColor;
    } else {
        UIColor *color = presets[colorIndex];
        self.tintView.backgroundColor = [color colorWithAlphaComponent:
            LSFBSettingBool(kLSFBKeyBlur) ? 0.55 : 0.92];
        // 白色球用深色图标，其余白色图标
        self.iconView.tintColor = (colorIndex == (NSInteger)presets.count - 1)
            ? UIColor.blackColor : UIColor.whiteColor;
    }
    // 细描边，玻璃边缘在任意背景上可辨
    self.layer.borderWidth = 0.5;
    self.layer.borderColor = [UIColor.separatorColor colorWithAlphaComponent:0.6].CGColor;

    if (LSFBSettingBool(kLSFBKeyShadow)) {
        CGFloat strength = LSFBSettingFloat(kLSFBKeyShadowStrength);
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = (float)strength;
        self.layer.shadowRadius = 4 + strength * 14;
        self.layer.shadowOffset = CGSizeMake(0, 2 + strength * 6);
        self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds
                                                           cornerRadius:corner].CGPath;
    } else {
        self.layer.shadowOpacity = 0;
        self.layer.shadowPath = nil;
    }

    NSArray<NSString *> *symbols = LSFBIconSymbols();
    NSInteger iconIndex = LSFBSettingInt(kLSFBKeyIconIndex);
    if (iconIndex < 0 || iconIndex >= (NSInteger)symbols.count) iconIndex = 0;
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:size * 0.42
                                                        weight:UIImageSymbolWeightSemibold];
    self.iconView.image = [UIImage systemImageNamed:symbols[iconIndex]
                                  withConfiguration:config];
    [self setNeedsLayout];
}

@end

#pragma mark - 控制器

typedef NS_ENUM(NSInteger, LSFBState) {
    LSFBStateCollapsed,
    LSFBStateMenu,
    LSFBStateSettings,
};

static const CGFloat kLSFBWindowPadding = 20; // 窗口四周留白，容纳阴影不被裁
static const CGFloat kLSFBEdgeMargin = 8;
static const char kLSFBAssocBundleId;
static const char kLSFBAssocKey;
static const char kLSFBAssocFormat;
static const char kLSFBAssocValueLabel;

@interface LSFloatingBubbleController : NSObject
    <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate,
     UIGestureRecognizerDelegate>
@property (nonatomic, strong) id<LSFloatingHostBridgeProtocol> bridge;
@property (nonatomic, assign) BOOL usingBridgeWindow;
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) UIView *containerView;
@property (nonatomic, strong) LSFBBubbleView *bubbleView;
@property (nonatomic, strong) UIView *panelView;        // 菜单/设置共用玻璃面板
@property (nonatomic, strong) UIVisualEffectView *panelBlurView;
@property (nonatomic, strong) UIView *panelTintView;
@property (nonatomic, strong) UITableView *tableView;   // 展开菜单
@property (nonatomic, strong) UIScrollView *settingsScrollView;
@property (nonatomic, strong) LSFBBubbleView *previewBubble;
@property (nonatomic, assign) LSFBState state;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, assign) BOOL appInBackground;
@property (nonatomic, assign) CGPoint bubbleCenter;     // 屏幕坐标，展开/收起锚点
@property (nonatomic, weak) UIWindow *previousKeyWindow;
@property (nonatomic, strong) NSArray<NSDictionary *> *guests;
@property (nonatomic, strong) NSArray<NSDictionary *> *multitaskWindows;
@property (nonatomic, copy) NSString *searchText;
@property (nonatomic, assign) BOOL favoritesOnly;
@property (nonatomic, assign) NSInteger guestRowCount;
@property (nonatomic, assign) NSInteger startRetryCount;
@property (nonatomic, assign) CGPoint panStartWindowCenter;
@property (nonatomic, assign) BOOL panMoved;
@property (nonatomic, assign) NSTimeInterval lastDragEndTime;
@property (nonatomic, strong) UITapGestureRecognizer *singleTap;
@property (nonatomic, strong) UITapGestureRecognizer *doubleTap;
+ (instancetype)shared;
- (void)start;
- (void)reattach;
@end

@implementation LSFloatingBubbleController

+ (instancetype)shared {
    static LSFloatingBubbleController *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [LSFloatingBubbleController new]; });
    return instance;
}

#pragma mark 桥接解析（反射 + 守卫）

- (BOOL)bridgeResponds:(SEL)selector {
    return self.bridge && [self.bridge respondsToSelector:selector];
}

/// 每次回前台/展开前重试解析：本体更新后同进程出现桥接也能接上；
/// 无桥接（旧版 LS）降级自建窗口，菜单功能置灰，不崩。
- (void)resolveBridge {
    if (self.bridge) return;
    Class bridgeClass = NSClassFromString(@"LSFloatingHostBridge");
    if (!bridgeClass) {
        LSFBLog(@"桥接: 未找到 LSFloatingHostBridge（旧版 LiveStore？），降级自建窗口，菜单功能不可用");
        return;
    }
    if (![bridgeClass respondsToSelector:@selector(sharedBridge)]) {
        LSFBLog(@"桥接: LSFloatingHostBridge 无 +sharedBridge，降级");
        return;
    }
    id instance = ((id (*)(id, SEL))objc_msgSend)(bridgeClass, @selector(sharedBridge));
    if (!instance) {
        LSFBLog(@"桥接: +sharedBridge 返回 nil，降级");
        return;
    }
    self.bridge = instance;
    LSFBLog(@"桥接: 已连接 %@，guestApps=%d jit=%d loopback=%d multitask=%d renewal=%d install=%d dock=%d",
            NSStringFromClass([instance class]),
            [self bridgeResponds:@selector(guestApps)],
            [self bridgeResponds:@selector(jitStatus)],
            [self bridgeResponds:@selector(loopbackStatus)],
            [self bridgeResponds:@selector(multitaskWindows)],
            [self bridgeResponds:@selector(triggerRenewal)],
            [self bridgeResponds:@selector(openInstall)],
            [self bridgeResponds:@selector(setDockHandleHidden:)]);
}

#pragma mark 屏幕几何 / 归一化位置（横竖分记）

- (UIWindowScene *)activeWindowScene {
    UIWindowScene *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)scene;
        }
        fallback = (UIWindowScene *)scene;
    }
    return fallback;
}

- (CGRect)screenBounds {
    UIWindowScene *scene = [self activeWindowScene];
    if (scene) return scene.screen.bounds;
    return UIScreen.mainScreen.bounds;
}

- (UIEdgeInsets)safeInsets {
    UIWindowScene *scene = [self activeWindowScene];
    for (UIWindow *window in scene.windows) {
        if (window != self.window && window.isKeyWindow) return window.safeAreaInsets;
    }
    for (UIWindow *window in scene.windows) {
        if (window != self.window) return window.safeAreaInsets;
    }
    return UIEdgeInsetsMake(47, 0, 34, 0);
}

- (BOOL)isLandscape {
    CGRect bounds = [self screenBounds];
    return bounds.size.width > bounds.size.height;
}

- (NSString *)positionKeyX {
    return [self isLandscape] ? @"LSFloatingBubble.posX.landscape"
                              : @"LSFloatingBubble.posX.portrait";
}
- (NSString *)positionKeyY {
    return [self isLandscape] ? @"LSFloatingBubble.posY.landscape"
                              : @"LSFloatingBubble.posY.portrait";
}

/// 可停靠区域：安全区内缩边距，球心活动范围。
- (CGRect)centerRange {
    CGRect bounds = [self screenBounds];
    UIEdgeInsets insets = [self safeInsets];
    CGFloat half = LSFBSettingFloat(kLSFBKeySize) / 2;
    CGFloat minX = insets.left + kLSFBEdgeMargin + half;
    CGFloat maxX = bounds.size.width - insets.right - kLSFBEdgeMargin - half;
    CGFloat minY = insets.top + kLSFBEdgeMargin + half;
    CGFloat maxY = bounds.size.height - insets.bottom - kLSFBEdgeMargin - half;
    return CGRectMake(minX, minY, MAX(maxX - minX, 1), MAX(maxY - minY, 1));
}

- (CGPoint)clampedCenter:(CGPoint)center {
    CGRect range = [self centerRange];
    return CGPointMake(MIN(MAX(center.x, CGRectGetMinX(range)), CGRectGetMaxX(range)),
                       MIN(MAX(center.y, CGRectGetMinY(range)), CGRectGetMaxY(range)));
}

- (CGPoint)storedCenter {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    CGRect range = [self centerRange];
    if (![defaults objectForKey:[self positionKeyX]]) {
        // 默认右侧中上
        return [self clampedCenter:CGPointMake(CGRectGetMaxX(range),
                                               CGRectGetMinY(range) + range.size.height * 0.35)];
    }
    CGFloat nx = [defaults floatForKey:[self positionKeyX]];
    CGFloat ny = [defaults floatForKey:[self positionKeyY]];
    return [self clampedCenter:CGPointMake(CGRectGetMinX(range) + nx * range.size.width,
                                           CGRectGetMinY(range) + ny * range.size.height)];
}

- (void)storeCenter:(CGPoint)center {
    CGRect range = [self centerRange];
    CGFloat nx = (center.x - CGRectGetMinX(range)) / range.size.width;
    CGFloat ny = (center.y - CGRectGetMinY(range)) / range.size.height;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults setFloat:(float)MIN(MAX(nx, 0), 1) forKey:[self positionKeyX]];
    [defaults setFloat:(float)MIN(MAX(ny, 0), 1) forKey:[self positionKeyY]];
}

#pragma mark 窗口创建 / 重挂 / 隐藏

- (CGSize)collapsedWindowSize {
    CGFloat side = LSFBSettingFloat(kLSFBKeySize) + kLSFBWindowPadding * 2;
    return CGSizeMake(side, side);
}

- (void)buildContentIfNeeded {
    if (self.containerView) return;
    self.containerView = [UIView new];
    self.containerView.backgroundColor = UIColor.clearColor;
    self.containerView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    self.bubbleView = [[LSFBBubbleView alloc] initWithFrame:CGRectZero];
    self.bubbleView.accessibilityLabel = @"悬浮球";
    [self.containerView addSubview:self.bubbleView];
    [self installGestures];

    // 玻璃面板（菜单/设置共用外壳，内容切换）
    self.panelView = [UIView new];
    self.panelView.backgroundColor = UIColor.clearColor;
    self.panelView.hidden = YES;
    self.panelView.layer.shadowColor = UIColor.blackColor.CGColor;
    self.panelView.layer.shadowOpacity = 0.28;
    self.panelView.layer.shadowRadius = 18;
    self.panelView.layer.shadowOffset = CGSizeMake(0, 6);
    [self.containerView addSubview:self.panelView];

    self.panelBlurView = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
    self.panelBlurView.clipsToBounds = YES;
    self.panelBlurView.layer.cornerRadius = 24;
    [self.panelView addSubview:self.panelBlurView];
    self.panelTintView = [UIView new];
    self.panelTintView.clipsToBounds = YES;
    self.panelTintView.layer.cornerRadius = 24;
    self.panelTintView.userInteractionEnabled = NO;
    [self.panelView addSubview:self.panelTintView];

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero
                                                  style:UITableViewStyleInsetGrouped];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.backgroundColor = UIColor.clearColor;
    self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.panelView addSubview:self.tableView];

    self.settingsScrollView = [UIScrollView new];
    self.settingsScrollView.hidden = YES;
    self.settingsScrollView.alwaysBounceVertical = YES;
    [self.panelView addSubview:self.settingsScrollView];
}

- (void)layoutContent {
    if (!self.window || !self.containerView) return;
    CGRect bounds = self.window.bounds;
    self.containerView.frame = bounds;
    CGFloat size = LSFBSettingFloat(kLSFBKeySize);
    self.bubbleView.frame = CGRectMake((bounds.size.width - size) / 2,
                                       (bounds.size.height - size) / 2, size, size);
    CGRect panelFrame = CGRectInset(bounds, kLSFBWindowPadding, kLSFBWindowPadding);
    self.panelView.frame = panelFrame;
    self.panelBlurView.frame = self.panelView.bounds;
    self.panelTintView.frame = self.panelView.bounds;
    self.tableView.frame = self.panelView.bounds;
    self.settingsScrollView.frame = self.panelView.bounds;
    self.panelView.layer.shadowPath =
        [UIBezierPath bezierPathWithRoundedRect:self.panelView.bounds cornerRadius:24].CGPath;
    [self applyPanelAppearance];
}

- (void)applyPanelAppearance {
    NSInteger colorIndex = LSFBSettingInt(kLSFBKeyColorIndex);
    NSArray<UIColor *> *presets = LSFBColorPresets();
    BOOL tinted = colorIndex > 0 && colorIndex < (NSInteger)presets.count;
    self.panelBlurView.hidden = !LSFBSettingBool(kLSFBKeyBlur);
    if (!LSFBSettingBool(kLSFBKeyBlur)) {
        self.panelTintView.backgroundColor =
            [UIColor.systemBackgroundColor colorWithAlphaComponent:0.96];
    } else {
        self.panelTintView.backgroundColor = tinted
            ? [presets[colorIndex] colorWithAlphaComponent:0.18]
            : UIColor.clearColor;
    }
    self.panelView.alpha = MAX(LSFBSettingFloat(kLSFBKeyOpacity), 0.85);
    self.panelView.layer.shadowOpacity = LSFBSettingBool(kLSFBKeyShadow) ? 0.28 : 0;
}

/// 创建或重挂窗口：优先桥接窗口（本体管理层级，客人之上），
/// 无桥接降级自建 UIWindow。窗口只包住内容（球/面板+阴影留白），
/// 不全屏，不挡客人触摸。
- (BOOL)ensureWindow {
    [self resolveBridge];
    if (self.window && self.window.windowScene) return YES;
    UIWindowScene *scene = [self activeWindowScene];
    if (!scene) {
        LSFBLog(@"窗口: 暂无 UIWindowScene，稍后重试");
        return NO;
    }
    [self buildContentIfNeeded];
    CGSize size = [self collapsedWindowSize];
    UIWindow *window = nil;
    BOOL viaBridge = NO;
    if ([self bridgeResponds:@selector(createFloatingWindowWithSize:)]) {
        window = [self.bridge createFloatingWindowWithSize:size];
        viaBridge = window != nil;
        if (!window) LSFBLog(@"窗口: 桥接 createFloatingWindowWithSize 返回 nil，降级自建");
    }
    if (!window) {
        window = [[UIWindow alloc] initWithWindowScene:scene];
    }
    self.window = window;
    self.usingBridgeWindow = viaBridge;
    window.backgroundColor = UIColor.clearColor;
    window.overrideUserInterfaceStyle = UIUserInterfaceStyleUnspecified;
    if (window.windowLevel < UIWindowLevelAlert - 1) {
        window.windowLevel = UIWindowLevelAlert - 1;
    }
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    [root.view addSubview:self.containerView];
    window.rootViewController = root;
    self.bubbleCenter = [self storedCenter];
    [self applyWindowFrameForState:self.state animated:NO];
    LSFBLog(@"窗口: 已创建 viaBridge=%d level=%.0f frame=%@",
            viaBridge, window.windowLevel, NSStringFromCGRect(window.frame));
    return YES;
}

- (void)setWindowHidden:(BOOL)hidden {
    if ([self bridgeResponds:@selector(setFloatingWindowHidden:)]) {
        [self.bridge setFloatingWindowHidden:hidden];
    }
    self.window.hidden = hidden;
}

/// 回前台重挂：桥接窗口可能已被本体销毁/摘除，失效则重建；
/// 位置按当前方向归一化坐标恢复。
- (void)reattach {
    if (!self.started || self.appInBackground) return;
    BOOL hadWindow = self.window != nil;
    if (self.window && !self.window.windowScene) {
        LSFBLog(@"重挂: 旧窗口已脱离 scene，重建");
        self.window = nil;
    }
    if (![self ensureWindow]) return;
    if (self.state == LSFBStateCollapsed) {
        self.bubbleCenter = [self storedCenter];
        [self applyWindowFrameForState:LSFBStateCollapsed animated:NO];
    }
    [self setWindowHidden:NO];
    [self applyDockReplacement];
    [self.bubbleView applyAppearance];
    [self refreshRunningDot];
    if (!hadWindow) LSFBLog(@"重挂: 窗口已恢复");
}

- (void)applyDockReplacement {
    if ([self bridgeResponds:@selector(setDockHandleHidden:)]) {
        BOOL replace = LSFBSettingBool(kLSFBKeyReplaceDock);
        [self.bridge setDockHandleHidden:replace];
        LSFBLog(@"替代模式: setDockHandleHidden=%d", replace);
    }
}

#pragma mark 状态与窗口尺寸（收起=球，展开=面板，锚定球心）

- (CGSize)panelSizeForState:(LSFBState)state {
    CGRect bounds = [self screenBounds];
    CGFloat width = MIN(368, bounds.size.width - 24);
    CGFloat height = (state == LSFBStateSettings)
        ? MIN(620, bounds.size.height * 0.86)
        : MIN(660, bounds.size.height * 0.86);
    return CGSizeMake(width, height);
}

- (CGRect)windowFrameForState:(LSFBState)state {
    if (state == LSFBStateCollapsed) {
        CGSize size = [self collapsedWindowSize];
        CGPoint center = [self clampedCenter:self.bubbleCenter];
        return CGRectMake(center.x - size.width / 2, center.y - size.height / 2,
                          size.width, size.height);
    }
    CGSize panel = [self panelSizeForState:state];
    CGSize size = CGSizeMake(panel.width + kLSFBWindowPadding * 2,
                             panel.height + kLSFBWindowPadding * 2);
    CGRect bounds = [self screenBounds];
    UIEdgeInsets insets = [self safeInsets];
    // 面板尽量贴近球：横向以球心居中钳制，纵向球在上半屏则向下展开、反之向上
    CGFloat x = self.bubbleCenter.x - size.width / 2;
    x = MIN(MAX(x, insets.left + 4), bounds.size.width - insets.right - size.width - 4);
    CGFloat y;
    if (self.bubbleCenter.y < bounds.size.height / 2) {
        y = self.bubbleCenter.y - kLSFBWindowPadding - 4;
    } else {
        y = self.bubbleCenter.y + kLSFBWindowPadding + 4 - size.height;
    }
    y = MIN(MAX(y, insets.top + 4), bounds.size.height - insets.bottom - size.height - 4);
    return CGRectMake(x, y, size.width, size.height);
}

- (void)applyWindowFrameForState:(LSFBState)state animated:(BOOL)animated {
    if (!self.window) return;
    CGRect frame = [self windowFrameForState:state];
    void (^apply)(void) = ^{
        self.window.frame = frame;
        [self layoutContent];
    };
    if (animated) {
        [UIView animateWithDuration:0.28 delay:0
             usingSpringWithDamping:0.86 initialSpringVelocity:0.4
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:apply completion:nil];
    } else {
        apply();
    }
}

- (void)transitionToState:(LSFBState)state {
    if (![self ensureWindow]) return;
    LSFBState previous = self.state;
    self.state = state;
    BOOL expanding = state != LSFBStateCollapsed;
    if (expanding && previous == LSFBStateCollapsed) {
        // 记录当前 key 窗口，收起时恢复（搜索键盘需要本窗口变 key）
        for (UIWindow *window in [self activeWindowScene].windows) {
            if (window.isKeyWindow && window != self.window) self.previousKeyWindow = window;
        }
        [self resolveBridge];
        [self refreshBridgeData];
    }
    self.bubbleView.hidden = expanding;
    self.panelView.hidden = !expanding;
    self.tableView.hidden = state != LSFBStateMenu;
    self.settingsScrollView.hidden = state != LSFBStateSettings;
    [self setWindowHidden:NO];
    [self applyWindowFrameForState:state animated:YES];
    if (state == LSFBStateMenu) [self.tableView reloadData];
    if (state == LSFBStateSettings) [self buildSettingsPanel];
    if (expanding) {
        [self.window makeKeyAndVisible];
    } else {
        [self.window endEditing:YES];
        if (self.previousKeyWindow) [self.previousKeyWindow makeKeyWindow];
        [self storeCenter:self.bubbleCenter];
    }
    LSFBLog(@"状态: %ld -> %ld", (long)previous, (long)state);
}

- (void)collapse {
    if (self.state != LSFBStateCollapsed) [self transitionToState:LSFBStateCollapsed];
}

#pragma mark 手势：拖动吸附 / 单击展开 / 双击可配 / 长按设置

- (void)installGestures {
    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    pan.delegate = self;
    [self.bubbleView addGestureRecognizer:pan];

    self.singleTap =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleSingleTap:)];
    self.singleTap.numberOfTapsRequired = 1;
    [self.bubbleView addGestureRecognizer:self.singleTap];

    self.doubleTap =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDoubleTap:)];
    self.doubleTap.numberOfTapsRequired = 2;
    [self.bubbleView addGestureRecognizer:self.doubleTap];

    UILongPressGestureRecognizer *longPress =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                      action:@selector(handleLongPress:)];
    longPress.minimumPressDuration = 0.5;
    longPress.delegate = self;
    [self.bubbleView addGestureRecognizer:longPress];
    [self refreshTapDependency];
}

/// 双击动作=无时单击不等双击判定，立即展开；否则单击等双击失败。
- (void)refreshTapDependency {
    [self.singleTap requireGestureRecognizerToFail:self.doubleTap];
    self.doubleTap.enabled = LSFBSettingInt(kLSFBKeyDoubleTap) != 2;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    // 拖动与长按可并行判定，靠 panMoved 区分，避免拖动被长按延迟
    return [gestureRecognizer isKindOfClass:UIPanGestureRecognizer.class] ||
           [other isKindOfClass:UIPanGestureRecognizer.class];
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    if (self.state != LSFBStateCollapsed) return;
    CGPoint translation = [pan translationInView:nil];
    if (pan.state == UIGestureRecognizerStateBegan) {
        self.panStartWindowCenter = self.window.center;
        self.panMoved = NO;
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        if (hypot(translation.x, translation.y) > 6) self.panMoved = YES;
        if (!self.panMoved) return;
        CGPoint center = CGPointMake(self.panStartWindowCenter.x + translation.x,
                                     self.panStartWindowCenter.y + translation.y);
        // 窗口中心即球心（球居中于窗口）
        self.bubbleCenter = [self clampedCenter:center];
        self.window.center = self.bubbleCenter;
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled) {
        if (!self.panMoved) return;
        self.lastDragEndTime = [NSDate timeIntervalSinceReferenceDate];
        CGPoint center = [self clampedCenter:self.bubbleCenter];
        if (LSFBSettingBool(kLSFBKeyEdgeSnap)) {
            CGRect range = [self centerRange];
            center.x = (center.x < CGRectGetMidX(range))
                ? CGRectGetMinX(range) : CGRectGetMaxX(range);
        }
        self.bubbleCenter = center;
        [UIView animateWithDuration:0.32 delay:0
             usingSpringWithDamping:0.82 initialSpringVelocity:0.6
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{ self.window.center = center; }
                         completion:nil];
        [self storeCenter:center];
        LSFBLog(@"拖动结束: 球心=%@ 吸附=%d", NSStringFromCGPoint(center),
                LSFBSettingBool(kLSFBKeyEdgeSnap));
    }
}

- (BOOL)justDragged {
    return [NSDate timeIntervalSinceReferenceDate] - self.lastDragEndTime < 0.25;
}

- (void)handleSingleTap:(UITapGestureRecognizer *)tap {
    if ([self justDragged]) return;
    [self transitionToState:LSFBStateMenu];
}

- (void)handleDoubleTap:(UITapGestureRecognizer *)tap {
    if ([self justDragged]) return;
    NSInteger action = LSFBSettingInt(kLSFBKeyDoubleTap);
    LSFBLog(@"双击: 动作=%ld", (long)action);
    if (action == 0) {
        [self actionReturnHome];
    } else if (action == 1) {
        [self transitionToState:LSFBStateMenu];
    }
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)longPress {
    if (longPress.state != UIGestureRecognizerStateBegan) return;
    if (self.panMoved || [self justDragged]) return;
    [self transitionToState:LSFBStateSettings];
}

#pragma mark 桥接数据与动作（全部守卫，缺失置灰）

- (void)refreshBridgeData {
    self.guests = [self bridgeResponds:@selector(guestApps)]
        ? ([self.bridge guestApps] ?: @[]) : @[];
    self.multitaskWindows = [self bridgeResponds:@selector(multitaskWindows)]
        ? ([self.bridge multitaskWindows] ?: @[]) : @[];
    [self refreshRunningDot];
}

- (void)refreshRunningDot {
    BOOL running = NO;
    if ([self bridgeResponds:@selector(currentGuestBundleId)]) {
        running = [self.bridge currentGuestBundleId].length > 0;
    }
    self.bubbleView.runningDot.hidden = !running;
}

- (NSString *)currentGuestBundleId {
    return [self bridgeResponds:@selector(currentGuestBundleId)]
        ? [self.bridge currentGuestBundleId] : nil;
}

- (void)actionReturnHome {
    [self collapse];
    if ([self bridgeResponds:@selector(returnHome)]) {
        [self.bridge returnHome];
        LSFBLog(@"动作: 回首页");
    } else {
        LSFBLog(@"动作: 回首页不可用（桥接缺失）");
    }
}

- (void)actionRestartCurrent {
    NSString *bundleId = [self currentGuestBundleId];
    [self collapse];
    if (bundleId.length && [self bridgeResponds:@selector(restartGuestWithBundleId:)]) {
        [self.bridge restartGuestWithBundleId:bundleId];
        LSFBLog(@"动作: 重启当前客人 %@", bundleId);
    } else {
        LSFBLog(@"动作: 重启当前不可用 bundleId=%@", bundleId);
    }
}

- (void)actionOpenSettings {
    [self collapse];
    if ([self bridgeResponds:@selector(openSettings)]) {
        [self.bridge openSettings];
        LSFBLog(@"动作: 设置（桥接 openSettings）");
        return;
    }
    NSURL *url = [NSURL URLWithString:@"livestore://settings"];
    [[UIApplication sharedApplication] openURL:url options:@{}
                             completionHandler:^(BOOL success) {
        LSFBLog(@"动作: 设置深链 livestore://settings success=%d", success);
    }];
}

- (void)actionOpenInstall {
    [self collapse];
    if ([self bridgeResponds:@selector(openInstall)]) {
        [self.bridge openInstall];
        LSFBLog(@"动作: 安装入口");
    }
}

- (void)actionTriggerRenewal {
    if ([self bridgeResponds:@selector(triggerRenewal)]) {
        [self.bridge triggerRenewal];
        LSFBLog(@"动作: 触发续签");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (self.state == LSFBStateMenu) [self.tableView reloadData];
        });
    }
}

/// 状态字典通用展示：优先 text/status/state/detail，enabled 转开/关，
/// 其余键值拼接。桥接字典键名未定死前不猜单一键。
- (NSString *)describeStatus:(NSDictionary *)status {
    if (![status isKindOfClass:NSDictionary.class] || status.count == 0) return @"未知";
    for (NSString *key in @[@"text", @"status", @"state", @"detail", @"message"]) {
        id value = status[key];
        if ([value isKindOfClass:NSString.class] && [value length]) return value;
    }
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (status[@"enabled"]) {
        [parts addObject:[status[@"enabled"] boolValue] ? @"已启用" : @"未启用"];
    }
    for (NSString *key in [status.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        if ([key isEqualToString:@"enabled"]) continue;
        [parts addObject:[NSString stringWithFormat:@"%@=%@", key, status[key]]];
    }
    return parts.count ? [parts componentsJoinedByString:@" · "] : @"未知";
}

- (BOOL)statusEnabled:(NSDictionary *)status {
    return [status isKindOfClass:NSDictionary.class] && [status[@"enabled"] boolValue];
}

#pragma mark 展开菜单（玻璃面板 + 分组列表）
// 分区：0 快捷操作 / 1 JIT·回环·续签状态 / 2 多任务窗口 / 3 客人列表

- (NSArray<NSDictionary *> *)filteredGuests {
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    NSString *query = [self.searchText stringByTrimmingCharactersInSet:
                       NSCharacterSet.whitespaceCharacterSet].lowercaseString;
    for (NSDictionary *guest in self.guests) {
        if (![guest isKindOfClass:NSDictionary.class]) continue;
        if (self.favoritesOnly && ![guest[@"favorite"] boolValue]) continue;
        if (query.length) {
            NSString *name = [(guest[@"name"] ?: @"") lowercaseString];
            NSString *bundleId = [(guest[@"bundleId"] ?: @"") lowercaseString];
            if (![name containsString:query] && ![bundleId containsString:query]) continue;
        }
        [result addObject:guest];
    }
    // 收藏与运行中优先，其余按名称
    [result sortUsingComparator:^NSComparisonResult(id aObj, id bObj) {
        NSDictionary *a = aObj;
        NSDictionary *b = bObj;
        NSInteger scoreA = ([a[@"favorite"] boolValue] ? 2 : 0) + ([a[@"running"] boolValue] ? 1 : 0);
        NSInteger scoreB = ([b[@"favorite"] boolValue] ? 2 : 0) + ([b[@"running"] boolValue] ? 1 : 0);
        if (scoreA != scoreB) return scoreA > scoreB ? NSOrderedAscending : NSOrderedDescending;
        return [(a[@"name"] ?: @"") localizedCompare:(b[@"name"] ?: @"")];
    }];
    return result;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 4;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 1;
        case 1: return 3;
        case 2: return MAX((NSInteger)self.multitaskWindows.count, 1);
        case 3:
            self.guestRowCount = MAX((NSInteger)[self filteredGuests].count, 1);
            return self.guestRowCount;
        default: return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case 0: return self.bridge ? @"快捷操作"
            : @"快捷操作（旧版 LiveStore 无桥接，功能不可用；长按悬浮球可调外观）";
        case 1: return @"JIT / 回环 / 续签";
        case 2: return @"多任务窗口";
        case 3: return @"客人应用";
        default: return nil;
    }
}

- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    if (section == 2 && [self bridgeResponds:@selector(minimizeAllWindows)] &&
        self.multitaskWindows.count > 0) {
        UIView *header = [self headerViewWithTitle:@"多任务窗口"];
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:@"最小化全部" forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:13];
        [button addTarget:self action:@selector(actionMinimizeAll)
         forControlEvents:UIControlEventTouchUpInside];
        button.frame = CGRectMake(tableView.bounds.size.width - 110, 2, 94, 28);
        button.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
        [header addSubview:button];
        return header;
    }
    if (section == 3) {
        return [self guestHeaderView];
    }
    return nil;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    if (section == 3) return 84;
    if (section == 2 && [self bridgeResponds:@selector(minimizeAllWindows)] &&
        self.multitaskWindows.count > 0) return 34;
    return UITableViewAutomaticDimension;
}

- (UIView *)headerViewWithTitle:(NSString *)title {
    UIView *header = [UIView new];
    UILabel *label = [UILabel new];
    label.text = title.uppercaseString;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.textColor = UIColor.secondaryLabelColor;
    label.frame = CGRectMake(36, 6, 240, 22);
    [header addSubview:label];
    return header;
}

/// 客人区头：搜索框 + 收藏筛选 + 设置入口（长按之外的可达路径）
- (UIView *)guestHeaderView {
    UIView *header = [UIView new];
    UILabel *label = [UILabel new];
    label.text = @"客人应用";
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.textColor = UIColor.secondaryLabelColor;
    label.frame = CGRectMake(36, 4, 160, 20);
    [header addSubview:label];

    UIButton *settingsButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [settingsButton setImage:[UIImage systemImageNamed:@"slider.horizontal.3"]
                    forState:UIControlStateNormal];
    [settingsButton setTitle:@" 悬浮球设置" forState:UIControlStateNormal];
    settingsButton.titleLabel.font = [UIFont systemFontOfSize:13];
    [settingsButton addTarget:self action:@selector(actionShowBubbleSettings)
             forControlEvents:UIControlEventTouchUpInside];
    settingsButton.frame = CGRectMake(self.tableView.bounds.size.width - 136, 0, 120, 28);
    settingsButton.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [header addSubview:settingsButton];

    UITextField *search = [UITextField new];
    search.placeholder = @"搜索名称或 Bundle ID";
    search.font = [UIFont systemFontOfSize:15];
    search.backgroundColor = [UIColor.tertiarySystemFillColor colorWithAlphaComponent:0.7];
    search.layer.cornerRadius = 10;
    search.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 1)];
    search.leftViewMode = UITextFieldViewModeAlways;
    search.clearButtonMode = UITextFieldViewModeWhileEditing;
    search.returnKeyType = UIReturnKeySearch;
    search.delegate = self;
    search.text = self.searchText;
    [search addTarget:self action:@selector(searchTextChanged:)
     forControlEvents:UIControlEventEditingChanged];
    search.frame = CGRectMake(20, 30, self.tableView.bounds.size.width - 128, 36);
    search.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [header addSubview:search];

    UIButton *favorite = [UIButton buttonWithType:UIButtonTypeSystem];
    [favorite setImage:[UIImage systemImageNamed:
        self.favoritesOnly ? @"star.fill" : @"star"] forState:UIControlStateNormal];
    [favorite setTitle:@" 收藏" forState:UIControlStateNormal];
    favorite.titleLabel.font = [UIFont systemFontOfSize:14];
    favorite.tintColor = self.favoritesOnly ? UIColor.systemOrangeColor : UIColor.secondaryLabelColor;
    [favorite addTarget:self action:@selector(actionToggleFavoritesOnly)
       forControlEvents:UIControlEventTouchUpInside];
    favorite.frame = CGRectMake(self.tableView.bounds.size.width - 96, 30, 80, 36);
    favorite.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
    [header addSubview:favorite];
    return header;
}

- (void)searchTextChanged:(UITextField *)field {
    self.searchText = field.text;
    // 只增删/刷新客人行，不重建区头，搜索框不丢焦点
    NSInteger oldCount = self.guestRowCount;
    NSInteger newCount = MAX((NSInteger)[self filteredGuests].count, 1);
    [self.tableView beginUpdates];
    if (newCount > oldCount) {
        NSMutableArray<NSIndexPath *> *paths = [NSMutableArray array];
        for (NSInteger i = oldCount; i < newCount; i++) {
            [paths addObject:[NSIndexPath indexPathForRow:i inSection:3]];
        }
        [self.tableView insertRowsAtIndexPaths:paths
                              withRowAnimation:UITableViewRowAnimationNone];
    } else if (newCount < oldCount) {
        NSMutableArray<NSIndexPath *> *paths = [NSMutableArray array];
        for (NSInteger i = newCount; i < oldCount; i++) {
            [paths addObject:[NSIndexPath indexPathForRow:i inSection:3]];
        }
        [self.tableView deleteRowsAtIndexPaths:paths
                              withRowAnimation:UITableViewRowAnimationNone];
    }
    NSMutableArray<NSIndexPath *> *reload = [NSMutableArray array];
    for (NSInteger i = 0; i < MIN(oldCount, newCount); i++) {
        [reload addObject:[NSIndexPath indexPathForRow:i inSection:3]];
    }
    [self.tableView reloadRowsAtIndexPaths:reload
                          withRowAnimation:UITableViewRowAnimationNone];
    [self.tableView endUpdates];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    [textField resignFirstResponder];
    return YES;
}

- (void)actionToggleFavoritesOnly {
    self.favoritesOnly = !self.favoritesOnly;
    [self.tableView reloadData];
}

- (void)actionShowBubbleSettings {
    [self transitionToState:LSFBStateSettings];
}

- (void)actionMinimizeAll {
    if ([self bridgeResponds:@selector(minimizeAllWindows)]) {
        [self.bridge minimizeAllWindows];
        LSFBLog(@"动作: 最小化全部窗口");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self refreshBridgeData];
            if (self.state == LSFBStateMenu) [self.tableView reloadData];
        });
    }
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) return 84;
    if (indexPath.section == 3) return 56;
    return 52;
}

- (UITableViewCell *)baseCell {
    UITableViewCell *cell = [[UITableViewCell alloc]
        initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.backgroundColor = [UIColor.secondarySystemGroupedBackgroundColor
                            colorWithAlphaComponent:0.72];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    cell.textLabel.font = [UIFont systemFontOfSize:15];
    cell.detailTextLabel.font = [UIFont systemFontOfSize:12];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    return cell;
}

/// 不可用行：置灰 + 标注不可用（桥接/方法缺失时）
- (UITableViewCell *)unavailableCellWithTitle:(NSString *)title detail:(NSString *)detail {
    UITableViewCell *cell = [self baseCell];
    cell.textLabel.text = title;
    cell.textLabel.textColor = UIColor.tertiaryLabelColor;
    cell.detailTextLabel.text = detail;
    cell.detailTextLabel.textColor = UIColor.tertiaryLabelColor;
    cell.userInteractionEnabled = NO;
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    switch (indexPath.section) {
        case 0: return [self quickActionsCell];
        case 1: return [self statusCellForRow:indexPath.row];
        case 2: return [self multitaskCellForRow:indexPath.row];
        case 3: return [self guestCellForRow:indexPath.row];
        default: return [self baseCell];
    }
}

/// 快捷操作：回首页 / 重启当前 / 设置 / 安装 / 续签
- (UITableViewCell *)quickActionsCell {
    UITableViewCell *cell = [self baseCell];
    NSArray<NSDictionary *> *actions = @[
        @{@"title": @"回首页", @"icon": @"house.fill",
          @"enabled": @([self bridgeResponds:@selector(returnHome)]),
          @"action": NSStringFromSelector(@selector(actionReturnHome))},
        @{@"title": @"重启当前", @"icon": @"arrow.clockwise",
          @"enabled": @([self bridgeResponds:@selector(restartGuestWithBundleId:)] &&
                        [self currentGuestBundleId].length > 0),
          @"action": NSStringFromSelector(@selector(actionRestartCurrent))},
        @{@"title": @"设置", @"icon": @"gearshape.fill",
          @"enabled": @YES,
          @"action": NSStringFromSelector(@selector(actionOpenSettings))},
        @{@"title": @"安装", @"icon": @"square.and.arrow.down",
          @"enabled": @([self bridgeResponds:@selector(openInstall)]),
          @"action": NSStringFromSelector(@selector(actionOpenInstall))},
        @{@"title": @"续签", @"icon": @"signature",
          @"enabled": @([self bridgeResponds:@selector(triggerRenewal)]),
          @"action": NSStringFromSelector(@selector(actionTriggerRenewal))},
    ];
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.distribution = UIStackViewDistributionFillEqually;
    stack.frame = CGRectInset(cell.contentView.bounds, 6, 6);
    stack.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    for (NSDictionary *item in actions) {
        BOOL enabled = [item[@"enabled"] boolValue];
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        UIButtonConfiguration *config = [UIButtonConfiguration plainButtonConfiguration];
        config.image = [UIImage systemImageNamed:item[@"icon"]];
        config.title = enabled ? item[@"title"]
                               : [item[@"title"] stringByAppendingString:@"\n不可用"];
        config.imagePlacement = NSDirectionalRectEdgeTop;
        config.imagePadding = 4;
        config.titleAlignment = UIButtonConfigurationTitleAlignmentCenter;
        button.configuration = config;
        button.titleLabel.font = [UIFont systemFontOfSize:12];
        button.titleLabel.numberOfLines = 2;
        button.titleLabel.textAlignment = NSTextAlignmentCenter;
        button.enabled = enabled;
        button.alpha = enabled ? 1.0 : 0.38;
        [button addTarget:self action:NSSelectorFromString(item[@"action"])
         forControlEvents:UIControlEventTouchUpInside];
        [stack addArrangedSubview:button];
    }
    [cell.contentView addSubview:stack];
    return cell;
}

/// JIT / 回环（状态+开关）/ 续签状态
- (UITableViewCell *)statusCellForRow:(NSInteger)row {
    if (row == 0 || row == 1) {
        BOOL isJIT = row == 0;
        SEL statusSelector = isJIT ? @selector(jitStatus) : @selector(loopbackStatus);
        SEL setterSelector = isJIT ? @selector(setJITEnabled:) : @selector(setLoopbackEnabled:);
        NSString *title = isJIT ? @"JIT" : @"回环";
        if (![self bridgeResponds:statusSelector] && ![self bridgeResponds:setterSelector]) {
            return [self unavailableCellWithTitle:title detail:@"不可用（本体未提供）"];
        }
        UITableViewCell *cell = [self baseCell];
        NSDictionary *status = [self bridgeResponds:statusSelector]
            ? (isJIT ? [self.bridge jitStatus] : [self.bridge loopbackStatus]) : nil;
        cell.textLabel.text = title;
        cell.detailTextLabel.text = [self describeStatus:status];
        cell.imageView.image = [UIImage systemImageNamed:isJIT ? @"bolt.fill" : @"arrow.triangle.2.circlepath"];
        UISwitch *toggle = [UISwitch new];
        toggle.on = [self statusEnabled:status];
        toggle.enabled = [self bridgeResponds:setterSelector];
        toggle.tag = isJIT ? 1 : 2;
        [toggle addTarget:self action:@selector(statusSwitchChanged:)
         forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        return cell;
    }
    if (![self bridgeResponds:@selector(renewalStatus)]) {
        return [self unavailableCellWithTitle:@"续签状态" detail:@"不可用（本体未提供）"];
    }
    UITableViewCell *cell = [self baseCell];
    cell.textLabel.text = @"续签状态";
    cell.detailTextLabel.text = [self describeStatus:[self.bridge renewalStatus]];
    cell.imageView.image = [UIImage systemImageNamed:@"signature"];
    return cell;
}

- (void)statusSwitchChanged:(UISwitch *)toggle {
    BOOL isJIT = toggle.tag == 1;
    SEL setter = isJIT ? @selector(setJITEnabled:) : @selector(setLoopbackEnabled:);
    if (![self bridgeResponds:setter]) { toggle.on = !toggle.on; return; }
    if (isJIT) [self.bridge setJITEnabled:toggle.on];
    else [self.bridge setLoopbackEnabled:toggle.on];
    LSFBLog(@"动作: %@ %@", isJIT ? @"JIT" : @"回环", toggle.on ? @"启用" : @"禁用");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.state == LSFBStateMenu) {
            [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:1]
                          withRowAnimation:UITableViewRowAnimationNone];
        }
    });
}

/// 多任务窗口行：名称 + 调前台/关闭
- (UITableViewCell *)multitaskCellForRow:(NSInteger)row {
    if (![self bridgeResponds:@selector(multitaskWindows)]) {
        return [self unavailableCellWithTitle:@"多任务窗口" detail:@"不可用（本体未提供）"];
    }
    if (self.multitaskWindows.count == 0) {
        return [self unavailableCellWithTitle:@"暂无多任务窗口" detail:nil];
    }
    NSDictionary *windowInfo = self.multitaskWindows[row];
    NSString *bundleId = windowInfo[@"bundleId"];
    UITableViewCell *cell = [self baseCell];
    cell.textLabel.text = windowInfo[@"name"] ?: windowInfo[@"title"] ?: bundleId ?: @"窗口";
    NSMutableArray<NSString *> *details = [NSMutableArray array];
    if (bundleId) [details addObject:bundleId];
    if ([windowInfo[@"minimized"] boolValue]) [details addObject:@"已最小化"];
    if ([windowInfo[@"running"] boolValue]) [details addObject:@"运行中"];
    cell.detailTextLabel.text = [details componentsJoinedByString:@" · "];
    cell.imageView.image = [UIImage systemImageNamed:@"macwindow"];

    UIStackView *buttons = [UIStackView new];
    buttons.axis = UILayoutConstraintAxisHorizontal;
    buttons.spacing = 8;
    UIButton *front = [UIButton buttonWithType:UIButtonTypeSystem];
    [front setTitle:@"调前台" forState:UIControlStateNormal];
    front.titleLabel.font = [UIFont systemFontOfSize:13];
    front.enabled = bundleId.length > 0 &&
        [self bridgeResponds:@selector(bringWindowToFrontWithBundleId:)];
    front.alpha = front.enabled ? 1.0 : 0.38;
    objc_setAssociatedObject(front, &kLSFBAssocBundleId, bundleId, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [front addTarget:self action:@selector(actionBringWindowToFront:)
     forControlEvents:UIControlEventTouchUpInside];
    [buttons addArrangedSubview:front];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:13];
    close.tintColor = UIColor.systemRedColor;
    close.enabled = bundleId.length > 0 &&
        [self bridgeResponds:@selector(closeWindowWithBundleId:)];
    close.alpha = close.enabled ? 1.0 : 0.38;
    objc_setAssociatedObject(close, &kLSFBAssocBundleId, bundleId, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [close addTarget:self action:@selector(actionCloseWindow:)
     forControlEvents:UIControlEventTouchUpInside];
    [buttons addArrangedSubview:close];

    buttons.frame = CGRectMake(0, 0, 118, 36);
    cell.accessoryView = buttons;
    return cell;
}

- (void)actionBringWindowToFront:(UIButton *)button {
    NSString *bundleId = objc_getAssociatedObject(button, &kLSFBAssocBundleId);
    [self collapse];
    if (bundleId.length && [self bridgeResponds:@selector(bringWindowToFrontWithBundleId:)]) {
        [self.bridge bringWindowToFrontWithBundleId:bundleId];
        LSFBLog(@"动作: 窗口调前台 %@", bundleId);
    }
}

- (void)actionCloseWindow:(UIButton *)button {
    NSString *bundleId = objc_getAssociatedObject(button, &kLSFBAssocBundleId);
    if (bundleId.length && [self bridgeResponds:@selector(closeWindowWithBundleId:)]) {
        [self.bridge closeWindowWithBundleId:bundleId];
        LSFBLog(@"动作: 关闭窗口 %@", bundleId);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self refreshBridgeData];
            if (self.state == LSFBStateMenu) [self.tableView reloadData];
        });
    }
}

/// 客人行：图标/名称/Bundle ID/运行点/收藏星，点击启动
- (UITableViewCell *)guestCellForRow:(NSInteger)row {
    NSArray<NSDictionary *> *guests = [self filteredGuests];
    if (![self bridgeResponds:@selector(guestApps)]) {
        return [self unavailableCellWithTitle:@"客人列表" detail:@"不可用（本体未提供）"];
    }
    if (guests.count == 0) {
        return [self unavailableCellWithTitle:
            self.searchText.length || self.favoritesOnly ? @"无匹配客人" : @"暂无客人应用"
                                       detail:nil];
    }
    NSDictionary *guest = guests[row];
    UITableViewCell *cell = [self baseCell];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.text = guest[@"name"] ?: guest[@"bundleId"] ?: @"未命名";
    cell.detailTextLabel.text = guest[@"bundleId"];
    NSString *iconPath = guest[@"iconPath"];
    UIImage *icon = iconPath.length ? [UIImage imageWithContentsOfFile:iconPath] : nil;
    if (icon) {
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(40, 40), NO, 0);
        [icon drawInRect:CGRectMake(0, 0, 40, 40)];
        icon = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    }
    cell.imageView.image = icon ?: [UIImage systemImageNamed:@"app.fill"];
    cell.imageView.layer.cornerRadius = 8;
    cell.imageView.clipsToBounds = YES;

    NSMutableArray<UIView *> *badges = [NSMutableArray array];
    if ([guest[@"running"] boolValue]) {
        UILabel *running = [UILabel new];
        running.text = @"● 运行中";
        running.font = [UIFont systemFontOfSize:11];
        running.textColor = [UIColor colorWithRed:0.20 green:0.78 blue:0.35 alpha:1];
        [badges addObject:running];
    }
    if ([guest[@"favorite"] boolValue]) {
        UIImageView *star = [[UIImageView alloc]
            initWithImage:[UIImage systemImageNamed:@"star.fill"]];
        star.tintColor = UIColor.systemOrangeColor;
        [badges addObject:star];
    }
    if (badges.count) {
        UIStackView *stack = [UIStackView new];
        stack.axis = UILayoutConstraintAxisHorizontal;
        stack.spacing = 6;
        stack.alignment = UIStackViewAlignmentCenter;
        for (UIView *badge in badges) [stack addArrangedSubview:badge];
        stack.frame = CGRectMake(0, 0, [guest[@"running"] boolValue] ? 84 : 24, 24);
        cell.accessoryView = stack;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 3) return;
    NSArray<NSDictionary *> *guests = [self filteredGuests];
    if (indexPath.row >= (NSInteger)guests.count) return;
    NSString *bundleId = guests[indexPath.row][@"bundleId"];
    [self collapse];
    if (bundleId.length && [self bridgeResponds:@selector(launchGuestWithBundleId:)]) {
        [self.bridge launchGuestWithBundleId:bundleId];
        LSFBLog(@"动作: 启动客人 %@", bundleId);
    } else {
        LSFBLog(@"动作: 启动客人不可用 bundleId=%@", bundleId);
    }
}

#pragma mark 设置面板（长按悬浮球；尺寸/透明度/圆角/背景色/图标/模糊/阴影…）

- (UILabel *)settingsLabel:(NSString *)text frame:(CGRect)frame {
    UILabel *label = [UILabel new];
    label.text = text;
    label.font = [UIFont systemFontOfSize:15];
    label.frame = frame;
    return label;
}

- (UIView *)settingsCardWithY:(CGFloat *)y width:(CGFloat)width height:(CGFloat)height {
    UIView *card = [UIView new];
    card.backgroundColor = [UIColor.secondarySystemGroupedBackgroundColor
                            colorWithAlphaComponent:0.72];
    card.layer.cornerRadius = 16;
    card.frame = CGRectMake(16, *y, width - 32, height);
    *y += height + 14;
    return card;
}

- (void)addSliderRowTo:(UIView *)card y:(CGFloat)rowY title:(NSString *)title
                   key:(NSString *)key min:(float)min max:(float)max
                format:(NSString *)format {
    CGFloat width = card.bounds.size.width;
    [card addSubview:[self settingsLabel:title frame:CGRectMake(16, rowY, 76, 24)]];
    UILabel *value = [UILabel new];
    value.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightRegular];
    value.textColor = UIColor.secondaryLabelColor;
    value.textAlignment = NSTextAlignmentRight;
    value.frame = CGRectMake(width - 76, rowY, 60, 24);
    value.text = [NSString stringWithFormat:format, LSFBSettingFloat(key)];
    value.tag = 100;
    [card addSubview:value];
    UISlider *slider = [UISlider new];
    slider.minimumValue = min;
    slider.maximumValue = max;
    slider.value = LSFBSettingFloat(key);
    slider.frame = CGRectMake(16, rowY + 26, width - 32, 28);
    objc_setAssociatedObject(slider, &kLSFBAssocKey, key, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(slider, &kLSFBAssocFormat, format, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(slider, &kLSFBAssocValueLabel, value, OBJC_ASSOCIATION_ASSIGN);
    [slider addTarget:self action:@selector(settingsSliderChanged:)
     forControlEvents:UIControlEventValueChanged];
    [card addSubview:slider];
}

- (void)addSwitchRowTo:(UIView *)card y:(CGFloat)rowY title:(NSString *)title
                   key:(NSString *)key {
    CGFloat width = card.bounds.size.width;
    [card addSubview:[self settingsLabel:title frame:CGRectMake(16, rowY, width - 90, 30)]];
    UISwitch *toggle = [UISwitch new];
    toggle.on = LSFBSettingBool(key);
    toggle.frame = CGRectMake(width - 67, rowY, 51, 31);
    objc_setAssociatedObject(toggle, &kLSFBAssocKey, key, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [toggle addTarget:self action:@selector(settingsSwitchChanged:)
     forControlEvents:UIControlEventValueChanged];
    [card addSubview:toggle];
}

- (void)buildSettingsPanel {
    CGPoint savedOffset = self.settingsScrollView.contentOffset;
    for (UIView *subview in [self.settingsScrollView.subviews copy]) {
        [subview removeFromSuperview];
    }
    CGFloat width = self.panelView.bounds.size.width;
    CGFloat y = 16;

    // 标题 + 完成
    UILabel *title = [UILabel new];
    title.text = @"悬浮球设置";
    title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    title.frame = CGRectMake(20, y, 200, 28);
    [self.settingsScrollView addSubview:title];
    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    [done setTitle:@"完成" forState:UIControlStateNormal];
    done.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    done.frame = CGRectMake(width - 76, y, 56, 28);
    [done addTarget:self action:@selector(actionSettingsDone)
   forControlEvents:UIControlEventTouchUpInside];
    [self.settingsScrollView addSubview:done];
    y += 40;

    // 实时预览
    UIView *previewCard = [self settingsCardWithY:&y width:width height:104];
    self.previewBubble = [[LSFBBubbleView alloc] initWithFrame:CGRectZero];
    [previewCard addSubview:self.previewBubble];
    [self.settingsScrollView addSubview:previewCard];
    [self layoutPreviewBubbleInCard:previewCard];

    // 外观滑杆
    UIView *appearance = [self settingsCardWithY:&y width:width height:56 * 4 + 12];
    [self addSliderRowTo:appearance y:8 title:@"尺寸" key:kLSFBKeySize
                     min:44 max:80 format:@"%.0f"];
    [self addSliderRowTo:appearance y:64 title:@"透明度" key:kLSFBKeyOpacity
                     min:0.35 max:1.0 format:@"%.2f"];
    [self addSliderRowTo:appearance y:120 title:@"圆角" key:kLSFBKeyCornerRatio
                     min:0 max:0.5 format:@"%.2f"];
    [self addSliderRowTo:appearance y:176 title:@"阴影强度" key:kLSFBKeyShadowStrength
                     min:0 max:1.0 format:@"%.2f"];
    [self.settingsScrollView addSubview:appearance];

    // 背景色
    UIView *colorCard = [self settingsCardWithY:&y width:width height:92];
    [colorCard addSubview:[self settingsLabel:@"背景色" frame:CGRectMake(16, 10, 120, 24)]];
    NSArray<UIColor *> *presets = LSFBColorPresets();
    CGFloat swatch = 34, gap = 10;
    CGFloat totalWidth = presets.count * swatch + (presets.count - 1) * gap;
    CGFloat startX = (colorCard.bounds.size.width - totalWidth) / 2;
    for (NSInteger i = 0; i < (NSInteger)presets.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.frame = CGRectMake(startX + i * (swatch + gap), 44, swatch, swatch);
        button.layer.cornerRadius = swatch / 2;
        button.tag = i;
        if (i == 0) {
            button.backgroundColor = UIColor.secondarySystemBackgroundColor;
            [button setTitle:@"系统" forState:UIControlStateNormal];
            [button setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
            button.titleLabel.font = [UIFont systemFontOfSize:10];
        } else {
            button.backgroundColor = presets[i];
        }
        BOOL selected = LSFBSettingInt(kLSFBKeyColorIndex) == i;
        button.layer.borderWidth = selected ? 3 : 0.5;
        button.layer.borderColor = (selected ? UIColor.systemBlueColor
                                             : UIColor.separatorColor).CGColor;
        [button addTarget:self action:@selector(settingsColorChosen:)
         forControlEvents:UIControlEventTouchUpInside];
        [colorCard addSubview:button];
    }
    [self.settingsScrollView addSubview:colorCard];

    // 图标
    UIView *iconCard = [self settingsCardWithY:&y width:width height:92];
    [iconCard addSubview:[self settingsLabel:@"图标" frame:CGRectMake(16, 10, 120, 24)]];
    NSArray<NSString *> *symbols = LSFBIconSymbols();
    CGFloat iconSide = 40;
    CGFloat iconsWidth = symbols.count * iconSide + (symbols.count - 1) * gap;
    CGFloat iconStartX = (iconCard.bounds.size.width - iconsWidth) / 2;
    for (NSInteger i = 0; i < (NSInteger)symbols.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame = CGRectMake(iconStartX + i * (iconSide + gap), 42, iconSide, iconSide);
        [button setImage:[UIImage systemImageNamed:symbols[i]
                                 withConfiguration:[UIImageSymbolConfiguration
                                     configurationWithPointSize:20]] forState:UIControlStateNormal];
        button.tag = i;
        button.tintColor = UIColor.labelColor;
        BOOL selected = LSFBSettingInt(kLSFBKeyIconIndex) == i;
        button.backgroundColor = selected
            ? [UIColor.systemBlueColor colorWithAlphaComponent:0.18]
            : [UIColor.tertiarySystemFillColor colorWithAlphaComponent:0.6];
        button.layer.cornerRadius = 12;
        [button addTarget:self action:@selector(settingsIconChosen:)
         forControlEvents:UIControlEventTouchUpInside];
        [iconCard addSubview:button];
    }
    [self.settingsScrollView addSubview:iconCard];

    // 开关
    UIView *switchCard = [self settingsCardWithY:&y width:width height:44 * 4 + 12];
    [self addSwitchRowTo:switchCard y:8 title:@"模糊（玻璃）" key:kLSFBKeyBlur];
    [self addSwitchRowTo:switchCard y:52 title:@"阴影" key:kLSFBKeyShadow];
    [self addSwitchRowTo:switchCard y:96 title:@"边缘吸附" key:kLSFBKeyEdgeSnap];
    [self addSwitchRowTo:switchCard y:140 title:@"替代 Dock 把手" key:kLSFBKeyReplaceDock];
    [self.settingsScrollView addSubview:switchCard];
    if (![self bridgeResponds:@selector(setDockHandleHidden:)]) {
        UILabel *note = [UILabel new];
        note.text = @"替代 Dock 把手需本体桥接支持，当前不可用";
        note.font = [UIFont systemFontOfSize:12];
        note.textColor = UIColor.tertiaryLabelColor;
        note.frame = CGRectMake(32, y - 8, width - 64, 18);
        [self.settingsScrollView addSubview:note];
        y += 16;
    }

    // 双击动作
    UIView *doubleTapCard = [self settingsCardWithY:&y width:width height:92];
    [doubleTapCard addSubview:[self settingsLabel:@"双击动作" frame:CGRectMake(16, 10, 120, 24)]];
    UISegmentedControl *segmented = [[UISegmentedControl alloc]
        initWithItems:@[@"回首页", @"展开菜单", @"无"]];
    segmented.selectedSegmentIndex = LSFBSettingInt(kLSFBKeyDoubleTap);
    segmented.frame = CGRectMake(16, 44, doubleTapCard.bounds.size.width - 32, 34);
    [segmented addTarget:self action:@selector(settingsDoubleTapChanged:)
        forControlEvents:UIControlEventValueChanged];
    [doubleTapCard addSubview:segmented];
    [self.settingsScrollView addSubview:doubleTapCard];

    // 位置/默认
    UIView *miscCard = [self settingsCardWithY:&y width:width height:100];
    UIButton *resetPosition = [UIButton buttonWithType:UIButtonTypeSystem];
    [resetPosition setTitle:@"重置位置" forState:UIControlStateNormal];
    resetPosition.frame = CGRectMake(16, 8, miscCard.bounds.size.width - 32, 40);
    resetPosition.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [resetPosition addTarget:self action:@selector(actionResetPosition)
            forControlEvents:UIControlEventTouchUpInside];
    [miscCard addSubview:resetPosition];
    UIButton *resetDefaults = [UIButton buttonWithType:UIButtonTypeSystem];
    [resetDefaults setTitle:@"恢复默认外观" forState:UIControlStateNormal];
    resetDefaults.tintColor = UIColor.systemRedColor;
    resetDefaults.frame = CGRectMake(16, 52, miscCard.bounds.size.width - 32, 40);
    resetDefaults.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    [resetDefaults addTarget:self action:@selector(actionResetDefaults)
            forControlEvents:UIControlEventTouchUpInside];
    [miscCard addSubview:resetDefaults];
    [self.settingsScrollView addSubview:miscCard];

    UILabel *hint = [UILabel new];
    hint.text = @"单击展开菜单 · 拖动移动并吸附边缘 · 长按打开本设置\n位置按横屏/竖屏分别记忆";
    hint.font = [UIFont systemFontOfSize:12];
    hint.textColor = UIColor.secondaryLabelColor;
    hint.numberOfLines = 2;
    hint.textAlignment = NSTextAlignmentCenter;
    hint.frame = CGRectMake(20, y, width - 40, 36);
    [self.settingsScrollView addSubview:hint];
    y += 48;

    self.settingsScrollView.contentSize = CGSizeMake(width, y);
    CGFloat maxOffsetY = MAX(y - self.settingsScrollView.bounds.size.height, 0);
    self.settingsScrollView.contentOffset =
        CGPointMake(0, MIN(savedOffset.y, maxOffsetY));
}

- (void)layoutPreviewBubbleInCard:(UIView *)card {
    CGFloat size = LSFBSettingFloat(kLSFBKeySize);
    self.previewBubble.frame = CGRectMake((card.bounds.size.width - size) / 2,
                                          (card.bounds.size.height - size) / 2,
                                          size, size);
    [self.previewBubble applyAppearance];
}

- (void)refreshAppearance {
    [self.bubbleView applyAppearance];
    if (self.previewBubble.superview) {
        [self layoutPreviewBubbleInCard:self.previewBubble.superview];
    }
    [self applyPanelAppearance];
}

- (void)settingsSliderChanged:(UISlider *)slider {
    NSString *key = objc_getAssociatedObject(slider, &kLSFBAssocKey);
    NSString *format = objc_getAssociatedObject(slider, &kLSFBAssocFormat);
    UILabel *value = objc_getAssociatedObject(slider, &kLSFBAssocValueLabel);
    LSFBSetSetting(@(slider.value), key);
    value.text = [NSString stringWithFormat:format, slider.value];
    [self refreshAppearance];
}

- (void)settingsSwitchChanged:(UISwitch *)toggle {
    NSString *key = objc_getAssociatedObject(toggle, &kLSFBAssocKey);
    LSFBSetSetting(@(toggle.on), key);
    if ([key isEqualToString:kLSFBKeyReplaceDock]) [self applyDockReplacement];
    [self refreshAppearance];
    LSFBLog(@"设置: %@=%d", key, toggle.on);
}

- (void)settingsColorChosen:(UIButton *)button {
    LSFBSetSetting(@(button.tag), kLSFBKeyColorIndex);
    [self refreshAppearance];
    [self buildSettingsPanel]; // 刷新选中描边
}

- (void)settingsIconChosen:(UIButton *)button {
    LSFBSetSetting(@(button.tag), kLSFBKeyIconIndex);
    [self refreshAppearance];
    [self buildSettingsPanel];
}

- (void)settingsDoubleTapChanged:(UISegmentedControl *)segmented {
    LSFBSetSetting(@(segmented.selectedSegmentIndex), kLSFBKeyDoubleTap);
    [self refreshTapDependency];
    LSFBLog(@"设置: 双击动作=%ld", (long)segmented.selectedSegmentIndex);
}

- (void)actionSettingsDone {
    [self collapse];
}

- (void)actionResetPosition {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    for (NSString *key in @[@"LSFloatingBubble.posX.portrait", @"LSFloatingBubble.posY.portrait",
                            @"LSFloatingBubble.posX.landscape", @"LSFloatingBubble.posY.landscape"]) {
        [defaults removeObjectForKey:key];
    }
    self.bubbleCenter = [self storedCenter];
    LSFBLog(@"设置: 位置已重置");
}

- (void)actionResetDefaults {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    for (NSString *key in @[kLSFBKeySize, kLSFBKeyOpacity, kLSFBKeyCornerRatio,
                            kLSFBKeyColorIndex, kLSFBKeyIconIndex, kLSFBKeyBlur,
                            kLSFBKeyShadow, kLSFBKeyShadowStrength, kLSFBKeyEdgeSnap,
                            kLSFBKeyDoubleTap]) {
        [defaults removeObjectForKey:key];
    }
    [self refreshTapDependency];
    [self refreshAppearance];
    [self buildSettingsPanel];
    LSFBLog(@"设置: 已恢复默认外观（替代 Dock 开关保留）");
}

#pragma mark 生命周期：启动 / 前后台 / 方向 / 桥接通知

- (void)start {
    if (self.started) { [self reattach]; return; }
    self.started = YES;
    [self resolveBridge];
    if (![self ensureWindow]) {
        // scene 未就绪：延迟重试（冷启动窗口未挂载），有界防日志刷屏；
        // 超限后等回前台通知再重挂
        if (++self.startRetryCount > 20) {
            LSFBLog(@"启动: scene 长时间未就绪，停止重试，等回前台重挂");
            self.started = NO;
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!self.window) {
                self.started = NO;
                [self start];
            }
        });
        return;
    }
    self.startRetryCount = 0;
    [self setWindowHidden:NO];
    [self applyDockReplacement];
    [self refreshBridgeData];
    LSFBLog(@"已启动: bridge=%@ viaBridgeWindow=%d", self.bridge ? @"有" : @"无（降级）",
            self.usingBridgeWindow);
}

- (void)handleDidEnterBackground {
    self.appInBackground = YES;
    [self collapse];
    [self setWindowHidden:YES];
    LSFBLog(@"后台: 悬浮球已隐藏");
}

- (void)handleWillEnterForeground {
    self.appInBackground = NO;
    [self reattach];
    LSFBLog(@"回前台: 已重挂");
}

- (void)handleGuestDidChange:(NSNotification *)note {
    [self refreshBridgeData];
    if (self.state == LSFBStateMenu) [self.tableView reloadData];
}

- (void)handleHostDidBecomeActive:(NSNotification *)note {
    self.appInBackground = NO;
    [self reattach];
}

- (void)handleOrientationChange {
    // 旋转后屏幕尺寸变化：按新方向归一化位置恢复（延迟等 scene 尺寸稳定）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!self.window || self.appInBackground) return;
        if (self.state == LSFBStateCollapsed) {
            self.bubbleCenter = [self storedCenter];
        }
        [self applyWindowFrameForState:self.state animated:YES];
        if (self.state == LSFBStateSettings) [self buildSettingsPanel];
        if (self.state == LSFBStateMenu) [self.tableView reloadData];
    });
}

@end

#pragma mark - 入口

__attribute__((constructor))
static void LSFloatingBubbleInit(void) {
    if (!LSFBIsHostProcess()) return; // 客人进程不动作
    LSFBRegisterDefaults();
    LSFloatingBubbleController *controller = [LSFloatingBubbleController shared];
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:controller selector:@selector(handleWillEnterForeground)
                   name:UIApplicationWillEnterForegroundNotification object:nil];
    [center addObserver:controller selector:@selector(handleDidEnterBackground)
                   name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:controller selector:@selector(handleHostDidBecomeActive:)
                   name:UIApplicationDidBecomeActiveNotification object:nil];
    [center addObserver:controller selector:@selector(handleGuestDidChange:)
                   name:kLSFBGuestDidChangeNotification object:nil];
    [center addObserver:controller selector:@selector(handleHostDidBecomeActive:)
                   name:kLSFBHostDidBecomeActiveNotification object:nil];
    [center addObserver:controller selector:@selector(handleOrientationChange)
                   name:UIDeviceOrientationDidChangeNotification object:nil];
    [UIDevice.currentDevice beginGeneratingDeviceOrientationNotifications];
    // 冷启动等宿主窗口/scene 就绪再挂球
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [controller start]; });
    LSFBLog(@"已加载（宿主进程），0.8s 后启动悬浮球");
}
