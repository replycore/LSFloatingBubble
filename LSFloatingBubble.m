// LSFloatingBubble — LiveStore 悬浮球模块
// 宿主进程注入（开发者设置「向 LiveStore 自身加载模块」），客人进程不动作。
// 运行时反射查找本体桥接类 LSFloatingHostBridge（与本体并行开发，接口见下方
// 协议约定，全部 respondsToSelector 守卫）；旧版 LiveStore 无桥接时降级为
// 自建窗口只显示悬浮球与设置，菜单内桥接功能置灰标注不可用，不崩。
// 诊断日志：Documents/LSFloatingBubble.log
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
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
- (void)setFloatingIslandHidden:(BOOL)hidden; // 禁用本体悬浮岛（把手+扇形+表面）
- (BOOL)isFloatingIslandHidden;
// 替代现有 UI/功能（多任务/JIT/回环/续签/安装）
- (NSDictionary *)jitStatus;
- (void)setJITEnabled:(BOOL)enabled;
- (NSDictionary *)loopbackStatus;
- (void)setLoopbackEnabled:(BOOL)enabled;
- (NSArray<NSDictionary *> *)multitaskWindows; // bundleId/name/title/minimized/running
- (void)bringWindowToFrontWithBundleId:(NSString *)bundleId;
- (void)closeWindowWithBundleId:(NSString *)bundleId;
- (void)minimizeAllWindows;
- (NSArray<NSDictionary *> *)multitaskWindowSnapshotsWithMaxWidth:(double)maxWidth;
- (NSDictionary *)tweakAssignments;
- (NSArray<NSString *> *)availableTweaks;
- (void)setTweakAssignmentForBundleId:(NSString *)bundleId tweakNames:(NSArray<NSString *> *)names;
- (void)triggerRenewal;
- (NSDictionary *)renewalStatus;
- (void)openInstall;
- (void)openSettings;
- (NSArray<NSDictionary *> *)pluginExtensionItemsWithKind:(NSString *)kind;
- (NSDictionary *)invokePluginExtensionItemWithModuleId:(NSString *)moduleId itemId:(NSString *)itemId; // 若本体提供则优先于 livestore://settings 深链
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
static NSString *const kLSFBKeySortMode = @"LSFloatingBubble.sortMode"; // 0 收藏优先 1 名称 2 最近使用
static NSString *const kLSFBKeyRecentGuests = @"LSFloatingBubble.recentGuests";
static NSString *const kLSFBKeyLocalFavorites = @"LSFloatingBubble.localFavorites";
static NSString *const kLSFBKeyLocalUnfavorites = @"LSFloatingBubble.localUnfavorites";
static NSString *const kLSFBKeyBorder = @"LSFloatingBubble.borderEnabled";
static NSString *const kLSFBKeyBorderWidth = @"LSFloatingBubble.borderWidth";
static NSString *const kLSFBKeyAnimationStyle = @"LSFloatingBubble.animationStyle"; // 0 缩放 1 淡入 2 滑入
static NSString *const kLSFBKeyIdleHalfHide = @"LSFloatingBubble.idleHalfHideEnabled";
static NSString *const kLSFBKeyUseCustomIcon = @"LSFloatingBubble.useCustomIcon";
// 原版对照补齐
static NSString *const kLSFBKeyAppearanceMode = @"LSFloatingBubble.appearanceMode"; //0跟随1日间2夜间
static NSString *const kLSFBKeyDayColor = @"LSFloatingBubble.dayColorIndex";
static NSString *const kLSFBKeyNightColor = @"LSFloatingBubble.nightColorIndex";
static NSString *const kLSFBKeyShape = @"LSFloatingBubble.shape"; //0圆1胶囊2水滴
static NSString *const kLSFBKeyBreathing = @"LSFloatingBubble.breathingGlow";
static NSString *const kLSFBKeyGlowColor = @"LSFloatingBubble.glowColorIndex";
static NSString *const kLSFBKeyCompact = @"LSFloatingBubble.compactMode";
static NSString *const kLSFBKeyIconBase = @"LSFloatingBubble.iconGlassBase";
static NSString *const kLSFBKeyMenuIconSize = @"LSFloatingBubble.menuIconSize";
static NSString *const kLSFBKeyPopAnim = @"LSFloatingBubble.popAnimation"; //0逐个1一起2关
static NSString *const kLSFBKeyGlassMaterial = @"LSFloatingBubble.glassMaterial"; //0标准1透明
static NSString *const kLSFBKeySnapDuration = @"LSFloatingBubble.snapDuration";
static NSString *const kLSFBKeySnapDamping = @"LSFloatingBubble.snapDamping";
static NSString *const kLSFBKeyIdleDelay = @"LSFloatingBubble.idleFadeDelay";
static NSString *const kLSFBKeyIdleAlpha = @"LSFloatingBubble.idleFadeAlpha";
static NSString *const kLSFBKeyHaptics = @"LSFloatingBubble.haptics";
static NSString *const kLSFBKeyConfirmSwitch = @"LSFloatingBubble.confirmSwitch";
static NSString *const kLSFBKeyShowRestart = @"LSFloatingBubble.showRestart";
static NSString *const kLSFBKeyHideLandscape = @"LSFloatingBubble.hideLandscape";
static NSString *const kLSFBKeyKeepAwake = @"LSFloatingBubble.keepScreenAwake";
static NSString *const kLSFBKeyKeepAlive = @"LSFloatingBubble.keepAlive";
static NSString *const kLSFBKeyKeepAliveMinutes = @"LSFloatingBubble.keepAliveMinutes";
static NSString *const kLSFBKeyAudioGuard = @"LSFloatingBubble.audioGuard";
static NSString *const kLSFBKeyLongPressDuration = @"LSFloatingBubble.longPressDuration";
static NSString *const kLSFBKeySwipeOpen = @"LSFloatingBubble.swipeOpenDrawer";
static NSString *const kLSFBKeyWheelCount = @"LSFloatingBubble.wheelItemCount";
static NSString *const kLSFBKeyWheelSecond = @"LSFloatingBubble.wheelSecondRing";
static NSString *const kLSFBKeyWheelDim = @"LSFloatingBubble.wheelDim";
static NSString *const kLSFBKeyAutoLaunchLast = @"LSFloatingBubble.autoLaunchLast";
static NSString *const kLSFBKeyLastPage = @"LSFloatingBubble.launchLastPage";
static NSString *const kLSFBKeyHiddenGuests = @"LSFloatingBubble.hiddenGuests";
static NSString *const kLSFBKeyShowHidden = @"LSFloatingBubble.showHiddenGuests";
static NSString *const kLSFBKeyGuestOrder = @"LSFloatingBubble.guestOrder";
static NSString *const kLSFBKeyPerApp = @"LSFloatingBubble.perAppSettings";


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
        kLSFBKeyReplaceDock: @YES, // 默认禁用本体悬浮岛，避免与悬浮球重复显示
        kLSFBKeySortMode: @0,
        kLSFBKeyBorder: @YES,
        kLSFBKeyBorderWidth: @0.5,
        kLSFBKeyAnimationStyle: @0,
        kLSFBKeyIdleHalfHide: @NO,
        kLSFBKeyUseCustomIcon: @NO,
        kLSFBKeyAppearanceMode: @0, kLSFBKeyDayColor: @0, kLSFBKeyNightColor: @0,
        kLSFBKeyShape: @0, kLSFBKeyBreathing: @NO, kLSFBKeyGlowColor: @1,
        kLSFBKeyCompact: @NO, kLSFBKeyIconBase: @YES, kLSFBKeyMenuIconSize: @40.0,
        kLSFBKeyPopAnim: @0, kLSFBKeyGlassMaterial: @0,
        kLSFBKeySnapDuration: @0.32, kLSFBKeySnapDamping: @0.82,
        kLSFBKeyIdleDelay: @4.0, kLSFBKeyIdleAlpha: @0.45,
        kLSFBKeyHaptics: @YES, kLSFBKeyConfirmSwitch: @NO, kLSFBKeyShowRestart: @YES,
        kLSFBKeyHideLandscape: @NO, kLSFBKeyKeepAwake: @NO,
        kLSFBKeyKeepAlive: @NO, kLSFBKeyKeepAliveMinutes: @30.0, kLSFBKeyAudioGuard: @YES,
        kLSFBKeyLongPressDuration: @0.5, kLSFBKeySwipeOpen: @YES,
        kLSFBKeyWheelCount: @8.0, kLSFBKeyWheelSecond: @YES, kLSFBKeyWheelDim: @0.35,
        kLSFBKeyAutoLaunchLast: @NO, kLSFBKeyLastPage: @NO, kLSFBKeyShowHidden: @NO,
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

static NSString *LSFBCustomIconPath(void) {
    return [LSFBDocumentsDir() stringByAppendingPathComponent:@"LSFloatingBubbleIcon.png"];
}
static UIImage *LSFBCustomIconImage(void) {
    if (!LSFBSettingBool(kLSFBKeyUseCustomIcon)) return nil;
    return [UIImage imageWithContentsOfFile:LSFBCustomIconPath()];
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

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    return CGRectContainsPoint(CGRectInset(self.bounds, -12, -12), point);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.blurView.frame = self.bounds;
    self.tintView.frame = self.bounds;
    if (LSFBCustomIconImage()) {
        self.iconView.frame = self.bounds;
        self.iconView.contentMode = UIViewContentModeScaleAspectFill;
        self.iconView.clipsToBounds = YES;
        self.iconView.layer.cornerRadius =
            LSFBSettingFloat(kLSFBKeySize) * LSFBSettingFloat(kLSFBKeyCornerRatio);
    } else {
        CGFloat iconSide = MIN(self.bounds.size.width, self.bounds.size.height) * 0.48;
        self.iconView.frame = CGRectMake((self.bounds.size.width - iconSide) / 2,
                                         (self.bounds.size.height - iconSide) / 2,
                                         iconSide, iconSide);
        self.iconView.contentMode = UIViewContentModeScaleAspectFit;
        self.iconView.clipsToBounds = NO;
        self.iconView.layer.cornerRadius = 0;
    }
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
    NSInteger shape = LSFBSettingInt(kLSFBKeyShape);
    if (shape == 1) corner = size * 0.32;       // 胶囊
    if (shape == 2) corner = size * 0.5;        // 水滴（近圆+呼吸光晕）
    self.alpha = LSFBSettingFloat(kLSFBKeyOpacity);
    // 发光呼吸灯
    [self.layer removeAnimationForKey:@"lsfbBreathing"];
    if (LSFBSettingBool(kLSFBKeyBreathing)) {
        NSArray<UIColor *> *presets2 = LSFBColorPresets();
        NSInteger gi = MIN(MAX(LSFBSettingInt(kLSFBKeyGlowColor), 1), (NSInteger)presets2.count - 1);
        self.layer.shadowColor = presets2[gi].CGColor;
        CABasicAnimation *anim = [CABasicAnimation animationWithKeyPath:@"shadowOpacity"];
        anim.fromValue = @0.15; anim.toValue = @0.85;
        anim.duration = 1.1; anim.autoreverses = YES;
        anim.repeatCount = HUGE_VALF;
        self.layer.shadowRadius = 14;
        [self.layer addAnimation:anim forKey:@"lsfbBreathing"];
    }
    self.layer.cornerRadius = corner;
    self.blurView.layer.cornerRadius = corner;
    self.tintView.layer.cornerRadius = corner;
    self.blurView.hidden = !LSFBSettingBool(kLSFBKeyBlur);

    NSInteger colorIndex = LSFBSettingInt(kLSFBKeyColorIndex);
    // 日间/夜间分别配色（原版自定义主题）
    NSInteger mode = LSFBSettingInt(kLSFBKeyAppearanceMode);
    BOOL dark = (mode == 2) || (mode == 0 && self.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    NSInteger themed = LSFBSettingInt(dark ? kLSFBKeyNightColor : kLSFBKeyDayColor);
    if (themed > 0) colorIndex = themed;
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
    // 描边开关+宽度可调
    self.layer.borderWidth = LSFBSettingBool(kLSFBKeyBorder)
        ? LSFBSettingFloat(kLSFBKeyBorderWidth) : 0;
    self.layer.borderColor = [UIColor.separatorColor colorWithAlphaComponent:0.6].CGColor;

    if (LSFBSettingBool(kLSFBKeyShadow)) {
        CGFloat strength = LSFBSettingFloat(kLSFBKeyShadowStrength);
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = (float)strength;
        self.layer.shadowRadius = 4 + strength * 14;
        self.layer.shadowOffset = CGSizeMake(0, 2 + strength * 6);
        self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds
                                                           cornerRadius:corner].CGPath;
    } else if (!LSFBSettingBool(kLSFBKeyBreathing)) {
        self.layer.shadowOpacity = 0;
        self.layer.shadowPath = nil;
    }

    NSArray<NSString *> *symbols = LSFBIconSymbols();
    NSInteger iconIndex = LSFBSettingInt(kLSFBKeyIconIndex);
    if (iconIndex < 0 || iconIndex >= (NSInteger)symbols.count) iconIndex = 0;
    UIImageSymbolConfiguration *config =
        [UIImageSymbolConfiguration configurationWithPointSize:size * 0.42
                                                        weight:UIImageSymbolWeightSemibold];
    UIImage *customIcon = LSFBCustomIconImage();
    self.iconView.image = customIcon ?: [UIImage systemImageNamed:symbols[iconIndex]
                                  withConfiguration:config];
    [self setNeedsLayout];
}

@end

/// 容器视图：触摸到达即落日志，判别 hitTest 与手势链哪一环断。
@interface LSFBContainerView : UIView
@end
@implementation LSFBContainerView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    LSFBLog(@"hitTest: point=%@ hit=%@ frame=%@ alpha=%.2f hidden=%d",
            NSStringFromCGPoint(point),
            hit ? NSStringFromClass(hit.class) : @"nil",
            NSStringFromCGRect(self.frame), self.alpha, self.hidden);
    return hit;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    LSFBLog(@"touchesBegan: point=%@",
            NSStringFromCGPoint([touches.anyObject locationInView:self]));
    [super touchesBegan:touches withEvent:event];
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
     UIGestureRecognizerDelegate, UIImagePickerControllerDelegate,
     UINavigationControllerDelegate>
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
@property (nonatomic, strong) NSTimer *idleTimer;
@property (nonatomic, assign) BOOL idleHalfHidden;
@property (nonatomic, strong) UITapGestureRecognizer *outsideTap;
@property (nonatomic, strong) UILongPressGestureRecognizer *longPressGesture;
@property (nonatomic, strong) AVAudioPlayer *keepAlivePlayer;
@property (nonatomic, strong) NSTimer *keepAliveTimer;
@property (nonatomic, strong) UIView *wheelView;
@property (nonatomic, assign) BOOL autoLaunchDone;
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
    self.containerView = [LSFBContainerView new];
    self.containerView.backgroundColor = UIColor.clearColor;
    self.containerView.userInteractionEnabled = YES;
    self.containerView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    self.bubbleView = [[LSFBBubbleView alloc] initWithFrame:CGRectZero];
    self.bubbleView.accessibilityLabel = @"悬浮球";
    self.bubbleView.userInteractionEnabled = YES;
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
    // 长按客人行切换收藏
    UILongPressGestureRecognizer *guestLongPress =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                      action:@selector(handleGuestLongPress:)];
    guestLongPress.minimumPressDuration = 0.45;
    [self.tableView addGestureRecognizer:guestLongPress];

    self.settingsScrollView = [UIScrollView new];
    self.settingsScrollView.hidden = YES;
    self.settingsScrollView.alwaysBounceVertical = YES;
    [self.panelView addSubview:self.settingsScrollView];

    // 点菜单外收起：展开时窗口全屏，面板外点击收起（delegate 过滤面板内触摸）
    self.outsideTap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                              action:@selector(handleOutsideTap:)];
    self.outsideTap.delegate = self;
    self.outsideTap.enabled = NO;
    [self.containerView addGestureRecognizer:self.outsideTap];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldReceiveTouch:(UITouch *)touch {
    CGPoint point = [touch locationInView:self.containerView];
    if (gestureRecognizer == self.outsideTap) {
        return self.state != LSFBStateCollapsed &&
               !CGRectContainsPoint(self.panelView.frame, point);
    }
    // 球手势挂在 container（承接窗口留白区），只认球扩展命中区
    BOOL hit = self.state == LSFBStateCollapsed &&
        CGRectContainsPoint(CGRectInset(self.bubbleView.frame, -12, -12), point);
    LSFBLog(@"触摸: %@ point=%@ bubbleFrame=%@ hit=%d state=%ld",
            NSStringFromClass(gestureRecognizer.class),
            NSStringFromCGPoint(point), NSStringFromCGRect(self.bubbleView.frame),
            hit, (long)self.state);
    return hit;
}

- (void)handleOutsideTap:(UITapGestureRecognizer *)tap {
    [self collapse];
}

- (void)layoutContent {
    if (!self.window || !self.containerView) return;
    CGRect bounds = self.window.bounds;
    self.containerView.frame = bounds;
    CGFloat size = LSFBSettingFloat(kLSFBKeySize);
    self.bubbleView.frame = CGRectMake((bounds.size.width - size) / 2,
                                       (bounds.size.height - size) / 2, size, size);
    CGRect panelFrame;
    if (self.state == LSFBStateCollapsed) {
        panelFrame = CGRectInset(bounds, kLSFBWindowPadding, kLSFBWindowPadding);
    } else {
        // 展开窗口全屏：面板按球心定位（与原窗口定位同口径，减阴影留白）
        CGSize panel = [self panelSizeForState:self.state];
        UIEdgeInsets insets = [self safeInsets];
        CGFloat x = self.bubbleCenter.x - panel.width / 2;
        x = MIN(MAX(x, insets.left + 8), bounds.size.width - insets.right - panel.width - 8);
        CGFloat y = (self.bubbleCenter.y < bounds.size.height / 2)
            ? self.bubbleCenter.y - 4
            : self.bubbleCenter.y + 4 - panel.height;
        y = MIN(MAX(y, insets.top + 8), bounds.size.height - insets.bottom - panel.height - 8);
        panelFrame = CGRectMake(x, y, panel.width, panel.height);
    }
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
    NSInteger mode = LSFBSettingInt(kLSFBKeyAppearanceMode);
    BOOL dark = (mode == 2) || (mode == 0 && self.window.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    // 材质：标准玻璃 / 透明玻璃
    self.panelBlurView.effect = [UIBlurEffect effectWithStyle:
        LSFBSettingInt(kLSFBKeyGlassMaterial) == 1 ? UIBlurEffectStyleSystemUltraThinMaterial
                                                  : UIBlurEffectStyleSystemMaterial];
    NSInteger themed = LSFBSettingInt(dark ? kLSFBKeyNightColor : kLSFBKeyDayColor);
    if (themed > 0) colorIndex = themed;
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
/// 层级诊断：scene 状态 / 窗口显隐 / root 与容器 frame / 同 scene
/// 全部窗口（查上层窗吃触摸）。启动与重挂各落一次。
- (void)logWindowHierarchy:(NSString *)tag {
    UIWindow *w = self.window;
    if (!w) { LSFBLog(@"层级 %@: 无窗口", tag); return; }
    LSFBLog(@"层级 %@: sceneState=%ld window=%@ frame=%@ hidden=%d alpha=%.2f interaction=%d key=%d rootFrame=%@ containerFrame=%@ bubbleFrame=%@",
            tag, (long)w.windowScene.activationState,
            NSStringFromClass(w.class), NSStringFromCGRect(w.frame),
            w.hidden, w.alpha, w.userInteractionEnabled, w.isKeyWindow,
            NSStringFromCGRect(w.rootViewController.view.frame),
            NSStringFromCGRect(self.containerView.frame),
            NSStringFromCGRect(self.bubbleView.frame));
    for (UIWindow *other in w.windowScene.windows) {
        LSFBLog(@"层级 %@: scene窗 %@ level=%.0f frame=%@ hidden=%d alpha=%.2f interaction=%d key=%d",
                tag, NSStringFromClass(other.class), other.windowLevel,
                NSStringFromCGRect(other.frame), other.hidden, other.alpha,
                other.userInteractionEnabled, other.isKeyWindow);
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class])
            LSFBLog(@"层级 %@: scene %@ state=%ld windows=%lu", tag,
                    NSStringFromClass(scene.class),
                    (long)scene.activationState,
                    (unsigned long)((UIWindowScene *)scene).windows.count);
    }
}

- (BOOL)ensureWindow {
    [self resolveBridge];
    if (self.window && self.window.windowScene) {
        // 窗口挂在非活跃 scene（双 WindowGroup 冷启动抢先创建）时
        // 可见但触摸不投递：迁到当前活跃 scene。
        UIWindowScene *active = [self activeWindowScene];
        if (active && self.window.windowScene != active &&
            active.activationState == UISceneActivationStateForegroundActive) {
            LSFBLog(@"窗口: scene 迁移 %ld -> 活跃 scene",
                    (long)self.window.windowScene.activationState);
            self.window.windowScene = active;
            [self applyWindowFrameForState:self.state animated:NO];
        }
        return YES;
    }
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
    window.userInteractionEnabled = YES;
    window.overrideUserInterfaceStyle = UIUserInterfaceStyleUnspecified;
    if (window.windowLevel < UIWindowLevelAlert - 1) {
        window.windowLevel = UIWindowLevelAlert - 1;
    }
    UIViewController *root = [UIViewController new];
    root.view.backgroundColor = UIColor.clearColor;
    root.view.userInteractionEnabled = YES;
    [root.view addSubview:self.containerView];
    window.rootViewController = root;
    // root 替换后钉 frame：隐藏窗换 root 时 UIKit 未必立即把
    // root.view 尺寸对齐窗口，frame 错位会让 hitTest 落空。
    root.view.frame = window.bounds;
    root.view.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.containerView.frame = root.view.bounds;
    self.bubbleCenter = [self storedCenter];
    [self applyWindowFrameForState:self.state animated:NO];
    root.view.frame = window.bounds;
    self.containerView.frame = root.view.bounds;
    [self layoutContent];
    LSFBLog(@"窗口: 已创建 viaBridge=%d level=%.0f frame=%@",
            viaBridge, window.windowLevel, NSStringFromCGRect(window.frame));
    [self logWindowHierarchy:@"创建"];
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
    [self logWindowHierarchy:@"重挂"];
    [self applyDockReplacement];
    [self.bubbleView applyAppearance];
    [self refreshRunningDot];
    [self scheduleIdleHalfHide];
    if (!hadWindow) LSFBLog(@"重挂: 窗口已恢复");
}

- (void)applyDockReplacement {
    BOOL replace = LSFBSettingBool(kLSFBKeyReplaceDock);
    if ([self bridgeResponds:@selector(setFloatingIslandHidden:)]) {
        [self.bridge setFloatingIslandHidden:replace];
        LSFBLog(@"禁用本体悬浮岛: setFloatingIslandHidden=%d", replace);
    } else if ([self bridgeResponds:@selector(setDockHandleHidden:)]) {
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
    // 展开全屏透明窗口承接面板外点击收起；面板定位在 layoutContent
    return [self screenBounds];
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
    self.outsideTap.enabled = expanding;
    [self wakeFromIdle];
    [self setWindowHidden:NO];
    [self applyWindowFrameForState:state animated:NO];
    if (expanding) {
        // 展开动画三档：0 缩放 1 淡入 2 滑入（自球侧）
        NSInteger style = LSFBSettingInt(kLSFBKeyAnimationStyle);
        CGFloat dx = (self.bubbleCenter.x < [self screenBounds].size.width / 2) ? -40 : 40;
        self.panelView.alpha = 0;
        self.panelView.transform = style == 0 ? CGAffineTransformMakeScale(0.85, 0.85)
            : style == 2 ? CGAffineTransformMakeTranslation(dx, 0)
            : CGAffineTransformIdentity;
        [UIView animateWithDuration:0.28 delay:0
             usingSpringWithDamping:0.86 initialSpringVelocity:0.4
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{
            self.panelView.alpha = MAX(LSFBSettingFloat(kLSFBKeyOpacity), 0.85);
            self.panelView.transform = CGAffineTransformIdentity;
        } completion:nil];
    } else {
        [self scheduleIdleHalfHide];
    }
    if (state == LSFBStateMenu) {
        [self.tableView reloadData];
        NSInteger pop = LSFBSettingInt(kLSFBKeyPopAnim);
        if (pop == 0) { // 逐个弹出
            NSArray *cells = [self.tableView visibleCells];
            for (NSInteger i = 0; i < (NSInteger)cells.count; i++) {
                UIView *cell = cells[i];
                cell.alpha = 0;
                cell.transform = CGAffineTransformMakeTranslation(0, 14);
                [UIView animateWithDuration:0.32 delay:i * 0.035
                     usingSpringWithDamping:0.85 initialSpringVelocity:0.4
                                    options:UIViewAnimationOptionCurveEaseOut
                                 animations:^{ cell.alpha = 1; cell.transform = CGAffineTransformIdentity; }
                                 completion:nil];
            }
        }
    }
    if (state == LSFBStateSettings) [self buildSettingsPanel];
    if (expanding) {
        [self.window makeKeyAndVisible];
    } else {
        [self.window endEditing:YES];
        if (self.previousKeyWindow) [self.previousKeyWindow makeKeyWindow];
        [self storeCenter:self.bubbleCenter];
    }
    if (state != LSFBStateCollapsed)
        [[NSUserDefaults standardUserDefaults] setInteger:state forKey:@"LSFloatingBubble.lastState"];
    LSFBLog(@"状态: %ld -> %ld", (long)previous, (long)state);
}

- (void)collapse {
    if (self.state != LSFBStateCollapsed) [self transitionToState:LSFBStateCollapsed];
}

#pragma mark 闲置半隐藏（贴边收一半+变淡，触摸唤醒，位置记忆不变）

- (void)scheduleIdleHalfHide {
    [self.idleTimer invalidate];
    if (!LSFBSettingBool(kLSFBKeyIdleHalfHide) || self.state != LSFBStateCollapsed) return;
    self.idleTimer = [NSTimer scheduledTimerWithTimeInterval:MAX(LSFBSettingFloat(kLSFBKeyIdleDelay),0.5) repeats:NO
                                                       block:^(NSTimer *timer) {
        if (self.state != LSFBStateCollapsed || self.appInBackground) return;
        self.idleHalfHidden = YES;
        CGFloat shift = LSFBSettingFloat(kLSFBKeySize) * 0.38;
        BOOL left = self.bubbleCenter.x < [self screenBounds].size.width / 2;
        CGPoint center = CGPointMake(self.bubbleCenter.x + (left ? -shift : shift),
                                     self.bubbleCenter.y);
        [UIView animateWithDuration:0.35 animations:^{
            self.window.center = center;
            self.bubbleView.alpha = LSFBSettingFloat(kLSFBKeyOpacity) * LSFBSettingFloat(kLSFBKeyIdleAlpha);
        }];
    }];
}

- (void)wakeFromIdle {
    [self.idleTimer invalidate];
    if (!self.idleHalfHidden) return;
    self.idleHalfHidden = NO;
    [UIView animateWithDuration:0.25 animations:^{
        if (self.state == LSFBStateCollapsed) self.window.center = self.bubbleCenter;
        self.bubbleView.alpha = LSFBSettingFloat(kLSFBKeyOpacity);
    }];
}

#pragma mark 手势：拖动吸附 / 单击展开 / 双击可配 / 长按设置

- (void)installGestures {
    UIPanGestureRecognizer *pan =
        [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    pan.delegate = self;
    pan.cancelsTouchesInView = NO;
    pan.delaysTouchesBegan = NO;
    [self.containerView addGestureRecognizer:pan];

    self.singleTap =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleSingleTap:)];
    self.singleTap.numberOfTapsRequired = 1;
    self.singleTap.delegate = self;
    self.singleTap.cancelsTouchesInView = NO;
    self.singleTap.delaysTouchesBegan = NO;
    [self.containerView addGestureRecognizer:self.singleTap];

    self.doubleTap =
        [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDoubleTap:)];
    self.doubleTap.numberOfTapsRequired = 2;
    self.doubleTap.delegate = self;
    self.doubleTap.cancelsTouchesInView = NO;
    [self.containerView addGestureRecognizer:self.doubleTap];

    UILongPressGestureRecognizer *longPress =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                      action:@selector(handleLongPress:)];
    longPress.minimumPressDuration = MAX(LSFBSettingFloat(kLSFBKeyLongPressDuration),0.2);
    longPress.delegate = self;
    longPress.cancelsTouchesInView = NO;
    longPress.delaysTouchesBegan = NO;
    self.longPressGesture = longPress;
    [self.containerView addGestureRecognizer:longPress];
    // 向内快速轻扫打开抽屉（原版手势）
    for (NSNumber *dir in @[@(UISwipeGestureRecognizerDirectionLeft), @(UISwipeGestureRecognizerDirectionRight)]) {
        UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(handleSwipeOpen:)];
        swipe.direction = dir.unsignedIntegerValue;
        [self.containerView addGestureRecognizer:swipe];
    }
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
        [self wakeFromIdle];
        self.panStartWindowCenter = self.bubbleCenter;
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
        [UIView animateWithDuration:MAX(LSFBSettingFloat(kLSFBKeySnapDuration),0.05) delay:0
             usingSpringWithDamping:MIN(MAX(LSFBSettingFloat(kLSFBKeySnapDamping),0.1),1.0) initialSpringVelocity:0.6
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:^{ self.window.center = center; }
                         completion:nil];
        [self storeCenter:center];
        [self scheduleIdleHalfHide];
        LSFBLog(@"拖动结束: 球心=%@ 吸附=%d", NSStringFromCGPoint(center),
                LSFBSettingBool(kLSFBKeyEdgeSnap));
    }
}

- (BOOL)justDragged {
    return [NSDate timeIntervalSinceReferenceDate] - self.lastDragEndTime < 0.25;
}

- (void)handleSingleTap:(UITapGestureRecognizer *)tap {
    if ([self justDragged]) return;
    if (self.idleHalfHidden) { // 半隐藏时首点只唤醒
        [self wakeFromIdle];
        [self scheduleIdleHalfHide];
        return;
    }
    [self hapticTick];
    // 启动上次选择的页面
    if (LSFBSettingBool(kLSFBKeyLastPage) &&
        [[NSUserDefaults standardUserDefaults] integerForKey:@"LSFloatingBubble.lastState"] == LSFBStateSettings) {
        [self transitionToState:LSFBStateSettings];
    } else {
        [self transitionToState:LSFBStateMenu];
    }
}

- (void)hapticTick {
    if (!LSFBSettingBool(kLSFBKeyHaptics)) return;
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
}

- (void)handleSwipeOpen:(UISwipeGestureRecognizer *)swipe {
    if (!LSFBSettingBool(kLSFBKeySwipeOpen) || self.state != LSFBStateCollapsed) return;
    BOOL leftSide = self.bubbleCenter.x < [self screenBounds].size.width / 2;
    // 只认向内扫：左贴边向右、右贴边向左
    if (leftSide && swipe.direction != UISwipeGestureRecognizerDirectionRight) return;
    if (!leftSide && swipe.direction != UISwipeGestureRecognizerDirectionLeft) return;
    [self hapticTick];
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

/// 有效收藏：桥接收藏与本地长按收藏合并，本地取消收藏可覆盖桥接标记
- (BOOL)effectiveFavorite:(NSDictionary *)guest {
    NSString *bundleId = guest[@"bundleId"] ?: @"";
    NSArray *local = [[NSUserDefaults standardUserDefaults] arrayForKey:kLSFBKeyLocalFavorites] ?: @[];
    NSArray *unfav = [[NSUserDefaults standardUserDefaults] arrayForKey:kLSFBKeyLocalUnfavorites] ?: @[];
    if ([unfav containsObject:bundleId]) return NO;
    return [guest[@"favorite"] boolValue] || [local containsObject:bundleId];
}

- (void)toggleFavoriteForGuest:(NSDictionary *)guest {
    NSString *bundleId = guest[@"bundleId"];
    if (!bundleId.length) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableArray *local = [[defaults arrayForKey:kLSFBKeyLocalFavorites] ?: @[] mutableCopy];
    NSMutableArray *unfav = [[defaults arrayForKey:kLSFBKeyLocalUnfavorites] ?: @[] mutableCopy];
    if ([self effectiveFavorite:guest]) {
        [local removeObject:bundleId];
        if ([guest[@"favorite"] boolValue] && ![unfav containsObject:bundleId]) {
            [unfav addObject:bundleId];
        }
    } else {
        [unfav removeObject:bundleId];
        if (![local containsObject:bundleId]) [local addObject:bundleId];
    }
    [defaults setObject:local forKey:kLSFBKeyLocalFavorites];
    [defaults setObject:unfav forKey:kLSFBKeyLocalUnfavorites];
    LSFBLog(@"收藏切换: %@ -> %d", bundleId, [self effectiveFavorite:guest]);
    [self.tableView reloadData];
}

- (void)recordRecentGuest:(NSString *)bundleId {
    if (!bundleId.length) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableArray *recent = [[defaults arrayForKey:kLSFBKeyRecentGuests] ?: @[] mutableCopy];
    [recent removeObject:bundleId];
    [recent insertObject:bundleId atIndex:0];
    while (recent.count > 30) [recent removeLastObject];
    [defaults setObject:recent forKey:kLSFBKeyRecentGuests];
}

- (NSArray<NSDictionary *> *)filteredGuests {
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    NSString *query = [self.searchText stringByTrimmingCharactersInSet:
                       NSCharacterSet.whitespaceCharacterSet].lowercaseString;
    NSArray *hidden = [[NSUserDefaults standardUserDefaults] arrayForKey:kLSFBKeyHiddenGuests] ?: @[];
    for (NSDictionary *guest in self.guests) {
        if (![guest isKindOfClass:NSDictionary.class]) continue;
        if (!LSFBSettingBool(kLSFBKeyShowHidden) && [hidden containsObject:guest[@"bundleId"] ?: @""]) continue;
        if (self.favoritesOnly && ![self effectiveFavorite:guest]) continue;
        if (query.length) {
            NSString *name = [(guest[@"name"] ?: @"") lowercaseString];
            NSString *bundleId = [(guest[@"bundleId"] ?: @"") lowercaseString];
            if (![name containsString:query] && ![bundleId containsString:query]) continue;
        }
        [result addObject:guest];
    }
    // 排序三档：0 收藏优先 1 名称 2 最近使用（未用过按名称垫底）
    NSInteger sortMode = LSFBSettingInt(kLSFBKeySortMode);
    NSArray *recent = [[NSUserDefaults standardUserDefaults] arrayForKey:kLSFBKeyRecentGuests] ?: @[];
    [result sortUsingComparator:^NSComparisonResult(id aObj, id bObj) {
        NSDictionary *a = aObj;
        NSDictionary *b = bObj;
        if (sortMode == 2) {
            NSUInteger ra = [recent indexOfObject:a[@"bundleId"] ?: @""];
            NSUInteger rb = [recent indexOfObject:b[@"bundleId"] ?: @""];
            if (ra != rb) return ra < rb ? NSOrderedAscending : NSOrderedDescending;
        } else if (sortMode == 0) {
            NSArray *order = [[NSUserDefaults standardUserDefaults] arrayForKey:kLSFBKeyGuestOrder] ?: @[];
            NSUInteger oa = [order indexOfObject:a[@"bundleId"] ?: @""];
            NSUInteger ob = [order indexOfObject:b[@"bundleId"] ?: @""];
            if (oa != NSNotFound || ob != NSNotFound) {
                if (oa != ob) return oa < ob ? NSOrderedAscending : NSOrderedDescending;
            }
            NSInteger scoreA = ([self effectiveFavorite:a] ? 2 : 0) + ([a[@"running"] boolValue] ? 1 : 0);
            NSInteger scoreB = ([self effectiveFavorite:b] ? 2 : 0) + ([b[@"running"] boolValue] ? 1 : 0);
            if (scoreA != scoreB) return scoreA > scoreB ? NSOrderedAscending : NSOrderedDescending;
        }
        return [(a[@"name"] ?: @"") localizedCompare:(b[@"name"] ?: @"")];
    }];
    return result;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 5;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case 0: return 2;
        case 1: return 3;
        case 2: return MAX((NSInteger)self.multitaskWindows.count, 1);
        case 3: return MAX((NSInteger)[self visibleExtensionItems].count, 1);
        case 4:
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
        case 3: return @"第三方扩展";
        case 4: return @"客人应用";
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
    if (section == 4) {
        return [self guestHeaderView];
    }
    return nil;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    if (section == 4) return 126;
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

    UISegmentedControl *sort = [[UISegmentedControl alloc]
        initWithItems:@[@"收藏优先", @"名称", @"最近使用"]];
    sort.selectedSegmentIndex = LSFBSettingInt(kLSFBKeySortMode);
    sort.frame = CGRectMake(20, 74, self.tableView.bounds.size.width - 40, 32);
    sort.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [sort addTarget:self action:@selector(actionSortModeChanged:)
   forControlEvents:UIControlEventValueChanged];
    [header addSubview:sort];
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

- (void)actionSortModeChanged:(UISegmentedControl *)segmented {
    LSFBSetSetting(@(segmented.selectedSegmentIndex), kLSFBKeySortMode);
    [self.tableView reloadData];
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
    if (indexPath.section == 0) return indexPath.row == 0 ? 60 : 84;
    if (indexPath.section == 4) return LSFBSettingBool(kLSFBKeyCompact) ? 40 : 56;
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
        case 0: return indexPath.row == 0 ? [self currentGuestCell] : [self quickActionsCell];
        case 1: return [self statusCellForRow:indexPath.row];
        case 2: return [self multitaskCellForRow:indexPath.row];
        case 3: return [self extensionCellForRow:indexPath.row];
        case 4: return [self guestCellForRow:indexPath.row];
        default: return [self baseCell];
    }
}

/// 菜单顶部当前客人信息行：图标/名称/Bundle ID/运行状态
- (UITableViewCell *)currentGuestCell {
    NSString *bundleId = [self currentGuestBundleId];
    NSDictionary *current = nil;
    for (NSDictionary *guest in self.guests) {
        if ([guest[@"bundleId"] isEqualToString:bundleId]) { current = guest; break; }
    }
    UITableViewCell *cell = [self baseCell];
    if (!bundleId.length) {
        cell.textLabel.text = @"当前无客人运行";
        cell.detailTextLabel.text = @"在 LiveStore 首页";
        cell.imageView.image = [UIImage systemImageNamed:@"house.fill"];
        return cell;
    }
    cell.textLabel.text = current[@"name"] ?: bundleId;
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 运行中", bundleId];
    NSString *iconPath = current[@"iconPath"];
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
    UILabel *running = [UILabel new];
    running.text = @"● 运行中";
    running.font = [UIFont systemFontOfSize:11];
    running.textColor = [UIColor colorWithRed:0.20 green:0.78 blue:0.35 alpha:1];
    running.frame = CGRectMake(0, 0, 60, 24);
    cell.accessoryView = running;
    return cell;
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
    NSMutableArray *mutableActions = [actions mutableCopy];
    if (!LSFBSettingBool(kLSFBKeyShowRestart)) [mutableActions removeObjectAtIndex:1];
    [mutableActions addObject:@{@"title": @"转盘", @"icon": @"circle.dotted",
        @"enabled": @YES, @"action": NSStringFromSelector(@selector(actionShowWheel))}];
    actions = mutableActions;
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
        [self.bridge performSelector:@selector(closeWindowWithBundleId:) withObject:bundleId];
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
    CGFloat iconSide = LSFBSettingBool(kLSFBKeyCompact) ? 28 : LSFBSettingFloat(kLSFBKeyMenuIconSize);
    if (icon) {
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(iconSide, iconSide), NO, 0);
        [icon drawInRect:CGRectMake(0, 0, iconSide, iconSide)];
        icon = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    }
    cell.imageView.image = icon ?: [UIImage systemImageNamed:@"app.fill"];
    cell.imageView.layer.cornerRadius = LSFBSettingBool(kLSFBKeyIconBase) ? 10 : 4;
    cell.imageView.clipsToBounds = YES;
    if (LSFBSettingBool(kLSFBKeyIconBase))
        cell.imageView.backgroundColor = [UIColor.tertiarySystemFillColor colorWithAlphaComponent:0.7];
    if (LSFBSettingBool(kLSFBKeyCompact)) cell.detailTextLabel.text = nil;

    NSMutableArray<UIView *> *badges = [NSMutableArray array];
    if ([guest[@"running"] boolValue]) {
        UILabel *running = [UILabel new];
        running.text = @"● 运行中";
        running.font = [UIFont systemFontOfSize:11];
        running.textColor = [UIColor colorWithRed:0.20 green:0.78 blue:0.35 alpha:1];
        [badges addObject:running];
    }
    if ([self effectiveFavorite:guest]) {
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

- (void)handleGuestLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    NSIndexPath *indexPath =
        [self.tableView indexPathForRowAtPoint:[gesture locationInView:self.tableView]];
    if (!indexPath || indexPath.section != 3) return;
    NSArray<NSDictionary *> *guests = [self filteredGuests];
    if (indexPath.row >= (NSInteger)guests.count) return;
    NSDictionary *guest = guests[indexPath.row];
    [self hapticTick];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:guest[@"name"] ?: guest[@"bundleId"]
        message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:[self effectiveFavorite:guest] ? @"取消收藏" : @"收藏"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){ [self toggleFavoriteForGuest:guest]; }]];
    NSArray *hidden = [[NSUserDefaults standardUserDefaults] arrayForKey:kLSFBKeyHiddenGuests] ?: @[];
    BOOL isHidden = [hidden containsObject:guest[@"bundleId"] ?: @""];
    [sheet addAction:[UIAlertAction actionWithTitle:isHidden ? @"取消隐藏" : @"隐藏应用"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *a){
            NSMutableArray *h = [hidden mutableCopy];
            if (isHidden) [h removeObject:guest[@"bundleId"]]; else [h addObject:guest[@"bundleId"]];
            [[NSUserDefaults standardUserDefaults] setObject:h forKey:kLSFBKeyHiddenGuests];
            [self.tableView reloadData];
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"移到最前（排序）" style:UIAlertActionStyleDefault
        handler:^(UIAlertAction *a){
            NSMutableArray *order = [([[NSUserDefaults standardUserDefaults] arrayForKey:kLSFBKeyGuestOrder] ?: @[]) mutableCopy];
            [order removeObject:guest[@"bundleId"]];
            [order insertObject:guest[@"bundleId"] atIndex:0];
            [[NSUserDefaults standardUserDefaults] setObject:order forKey:kLSFBKeyGuestOrder];
            [self.tableView reloadData];
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.tableView;
    sheet.popoverPresentationController.sourceRect = [self.tableView rectForRowAtIndexPath:indexPath];
    [self.window.rootViewController presentViewController:sheet animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 3) {
        NSArray<NSDictionary *> *items = [self visibleExtensionItems];
        if (indexPath.row >= (NSInteger)items.count) return;
        NSDictionary *item = items[indexPath.row];
        void (^invoke)(void) = ^{
            [self collapse];
            if ([self bridgeResponds:@selector(invokePluginExtensionItemWithModuleId:itemId:)]) {
                [self.bridge invokePluginExtensionItemWithModuleId:item[@"moduleId"]
                                                           itemId:item[@"itemId"]];
            }
        };
        if ([item[@"destructive"] boolValue]) {
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:item[@"title"]
                message:@"该扩展操作标记为破坏性，确认执行？"
                preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                style:UIAlertActionStyleCancel handler:nil]];
            [alert addAction:[UIAlertAction actionWithTitle:@"执行"
                style:UIAlertActionStyleDestructive
                handler:^(UIAlertAction *a){ invoke(); }]];
            [self.window.rootViewController presentViewController:alert
                                                         animated:YES completion:nil];
        } else invoke();
        return;
    }
    if (indexPath.section != 4) return;
    NSArray<NSDictionary *> *guests = [self filteredGuests];
    if (indexPath.row >= (NSInteger)guests.count) return;
    NSString *bundleId = guests[indexPath.row][@"bundleId"];
    void (^launch)(void) = ^{
        [self recordRecentGuest:bundleId];
        [self collapse];
        if (bundleId.length && [self bridgeResponds:@selector(launchGuestWithBundleId:)]) {
            [self.bridge launchGuestWithBundleId:bundleId];
            LSFBLog(@"动作: 启动客人 %@", bundleId);
        } else {
            LSFBLog(@"动作: 启动客人不可用 bundleId=%@", bundleId);
        }
    };
    NSDictionary *perApp = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kLSFBKeyPerApp] ?: @{};
    BOOL confirm = LSFBSettingBool(kLSFBKeyConfirmSwitch) ||
        [perApp[[self currentGuestBundleId] ?: @""][@"confirm"] boolValue];
    if (confirm && bundleId.length && ![bundleId isEqualToString:[self currentGuestBundleId]]) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:
            [NSString stringWithFormat:@"切换到 %@？", guests[indexPath.row][@"name"] ?: bundleId]
            message:@"经典单任务切换会结束当前 App 的内存状态；请先保存进度。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"继续" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a){ launch(); }]];
        [self.window.rootViewController presentViewController:alert animated:YES completion:nil];
    } else launch();
}


#pragma mark 转盘（侧滑轮盘简化复现：弧形图标+第二圈+压暗+点选）

- (void)actionShowWheel {
    [self collapse];
    [self refreshBridgeData];
    [self.wheelView removeFromSuperview];
    CGRect bounds = [self screenBounds];
    // 展开到全屏窗口承载转盘
    self.window.frame = bounds;
    self.containerView.frame = bounds;
    UIView *wheel = [UIView new];
    wheel.frame = bounds;
    wheel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:LSFBSettingFloat(kLSFBKeyWheelDim)];
    self.wheelView = wheel;
    [self.containerView addSubview:wheel];
    UITapGestureRecognizer *closeTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(actionCloseWheel)];
    [wheel addGestureRecognizer:closeTap];
    NSArray<NSDictionary *> *guests = [self filteredGuests];
    NSInteger perRing = MAX((NSInteger)LSFBSettingFloat(kLSFBKeyWheelCount), 1);
    BOOL leftSide = self.bubbleCenter.x < bounds.size.width / 2;
    CGFloat cx = leftSide ? 0 : bounds.size.width;
    CGFloat cy = self.bubbleCenter.y;
    for (NSInteger ring = 0; ring < (LSFBSettingBool(kLSFBKeyWheelSecond) ? 2 : 1); ring++) {
        CGFloat radius = 150 + ring * 86;
        for (NSInteger i = 0; i < perRing; i++) {
            NSInteger idx = ring * perRing + i;
            if (idx >= (NSInteger)guests.count) break;
            NSDictionary *guest = guests[idx];
            CGFloat frac = perRing == 1 ? 0.5 : (CGFloat)i / (perRing - 1);
            CGFloat angle = (-70 + frac * 140) * M_PI / 180.0;
            CGFloat x = cx + (leftSide ? 1 : -1) * radius * cos(angle);
            CGFloat y = cy + radius * sin(angle);
            UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
            CGFloat side = ring == 0 ? 56 : 46;
            button.frame = CGRectMake(x - side/2, y - side/2, side, side);
            button.layer.cornerRadius = side * 0.28;
            button.clipsToBounds = YES;
            button.backgroundColor = [UIColor.secondarySystemBackgroundColor colorWithAlphaComponent:0.9];
            NSString *iconPath = guest[@"iconPath"];
            UIImage *icon = iconPath.length ? [UIImage imageWithContentsOfFile:iconPath] : nil;
            [button setImage:icon ?: [UIImage systemImageNamed:@"app.fill"] forState:UIControlStateNormal];
            button.imageView.contentMode = UIViewContentModeScaleAspectFill;
            objc_setAssociatedObject(button, &kLSFBAssocBundleId, guest[@"bundleId"], OBJC_ASSOCIATION_COPY_NONATOMIC);
            [button addTarget:self action:@selector(actionWheelGuest:) forControlEvents:UIControlEventTouchUpInside];
            [wheel addSubview:button];
            UILabel *label = [UILabel new];
            label.text = guest[@"name"] ?: guest[@"bundleId"];
            label.font = [UIFont systemFontOfSize:10];
            label.textColor = UIColor.whiteColor;
            label.textAlignment = NSTextAlignmentCenter;
            label.frame = CGRectMake(x - 40, y + side/2 + 2, 80, 14);
            [wheel addSubview:label];
        }
    }
    // 回桌面黄弧提示按钮
    UIButton *home = [UIButton buttonWithType:UIButtonTypeSystem];
    [home setTitle:@"回桌面" forState:UIControlStateNormal];
    home.tintColor = UIColor.systemYellowColor;
    home.frame = CGRectMake(cx + (leftSide ? 18 : -98), cy - 20, 80, 40);
    [home addTarget:self action:@selector(actionWheelHome) forControlEvents:UIControlEventTouchUpInside];
    [wheel addSubview:home];
    [self hapticTick];
    LSFBLog(@"转盘: 已展开 guests=%lu", (unsigned long)guests.count);
}
- (void)actionCloseWheel {
    [self.wheelView removeFromSuperview]; self.wheelView = nil;
    [self applyWindowFrameForState:LSFBStateCollapsed animated:YES];
}
- (void)actionWheelHome { [self actionCloseWheel]; [self actionReturnHome]; }
- (void)actionWheelGuest:(UIButton *)button {
    NSString *bundleId = objc_getAssociatedObject(button, &kLSFBAssocBundleId);
    [self actionCloseWheel];
    [self recordRecentGuest:bundleId];
    if (bundleId.length && [self bridgeResponds:@selector(launchGuestWithBundleId:)])
        [self.bridge launchGuestWithBundleId:bundleId];
}

#pragma mark 保活 / 常亮 / 横屏隐藏 / 外观模式

- (void)applyEnvironmentSettings {
    [UIApplication sharedApplication].idleTimerDisabled = LSFBSettingBool(kLSFBKeyKeepAwake);
    NSInteger mode = LSFBSettingInt(kLSFBKeyAppearanceMode);
    self.window.overrideUserInterfaceStyle = mode == 1 ? UIUserInterfaceStyleLight
        : mode == 2 ? UIUserInterfaceStyleDark : UIUserInterfaceStyleUnspecified;
    if (LSFBSettingBool(kLSFBKeyHideLandscape) && [self isLandscape] && !self.appInBackground) {
        [self setWindowHidden:YES];
    } else if (!self.appInBackground) {
        [self setWindowHidden:NO];
    }
    [self.bubbleView applyAppearance];
}

- (void)startKeepAliveIfNeeded {
    if (!LSFBSettingBool(kLSFBKeyKeepAlive) || self.keepAlivePlayer.isPlaying) return;
    // 静音循环音频保活（原版后台保活）；音频保护=混音不打断
    AVAudioSessionCategoryOptions options = LSFBSettingBool(kLSFBKeyAudioGuard)
        ? AVAudioSessionCategoryOptionMixWithOthers : 0;
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback
                                     withOptions:options error:nil];
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    // 生成 1 秒静音 wav
    NSMutableData *wav = [NSMutableData data];
    uint32_t sampleRate = 8000, dataSize = sampleRate * 2;
    [wav appendData:[@"RIFF" dataUsingEncoding:NSASCIIStringEncoding]];
    uint32_t riffSize = 36 + dataSize; [wav appendBytes:&riffSize length:4];
    [wav appendData:[@"WAVEfmt " dataUsingEncoding:NSASCIIStringEncoding]];
    uint32_t fmtSize = 16; [wav appendBytes:&fmtSize length:4];
    uint16_t audioFormat = 1, channels = 1; [wav appendBytes:&audioFormat length:2]; [wav appendBytes:&channels length:2];
    [wav appendBytes:&sampleRate length:4];
    uint32_t byteRate = sampleRate * 2; [wav appendBytes:&byteRate length:4];
    uint16_t blockAlign = 2, bits = 16; [wav appendBytes:&blockAlign length:2]; [wav appendBytes:&bits length:2];
    [wav appendData:[@"data" dataUsingEncoding:NSASCIIStringEncoding]];
    [wav appendBytes:&dataSize length:4];
    [wav increaseLengthBy:dataSize];
    self.keepAlivePlayer = [[AVAudioPlayer alloc] initWithData:wav error:nil];
    self.keepAlivePlayer.numberOfLoops = -1;
    self.keepAlivePlayer.volume = 0.01;
    [self.keepAlivePlayer play];
    [self.keepAliveTimer invalidate];
    NSTimeInterval limit = LSFBSettingFloat(kLSFBKeyKeepAliveMinutes) * 60;
    if (limit > 0) {
        self.keepAliveTimer = [NSTimer scheduledTimerWithTimeInterval:limit repeats:NO
            block:^(NSTimer *t){ [self stopKeepAlive]; }];
    }
    LSFBLog(@"保活: 已启动 时长=%.0f分钟 混音=%d", LSFBSettingFloat(kLSFBKeyKeepAliveMinutes), LSFBSettingBool(kLSFBKeyAudioGuard));
}
- (void)stopKeepAlive {
    [self.keepAlivePlayer stop]; self.keepAlivePlayer = nil;
    [self.keepAliveTimer invalidate]; self.keepAliveTimer = nil;
    LSFBLog(@"保活: 已停止");
}

- (void)actionCloseAllWindows {
    for (NSDictionary *w in self.multitaskWindows) {
        NSString *bid = w[@"bundleId"];
        if (bid.length && [self bridgeResponds:@selector(closeWindowWithBundleId:)])
            [self.bridge closeWindowWithBundleId:bid];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self refreshBridgeData];
        if (self.state == LSFBStateMenu) [self.tableView reloadData];
    });
    LSFBLog(@"动作: 关闭全部窗口");
}


#pragma mark 任务卡片墙 / 按 App 分配插件

- (void)actionTaskCardWall {
    if (![self bridgeResponds:@selector(multitaskWindowSnapshotsWithMaxWidth:)]) {
        [self showSimpleAlert:@"任务卡片墙不可用" message:@"本体未提供窗口快照接口，请更新 LiveStore。"];
        return;
    }
    NSArray<NSDictionary *> *windows =
        [self.bridge multitaskWindowSnapshotsWithMaxWidth:360] ?: @[];
    [self collapse];
    UIView *wall = [UIView new];
    wall.frame = self.window.bounds;
    wall.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.72];
    wall.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    objc_setAssociatedObject(wall, &kLSFBAssocBundleId, @"taskCardWall", OBJC_ASSOCIATION_COPY_NONATOMIC);
    UILabel *title = [UILabel new];
    title.text = windows.count ? @"任务卡片（点选调前台，上滑关闭）" : @"暂无多任务窗口";
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont boldSystemFontOfSize:17];
    title.frame = CGRectMake(20, 56, wall.bounds.size.width - 100, 28);
    [wall addSubview:title];
    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    [done setTitle:@"完成" forState:UIControlStateNormal];
    done.tintColor = UIColor.whiteColor;
    done.frame = CGRectMake(wall.bounds.size.width - 76, 52, 60, 36);
    [done addTarget:self action:@selector(actionDismissCardWall:)
     forControlEvents:UIControlEventTouchUpInside];
    [wall addSubview:done];
    UIScrollView *scroll = [UIScrollView new];
    scroll.frame = CGRectMake(0, 96, wall.bounds.size.width, wall.bounds.size.height - 96);
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [wall addSubview:scroll];
    CGFloat cardW = (wall.bounds.size.width - 48) / 2.0;
    CGFloat cardH = cardW * 1.55;
    for (NSInteger i = 0; i < (NSInteger)windows.count; i++) {
        NSDictionary *info = windows[i];
        NSString *bundleId = info[@"bundleId"];
        UIView *card = [UIView new];
        card.frame = CGRectMake(16 + (i % 2) * (cardW + 16),
                                8 + (i / 2) * (cardH + 16), cardW, cardH);
        card.backgroundColor = UIColor.secondarySystemBackgroundColor;
        card.layer.cornerRadius = 18;
        card.clipsToBounds = YES;
        objc_setAssociatedObject(card, &kLSFBAssocBundleId, bundleId ?: @"", OBJC_ASSOCIATION_COPY_NONATOMIC);
        UIImageView *shot = [UIImageView new];
        shot.frame = CGRectMake(0, 36, cardW, cardH - 36);
        shot.contentMode = UIViewContentModeScaleAspectFill;
        shot.clipsToBounds = YES;
        NSData *jpeg = info[@"snapshotJPEG"];
        if ([info[@"snapshotAvailable"] boolValue] && [jpeg isKindOfClass:NSData.class]) {
            shot.image = [UIImage imageWithData:jpeg];
        } else {
            shot.backgroundColor = UIColor.tertiarySystemFillColor;
            UILabel *none = [UILabel new];
            none.text = @"无快照";
            none.textAlignment = NSTextAlignmentCenter;
            none.textColor = UIColor.secondaryLabelColor;
            none.frame = shot.bounds;
            [shot addSubview:none];
        }
        [card addSubview:shot];
        UILabel *name = [UILabel new];
        name.text = info[@"name"] ?: info[@"title"] ?: bundleId ?: @"窗口";
        name.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        name.frame = CGRectMake(10, 6, cardW - 76, 24);
        name.lineBreakMode = NSLineBreakByTruncatingTail;
        [card addSubview:name];
        UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
        [close setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal];
        close.tintColor = UIColor.systemRedColor;
        close.frame = CGRectMake(cardW - 36, 4, 30, 30);
        objc_setAssociatedObject(close, &kLSFBAssocBundleId, bundleId ?: @"", OBJC_ASSOCIATION_COPY_NONATOMIC);
        [close addTarget:self action:@selector(actionCardClose:)
         forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:close];
        UIButton *minimize = [UIButton buttonWithType:UIButtonTypeSystem];
        [minimize setImage:[UIImage systemImageNamed:@"minus.circle.fill"] forState:UIControlStateNormal];
        minimize.frame = CGRectMake(cardW - 68, 4, 30, 30);
        objc_setAssociatedObject(minimize, &kLSFBAssocBundleId, bundleId ?: @"", OBJC_ASSOCIATION_COPY_NONATOMIC);
        [minimize addTarget:self action:@selector(actionCardMinimize:)
         forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:minimize];
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(actionCardTap:)];
        [card addGestureRecognizer:tap];
        UISwipeGestureRecognizer *swipe = [[UISwipeGestureRecognizer alloc]
            initWithTarget:self action:@selector(actionCardSwipeClose:)];
        swipe.direction = UISwipeGestureRecognizerDirectionUp;
        [card addGestureRecognizer:swipe];
        [scroll addSubview:card];
    }
    NSInteger rows = (windows.count + 1) / 2;
    scroll.contentSize = CGSizeMake(wall.bounds.size.width,
                                    16 + rows * (cardH + 16));
    [self.containerView addSubview:wall];
    LSFBLog(@"动作: 打开任务卡片墙 %lu 窗", (unsigned long)windows.count);
}

- (void)actionDismissCardWall:(UIButton *)button {
    [button.superview removeFromSuperview];
}
- (void)actionCardTap:(UITapGestureRecognizer *)tap {
    NSString *bundleId = objc_getAssociatedObject(tap.view, &kLSFBAssocBundleId);
    [tap.view.superview.superview removeFromSuperview];
    if (bundleId.length && [self bridgeResponds:@selector(bringWindowToFrontWithBundleId:)]) {
        [self.bridge bringWindowToFrontWithBundleId:bundleId];
    }
}
- (void)actionCardSwipeClose:(UISwipeGestureRecognizer *)swipe {
    NSString *bundleId = objc_getAssociatedObject(swipe.view, &kLSFBAssocBundleId);
    if (bundleId.length && [self bridgeResponds:@selector(closeWindowWithBundleId:)]) {
        [self.bridge performSelector:@selector(closeWindowWithBundleId:) withObject:bundleId];
    }
    [UIView animateWithDuration:0.25 animations:^{
        swipe.view.alpha = 0;
        swipe.view.transform = CGAffineTransformMakeTranslation(0, -60);
    } completion:^(BOOL finished) { [swipe.view removeFromSuperview]; }];
}
- (void)actionCardClose:(UIButton *)button {
    NSString *bundleId = objc_getAssociatedObject(button, &kLSFBAssocBundleId);
    if (bundleId.length && [self bridgeResponds:@selector(closeWindowWithBundleId:)]) {
        [self.bridge performSelector:@selector(closeWindowWithBundleId:) withObject:bundleId];
    }
    [button.superview removeFromSuperview];
}
- (void)actionCardMinimize:(UIButton *)button {
    NSString *bundleId = objc_getAssociatedObject(button, &kLSFBAssocBundleId);
    // 单窗最小化桥接无实例别名时退回最小化全部
    if ([self.bridge respondsToSelector:@selector(minimizeWindowWithBundleId:)]) {
        [self.bridge performSelector:@selector(minimizeWindowWithBundleId:) withObject:bundleId];
    } else if ([self bridgeResponds:@selector(minimizeAllWindows)]) {
        [self.bridge minimizeAllWindows];
    }
    [button.superview.superview.superview removeFromSuperview];
}

- (void)showSimpleAlert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title message:message
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleDefault handler:nil]];
    UIViewController *host = self.window.rootViewController;
    [host presentViewController:alert animated:YES completion:nil];
}

- (void)actionTweakAssignment {
    if (![self bridgeResponds:@selector(tweakAssignments)] ||
        ![self bridgeResponds:@selector(setTweakAssignmentForBundleId:tweakNames:)]) {
        [self showSimpleAlert:@"按 App 分配插件不可用"
                      message:@"本体未提供分配接口，请更新 LiveStore。"];
        return;
    }
    [self refreshBridgeData];
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"按 App 分配插件"
        message:@"选择客人（未分配=全部启用，重启客人生效）"
        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSDictionary *guest in self.guests) {
        NSString *bundleId = guest[@"bundleId"];
        if (!bundleId.length) continue;
        NSString *name = guest[@"name"] ?: bundleId;
        [sheet addAction:[UIAlertAction actionWithTitle:name
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {
                [self showTweakChecklistForGuest:bundleId name:name];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [self.window.rootViewController presentViewController:sheet
                                                 animated:YES completion:nil];
}

- (void)showTweakChecklistForGuest:(NSString *)bundleId name:(NSString *)name {
    NSDictionary *table = [self.bridge tweakAssignments] ?: @{};
    NSArray<NSString *> *assigned = table[bundleId];
    NSArray<NSString *> *available =
        [self bridgeResponds:@selector(availableTweaks)]
            ? ([self.bridge availableTweaks] ?: @[]) : [self tweakFileNames];
    NSMutableSet<NSString *> *enabled = [NSMutableSet set];
    for (NSString *tweak in available) {
        if (!assigned || [assigned containsObject:tweak]) {
            [enabled addObject:tweak];
        }
    }
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:name
        message:assigned ? @"已分配：点选切换启用" : @"未分配：全部启用，点选后开始分配"
        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *tweak in available) {
        BOOL on = [enabled containsObject:tweak];
        NSString *label = [NSString stringWithFormat:@"%@ %@",
            on ? @"✓" : @"○", tweak];
        [sheet addAction:[UIAlertAction actionWithTitle:label
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {
                if (on) [enabled removeObject:tweak];
                else [enabled addObject:tweak];
                [self.bridge setTweakAssignmentForBundleId:bundleId
                    tweakNames:enabled.allObjects];
                LSFBLog(@"动作: 分配插件 %@ -> %@", bundleId, enabled);
                [self showTweakChecklistForGuest:bundleId name:name];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"清除分配（全部启用）"
        style:UIAlertActionStyleDestructive
        handler:^(UIAlertAction *action) {
            [self.bridge setTweakAssignmentForBundleId:bundleId tweakNames:nil];
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"完成"
        style:UIAlertActionStyleCancel handler:nil]];
    [self.window.rootViewController presentViewController:sheet
                                                 animated:YES completion:nil];
}


#pragma mark 第三方扩展项（注册表展示/排序/显隐）

- (NSArray<NSDictionary *> *)visibleExtensionItems {
    if (![self bridgeResponds:@selector(pluginExtensionItemsWithKind:)]) return @[];
    NSArray<NSDictionary *> *all =
        [self.bridge pluginExtensionItemsWithKind:@""] ?: @[];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSArray *hidden = [defaults arrayForKey:@"LSFloatingBubble.hiddenExtensions"] ?: @[];
    NSArray *order = [defaults arrayForKey:@"LSFloatingBubble.extensionOrder"] ?: @[];
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    for (NSDictionary *item in all) {
        NSString *kind = item[@"kind"];
        if (![@[@"menuItem", @"quickAction", @"customPage",
                @"statusIndicator", @"infoCard"] containsObject:kind]) continue;
        if ([hidden containsObject:item[@"key"] ?: @""]) continue;
        [result addObject:item];
    }
    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSUInteger oa = [order indexOfObject:a[@"key"] ?: @""];
        NSUInteger ob = [order indexOfObject:b[@"key"] ?: @""];
        if (oa != ob) return oa < ob ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];
    return result;
}

- (UITableViewCell *)extensionCellForRow:(NSInteger)row {
    NSArray<NSDictionary *> *items = [self visibleExtensionItems];
    if (items.count == 0) {
        return [self unavailableCellWithTitle:@"暂无第三方扩展"
            detail:[self bridgeResponds:@selector(pluginExtensionItemsWithKind:)]
                ? @"插件注册后显示" : @"本体未提供注册表"];
    }
    NSDictionary *item = items[row];
    UITableViewCell *cell = [self baseCell];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.textLabel.text = item[@"title"] ?: item[@"itemId"];
    NSMutableArray *details = [NSMutableArray array];
    if ([item[@"subtitle"] length]) [details addObject:item[@"subtitle"]];
    if ([item[@"value"] length]) [details addObject:item[@"value"]];
    [details addObject:item[@"moduleId"] ?: @""];
    cell.detailTextLabel.text = [details componentsJoinedByString:@" · "];
    NSString *symbol = item[@"symbolName"];
    cell.imageView.image = symbol.length
        ? [UIImage systemImageNamed:symbol]
        : [UIImage systemImageNamed:@"puzzlepiece.extension"];
    objc_setAssociatedObject(cell, &kLSFBAssocBundleId,
        [NSString stringWithFormat:@"%@\n%@", item[@"moduleId"], item[@"itemId"]],
        OBJC_ASSOCIATION_COPY_NONATOMIC);
    if ([item[@"destructive"] boolValue]) {
        cell.textLabel.textColor = UIColor.systemRedColor;
    }
    return cell;
}

- (void)actionExtensionManage {
    if (![self bridgeResponds:@selector(pluginExtensionItemsWithKind:)]) {
        [self showSimpleAlert:@"第三方扩展不可用" message:@"本体未提供注册表，请更新 LiveStore。"];
        return;
    }
    NSArray<NSDictionary *> *all =
        [self.bridge pluginExtensionItemsWithKind:@""] ?: @[];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSArray *hidden = [defaults arrayForKey:@"LSFloatingBubble.hiddenExtensions"] ?: @[];
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"第三方扩展排序/显隐"
        message:@"点选切换显隐；长按菜单项上移排序在列表内完成"
        preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSDictionary *item in all) {
        NSString *key = item[@"key"] ?: @"";
        BOOL isHidden = [hidden containsObject:key];
        NSString *label = [NSString stringWithFormat:@"%@ %@（%@）",
            isHidden ? @"○" : @"✓", item[@"title"] ?: key, item[@"kind"]];
        [sheet addAction:[UIAlertAction actionWithTitle:label
            style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) {
                NSMutableArray *next = [hidden mutableCopy];
                if (isHidden) [next removeObject:key];
                else [next addObject:key];
                [defaults setObject:next
                    forKey:@"LSFloatingBubble.hiddenExtensions"];
                // 排序：被点项移到最前
                NSMutableArray *order = [[defaults
                    arrayForKey:@"LSFloatingBubble.extensionOrder"]
                    ?: @[] mutableCopy];
                [order removeObject:key];
                [order insertObject:key atIndex:0];
                [defaults setObject:order
                    forKey:@"LSFloatingBubble.extensionOrder"];
                [self actionExtensionManage];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"完成"
        style:UIAlertActionStyleCancel handler:nil]];
    [self.window.rootViewController presentViewController:sheet
                                                 animated:YES completion:nil];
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
    UIView *appearance = [self settingsCardWithY:&y width:width height:56 * 5 + 12];
    [self addSliderRowTo:appearance y:8 title:@"尺寸" key:kLSFBKeySize
                     min:44 max:80 format:@"%.0f"];
    [self addSliderRowTo:appearance y:64 title:@"透明度" key:kLSFBKeyOpacity
                     min:0.35 max:1.0 format:@"%.2f"];
    [self addSliderRowTo:appearance y:120 title:@"圆角" key:kLSFBKeyCornerRatio
                     min:0 max:0.5 format:@"%.2f"];
    [self addSliderRowTo:appearance y:176 title:@"阴影强度" key:kLSFBKeyShadowStrength
                     min:0 max:1.0 format:@"%.2f"];
    [self addSliderRowTo:appearance y:232 title:@"描边宽度" key:kLSFBKeyBorderWidth
                     min:0 max:4.0 format:@"%.1f"];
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
    UIView *iconCard = [self settingsCardWithY:&y width:width height:136];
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
    UIButton *pickIcon = [UIButton buttonWithType:UIButtonTypeSystem];
    [pickIcon setTitle:LSFBCustomIconImage() ? @"更换自定义图标" : @"选择自定义图标"
              forState:UIControlStateNormal];
    pickIcon.frame = CGRectMake(16, 90, iconCard.bounds.size.width / 2 - 20, 36);
    [pickIcon addTarget:self action:@selector(actionPickCustomIcon)
       forControlEvents:UIControlEventTouchUpInside];
    [iconCard addSubview:pickIcon];
    UIButton *resetIcon = [UIButton buttonWithType:UIButtonTypeSystem];
    [resetIcon setTitle:@"恢复默认图标" forState:UIControlStateNormal];
    resetIcon.enabled = LSFBCustomIconImage() != nil;
    resetIcon.frame = CGRectMake(iconCard.bounds.size.width / 2 + 4, 90,
                                 iconCard.bounds.size.width / 2 - 20, 36);
    [resetIcon addTarget:self action:@selector(actionResetCustomIcon)
        forControlEvents:UIControlEventTouchUpInside];
    [iconCard addSubview:resetIcon];
    [self.settingsScrollView addSubview:iconCard];

    // 开关
    UIView *switchCard = [self settingsCardWithY:&y width:width height:44 * 9 + 12];
    [self addSwitchRowTo:switchCard y:8 title:@"模糊（玻璃）" key:kLSFBKeyBlur];
    [self addSwitchRowTo:switchCard y:52 title:@"阴影" key:kLSFBKeyShadow];
    [self addSwitchRowTo:switchCard y:96 title:@"描边" key:kLSFBKeyBorder];
    [self addSwitchRowTo:switchCard y:140 title:@"边缘吸附" key:kLSFBKeyEdgeSnap];
    [self addSwitchRowTo:switchCard y:184 title:@"闲置半隐藏" key:kLSFBKeyIdleHalfHide];
    [self addSwitchRowTo:switchCard y:228 title:@"禁用本体悬浮岛" key:kLSFBKeyReplaceDock];
    [self.settingsScrollView addSubview:switchCard];
    if (![self bridgeResponds:@selector(setFloatingIslandHidden:)] &&
        ![self bridgeResponds:@selector(setDockHandleHidden:)]) {
        UILabel *note = [UILabel new];
        note.text = @"禁用本体悬浮岛需本体桥接支持，当前不可用";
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

    // 展开动画
    UIView *animationCard = [self settingsCardWithY:&y width:width height:92];
    [animationCard addSubview:[self settingsLabel:@"展开动画" frame:CGRectMake(16, 10, 120, 24)]];
    UISegmentedControl *animationSegmented = [[UISegmentedControl alloc]
        initWithItems:@[@"缩放", @"淡入", @"滑入"]];
    animationSegmented.selectedSegmentIndex = LSFBSettingInt(kLSFBKeyAnimationStyle);
    animationSegmented.frame = CGRectMake(16, 44, animationCard.bounds.size.width - 32, 34);
    [animationSegmented addTarget:self action:@selector(settingsAnimationChanged:)
                 forControlEvents:UIControlEventValueChanged];
    [animationCard addSubview:animationSegmented];
    [self.settingsScrollView addSubview:animationCard];


    // 原版对照：形态/呼吸灯/材质/精简
    UIView *shapeCard = [self settingsCardWithY:&y width:width height:44 * 4 + 56];
    [shapeCard addSubview:[self settingsLabel:@"形态" frame:CGRectMake(16, 10, 120, 24)]];
    UISegmentedControl *shapeSeg = [[UISegmentedControl alloc] initWithItems:@[@"圆", @"胶囊", @"水滴"]];
    shapeSeg.selectedSegmentIndex = LSFBSettingInt(kLSFBKeyShape);
    shapeSeg.frame = CGRectMake(16, 40, shapeCard.bounds.size.width - 32, 34);
    objc_setAssociatedObject(shapeSeg, &kLSFBAssocKey, kLSFBKeyShape, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [shapeSeg addTarget:self action:@selector(settingsSegmentChanged:) forControlEvents:UIControlEventValueChanged];
    [shapeCard addSubview:shapeSeg];
    [self addSwitchRowTo:shapeCard y:84 title:@"发光呼吸灯" key:kLSFBKeyBreathing];
    [self addSwitchRowTo:shapeCard y:128 title:@"精简模式（单列图标）" key:kLSFBKeyCompact];
    [self addSwitchRowTo:shapeCard y:172 title:@"图标玻璃底座" key:kLSFBKeyIconBase];
    [self addSliderRowTo:shapeCard y:216 title:@"菜单图标" key:kLSFBKeyMenuIconSize min:28 max:56 format:@"%.0f"];
    [self.settingsScrollView addSubview:shapeCard];

    UIView *themeCard = [self settingsCardWithY:&y width:width height:44 * 3 + 56];
    [themeCard addSubview:[self settingsLabel:@"日间与夜间" frame:CGRectMake(16, 10, 160, 24)]];
    UISegmentedControl *modeSeg = [[UISegmentedControl alloc] initWithItems:@[@"跟随系统", @"日间", @"夜间"]];
    modeSeg.selectedSegmentIndex = LSFBSettingInt(kLSFBKeyAppearanceMode);
    modeSeg.frame = CGRectMake(16, 40, themeCard.bounds.size.width - 32, 34);
    objc_setAssociatedObject(modeSeg, &kLSFBAssocKey, kLSFBKeyAppearanceMode, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [modeSeg addTarget:self action:@selector(settingsSegmentChanged:) forControlEvents:UIControlEventValueChanged];
    [themeCard addSubview:modeSeg];
    [self addSliderRowTo:themeCard y:84 title:@"日间主题" key:kLSFBKeyDayColor min:0 max:7 format:@"%.0f"];
    [self addSliderRowTo:themeCard y:140 title:@"夜间主题" key:kLSFBKeyNightColor min:0 max:7 format:@"%.0f"];
    [self.settingsScrollView addSubview:themeCard];

    UIView *animCard = [self settingsCardWithY:&y width:width height:56 * 4 + 56];
    [animCard addSubview:[self settingsLabel:@"弹出动画" frame:CGRectMake(16, 10, 120, 24)]];
    UISegmentedControl *popSeg = [[UISegmentedControl alloc] initWithItems:@[@"逐个", @"一起", @"关"]];
    popSeg.selectedSegmentIndex = LSFBSettingInt(kLSFBKeyPopAnim);
    popSeg.frame = CGRectMake(16, 40, animCard.bounds.size.width - 32, 34);
    objc_setAssociatedObject(popSeg, &kLSFBAssocKey, kLSFBKeyPopAnim, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [popSeg addTarget:self action:@selector(settingsSegmentChanged:) forControlEvents:UIControlEventValueChanged];
    [animCard addSubview:popSeg];
    [self addSliderRowTo:animCard y:84 title:@"吸边时长" key:kLSFBKeySnapDuration min:0.1 max:0.8 format:@"%.2f秒"];
    [self addSliderRowTo:animCard y:140 title:@"回弹阻尼" key:kLSFBKeySnapDamping min:0.3 max:1.0 format:@"%.2f"];
    [self addSliderRowTo:animCard y:196 title:@"淡化延迟" key:kLSFBKeyIdleDelay min:1 max:15 format:@"%.0f秒"];
    [self addSliderRowTo:animCard y:252 title:@"淡化透明" key:kLSFBKeyIdleAlpha min:0.1 max:0.9 format:@"%.2f"];
    [self.settingsScrollView addSubview:animCard];

    UIView *interactCard = [self settingsCardWithY:&y width:width height:44 * 8 + 68];
    [self addSwitchRowTo:interactCard y:8 title:@"触觉反馈" key:kLSFBKeyHaptics];
    [self addSwitchRowTo:interactCard y:52 title:@"切换前二次确认" key:kLSFBKeyConfirmSwitch];
    [self addSwitchRowTo:interactCard y:96 title:@"显示重启按钮" key:kLSFBKeyShowRestart];
    [self addSwitchRowTo:interactCard y:140 title:@"向内轻扫打开抽屉" key:kLSFBKeySwipeOpen];
    [self addSwitchRowTo:interactCard y:184 title:@"启动上次选择的页面" key:kLSFBKeyLastPage];
    [self addSwitchRowTo:interactCard y:228 title:@"自动启动上次客人" key:kLSFBKeyAutoLaunchLast];
    [self addSwitchRowTo:interactCard y:272 title:@"显示已隐藏应用" key:kLSFBKeyShowHidden];
    [self addSliderRowTo:interactCard y:316 title:@"长按时长" key:kLSFBKeyLongPressDuration min:0.3 max:1.2 format:@"%.2f秒"];
    [self.settingsScrollView addSubview:interactCard];

    UIView *envCard = [self settingsCardWithY:&y width:width height:44 * 5 + 68];
    [self addSwitchRowTo:envCard y:8 title:@"横屏时自动隐藏" key:kLSFBKeyHideLandscape];
    [self addSwitchRowTo:envCard y:52 title:@"保持屏幕常亮" key:kLSFBKeyKeepAwake];
    [self addSwitchRowTo:envCard y:96 title:@"后台保活（静音音频）" key:kLSFBKeyKeepAlive];
    [self addSwitchRowTo:envCard y:140 title:@"回前台不打断音乐" key:kLSFBKeyAudioGuard];
    [self addSliderRowTo:envCard y:184 title:@"保活时长" key:kLSFBKeyKeepAliveMinutes min:5 max:240 format:@"%.0f分钟"];
    [self.settingsScrollView addSubview:envCard];

    UIView *wheelCard = [self settingsCardWithY:&y width:width height:44 + 56 * 2 + 12];
    [self addSliderRowTo:wheelCard y:8 title:@"转盘应用数" key:kLSFBKeyWheelCount min:4 max:12 format:@"%.0f个"];
    [self addSwitchRowTo:wheelCard y:64 title:@"第二圈应用" key:kLSFBKeyWheelSecond];
    [self addSliderRowTo:wheelCard y:108 title:@"压暗浓度" key:kLSFBKeyWheelDim min:0 max:0.8 format:@"%.2f"];
    [self.settingsScrollView addSubview:wheelCard];

    // 插件管理（Documents/Tweaks 启停，重启生效）
    NSArray<NSString *> *tweaks = [self tweakFileNames];
    UIView *pluginCard = [self settingsCardWithY:&y width:width height:44 + MAX((NSInteger)tweaks.count, 1) * 44 + 12];
    [pluginCard addSubview:[self settingsLabel:@"插件管理" frame:CGRectMake(16, 10, 160, 24)]];
    if (tweaks.count == 0) {
        [pluginCard addSubview:[self settingsLabel:@"暂无插件" frame:CGRectMake(16, 44, 200, 30)]];
    }
    for (NSInteger i = 0; i < (NSInteger)tweaks.count; i++) {
        NSString *name = tweaks[i];
        UILabel *label = [self settingsLabel:name frame:CGRectMake(16, 44 + i * 44, pluginCard.bounds.size.width - 90, 30)];
        label.font = [UIFont systemFontOfSize:13];
        label.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [pluginCard addSubview:label];
        UISwitch *toggle = [UISwitch new];
        toggle.on = ![name hasSuffix:@".disabled"];
        toggle.frame = CGRectMake(pluginCard.bounds.size.width - 67, 44 + i * 44, 51, 31);
        objc_setAssociatedObject(toggle, &kLSFBAssocBundleId, name, OBJC_ASSOCIATION_COPY_NONATOMIC);
        [toggle addTarget:self action:@selector(actionToggleTweak:) forControlEvents:UIControlEventValueChanged];
        [pluginCard addSubview:toggle];
    }
    [self.settingsScrollView addSubview:pluginCard];

    // 诊断 / 备份 / 每应用
    UIView *manageCard = [self settingsCardWithY:&y width:width height:44 * 9 + 12];
    NSArray *manageActions = @[
        @[@"导出诊断日志", NSStringFromSelector(@selector(actionExportLog))],
        @[@"清空诊断日志", NSStringFromSelector(@selector(actionClearLog))],
        @[@"备份配置（JSON）", NSStringFromSelector(@selector(actionBackupConfig))],
        @[@"恢复配置（JSON）", NSStringFromSelector(@selector(actionRestoreConfig))],
        @[@"当前客人独立设置：切换确认", NSStringFromSelector(@selector(actionPerAppConfirm))],
        @[@"关闭全部多任务窗口", NSStringFromSelector(@selector(actionCloseAllWindows))],
        @[@"任务卡片墙", NSStringFromSelector(@selector(actionTaskCardWall))],
        @[@"按 App 分配插件", NSStringFromSelector(@selector(actionTweakAssignment))],
        @[@"第三方扩展排序/显隐", NSStringFromSelector(@selector(actionExtensionManage))],
    ];
    for (NSInteger i = 0; i < (NSInteger)manageActions.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:manageActions[i][0] forState:UIControlStateNormal];
        button.frame = CGRectMake(16, 8 + i * 44, manageCard.bounds.size.width - 32, 40);
        button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        [button addTarget:self action:NSSelectorFromString(manageActions[i][1])
         forControlEvents:UIControlEventTouchUpInside];
        [manageCard addSubview:button];
    }
    [self.settingsScrollView addSubview:manageCard];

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
    if ([key isEqualToString:kLSFBKeyIdleHalfHide]) {
        if (toggle.on) [self scheduleIdleHalfHide]; else [self wakeFromIdle];
    }
    [self applyEnvironmentSettings];
    [self refreshAppearance];
    LSFBLog(@"设置: %@=%d", key, toggle.on);
}

- (void)settingsColorChosen:(UIButton *)button {
    LSFBSetSetting(@(button.tag), kLSFBKeyColorIndex);
    [self refreshAppearance];
    [self buildSettingsPanel]; // 刷新选中描边
}

- (void)settingsAnimationChanged:(UISegmentedControl *)segmented {
    LSFBSetSetting(@(segmented.selectedSegmentIndex), kLSFBKeyAnimationStyle);
    LSFBLog(@"设置: 展开动画=%ld", (long)segmented.selectedSegmentIndex);
}

- (void)actionPickCustomIcon {
    UIImagePickerController *picker = [UIImagePickerController new];
    picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
    picker.allowsEditing = YES;
    picker.delegate = self;
    [self.window.rootViewController presentViewController:picker animated:YES completion:nil];
}

- (void)actionResetCustomIcon {
    LSFBSetSetting(@NO, kLSFBKeyUseCustomIcon);
    [[NSFileManager defaultManager] removeItemAtPath:LSFBCustomIconPath() error:nil];
    [self refreshAppearance];
    [self buildSettingsPanel];
    LSFBLog(@"设置: 已恢复默认图标");
}

- (void)imagePickerController:(UIImagePickerController *)picker
didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    UIImage *image = info[UIImagePickerControllerEditedImage] ?: info[UIImagePickerControllerOriginalImage];
    [picker dismissViewControllerAnimated:YES completion:nil];
    if (!image) return;
    // 缩到 256 方图存 Documents，球与预览共用
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(256, 256), NO, 0);
    CGFloat scale = MAX(256 / image.size.width, 256 / image.size.height);
    CGSize drawSize = CGSizeMake(image.size.width * scale, image.size.height * scale);
    [image drawInRect:CGRectMake((256 - drawSize.width) / 2, (256 - drawSize.height) / 2,
                                 drawSize.width, drawSize.height)];
    UIImage *square = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if ([UIImagePNGRepresentation(square) writeToFile:LSFBCustomIconPath() atomically:YES]) {
        LSFBSetSetting(@YES, kLSFBKeyUseCustomIcon);
        [self refreshAppearance];
        [self buildSettingsPanel];
        LSFBLog(@"设置: 自定义图标已保存");
    }
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}

- (void)settingsIconChosen:(UIButton *)button {
    LSFBSetSetting(@NO, kLSFBKeyUseCustomIcon); // 选内置图标即退出自定义
    LSFBSetSetting(@(button.tag), kLSFBKeyIconIndex);
    [self refreshAppearance];
    [self buildSettingsPanel];
}

- (void)settingsDoubleTapChanged:(UISegmentedControl *)segmented {
    LSFBSetSetting(@(segmented.selectedSegmentIndex), kLSFBKeyDoubleTap);
    [self refreshTapDependency];
    LSFBLog(@"设置: 双击动作=%ld", (long)segmented.selectedSegmentIndex);
}


- (void)settingsSegmentChanged:(UISegmentedControl *)segmented {
    NSString *key = objc_getAssociatedObject(segmented, &kLSFBAssocKey);
    LSFBSetSetting(@(segmented.selectedSegmentIndex), key);
    [self applyEnvironmentSettings];
    [self refreshAppearance];
    LSFBLog(@"设置: %@=%ld", key, (long)segmented.selectedSegmentIndex);
}
- (NSArray<NSString *> *)tweakFileNames {
    NSString *dir = [LSFBDocumentsDir() stringByAppendingPathComponent:@"Tweaks"];
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    NSMutableArray *result = [NSMutableArray array];
    for (NSString *f in files) if ([f hasSuffix:@".dylib"] || [f hasSuffix:@".dylib.disabled"]) [result addObject:f];
    return [result sortedArrayUsingSelector:@selector(localizedCompare:)];
}
- (void)actionToggleTweak:(UISwitch *)toggle {
    NSString *name = objc_getAssociatedObject(toggle, &kLSFBAssocBundleId);
    NSString *dir = [LSFBDocumentsDir() stringByAppendingPathComponent:@"Tweaks"];
    NSString *from = [dir stringByAppendingPathComponent:name];
    NSString *toName = toggle.on ? [name stringByReplacingOccurrencesOfString:@".disabled" withString:@""]
                                 : [name stringByAppendingString:@".disabled"];
    NSError *error = nil;
    [[NSFileManager defaultManager] moveItemAtPath:from
        toPath:[dir stringByAppendingPathComponent:toName] error:&error];
    LSFBLog(@"插件启停: %@ -> %@ error=%@", name, toName, error);
    [self buildSettingsPanel];
}
- (void)shareFileAtPath:(NSString *)path {
    NSURL *url = [NSURL fileURLWithPath:path];
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[url] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.panelView;
    share.popoverPresentationController.sourceRect = self.panelView.bounds;
    [self.window.rootViewController presentViewController:share animated:YES completion:nil];
}
- (void)actionExportLog {
    [self shareFileAtPath:[LSFBDocumentsDir() stringByAppendingPathComponent:@"LSFloatingBubble.log"]];
}
- (void)actionClearLog {
    [[NSFileManager defaultManager] removeItemAtPath:
        [LSFBDocumentsDir() stringByAppendingPathComponent:@"LSFloatingBubble.log"] error:nil];
    LSFBLog(@"诊断日志已清空");
    [self buildSettingsPanel];
}
- (NSString *)configBackupPath {
    return [LSFBDocumentsDir() stringByAppendingPathComponent:@"LSFloatingBubble-config.json"];
}
- (void)actionBackupConfig {
    NSMutableDictionary *config = [NSMutableDictionary dictionary];
    NSDictionary *all = [[NSUserDefaults standardUserDefaults] dictionaryRepresentation];
    for (NSString *key in all) if ([key hasPrefix:@"LSFloatingBubble."]) config[key] = all[key];
    NSData *data = [NSJSONSerialization dataWithJSONObject:config
        options:NSJSONWritingPrettyPrinted error:nil];
    if ([data writeToFile:[self configBackupPath] atomically:YES]) {
        LSFBLog(@"配置备份: %lu 项", (unsigned long)config.count);
        [self shareFileAtPath:[self configBackupPath]];
    }
}
- (void)actionRestoreConfig {
    NSData *data = [NSData dataWithContentsOfFile:[self configBackupPath]];
    NSDictionary *config = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![config isKindOfClass:NSDictionary.class]) {
        LSFBLog(@"配置恢复: 无有效备份文件（先把 JSON 放到 Documents/LSFloatingBubble-config.json）");
        return;
    }
    NSInteger count = 0;
    for (NSString *key in config) {
        if ([key hasPrefix:@"LSFloatingBubble."]) {
            [[NSUserDefaults standardUserDefaults] setObject:config[key] forKey:key];
            count++;
        }
    }
    [self applyEnvironmentSettings];
    [self refreshAppearance];
    [self buildSettingsPanel];
    LSFBLog(@"配置恢复: %ld 项已生效", (long)count);
}
- (void)actionPerAppConfirm {
    NSString *bid = [self currentGuestBundleId];
    if (!bid.length) { LSFBLog(@"每应用设置: 当前无客人"); return; }
    NSMutableDictionary *perApp = [([[NSUserDefaults standardUserDefaults] dictionaryForKey:kLSFBKeyPerApp] ?: @{}) mutableCopy];
    NSMutableDictionary *entry = [(perApp[bid] ?: @{}) mutableCopy];
    entry[@"confirm"] = @(![entry[@"confirm"] boolValue]);
    perApp[bid] = entry;
    [[NSUserDefaults standardUserDefaults] setObject:perApp forKey:kLSFBKeyPerApp];
    LSFBLog(@"每应用设置: %@ 切换确认=%@", bid, entry[@"confirm"]);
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
                            kLSFBKeyDoubleTap, kLSFBKeyBorder, kLSFBKeyBorderWidth,
                            kLSFBKeyAnimationStyle, kLSFBKeyIdleHalfHide,
                            kLSFBKeyUseCustomIcon]) {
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
    [self applyEnvironmentSettings];
    if (LSFBSettingBool(kLSFBKeyAutoLaunchLast) && !self.autoLaunchDone) {
        self.autoLaunchDone = YES;
        NSArray *recent = [[NSUserDefaults standardUserDefaults] arrayForKey:kLSFBKeyRecentGuests] ?: @[];
        if (recent.count && [self bridgeResponds:@selector(launchGuestWithBundleId:)]) {
            [self.bridge launchGuestWithBundleId:recent.firstObject];
            LSFBLog(@"自动启动上次客人: %@", recent.firstObject);
        }
    }
    LSFBLog(@"已启动: bridge=%@ viaBridgeWindow=%d", self.bridge ? @"有" : @"无（降级）",
            self.usingBridgeWindow);
}

- (void)handleDidEnterBackground {
    self.appInBackground = YES;
    [self startKeepAliveIfNeeded];
    [self collapse];
    [self setWindowHidden:YES];
    LSFBLog(@"后台: 悬浮球已隐藏");
}

- (void)handleWillEnterForeground {
    self.appInBackground = NO;
    [self stopKeepAlive];
    [self applyEnvironmentSettings];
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
        [self applyEnvironmentSettings];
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
