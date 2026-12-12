// Silksong Pro Touch Controls: floating stick / fixed stick / D-pad, slide-to-press, Pogo assist, haptics & clean HUD.
#import <UIKit/UIKit.h>
#import <GameController/GameController.h>
#import <objc/runtime.h>
#import <math.h>
#import <dlfcn.h>

extern UIImage *HollowPublicGlyph(NSString *);
extern int ShimTargetFPS(void);
extern unsigned ShimPresentedFPS(void);
extern void ShimPostVirtualKey(unsigned short, BOOL, NSString *);

// Utility bar tags (small top-row pills)
static BOOL SKUtilityTag(NSInteger t) { return t == -101 || t == 53 || t == 34 || t == 46; }
// Pogo macro tag: sends Down (125) + Attack (7) simultaneously
static const NSInteger SKPogoTag = -102;

@interface SKHUDButton : UIButton
@property (nonatomic) BOOL pressedVisual;
@end
@implementation SKHUDButton
- (void)setPressedVisual:(BOOL)pressedVisual {
    if (_pressedVisual == pressedVisual) return;
    _pressedVisual = pressedVisual;
    self.transform = pressedVisual ? CGAffineTransformMakeScale(0.90, 0.90) : CGAffineTransformIdentity;
}
- (CGRect)imageRectForContentRect:(CGRect)r {
    if (!SKUtilityTag(self.tag) || !self.currentImage) return [super imageRectForContentRect:r];
    CGRect box = CGRectInset(r, 7, 6);
    CGSize size = self.currentImage.size;
    if (size.width <= 0 || size.height <= 0) return box;
    CGFloat scale = MIN(box.size.width / size.width, box.size.height / size.height);
    CGSize fit = CGSizeMake(size.width * scale, size.height * scale);
    return CGRectMake(CGRectGetMidX(box) - fit.width / 2, CGRectGetMidY(box) - fit.height / 2, fit.width, fit.height);
}
@end

@interface SKControls : UIView
@property UIImageView *stick, *knob;
@property UIView *dpadCrossH, *dpadCrossV;
@property UITouch *stickTouch;
@property CGPoint stickRestCenter;
@property NSMapTable<UITouch *, SKHUDButton *> *activeButtonTouches;
@property NSMutableSet<NSNumber *> *stickKeys, *buttonKeys, *padKeys, *sentKeys;
@property NSMutableArray<SKHUDButton *> *buttons;
@property SKHUDButton *modeButton, *pogoButton;
@property BOOL gameplay, showFPS, hideOptions, controllerConnected, hapticsEnabled, pogoEnabled;
@property NSInteger inputMode, layoutMode, stickMode; // stickMode: 0=Floating, 1=Fixed, 2=D-Pad
@property UIImpactFeedbackGenerator *haptic;
@property UIView *panel;
@property UILabel *fpsLabel;
@property NSTimer *statusTimer;
@property CADisplayLink *poll;
@property BOOL editing;
@property NSMutableDictionary *customLayouts;
@property NSDictionary *layoutSnapshot;
@property UIView *editorBar, *selectedControl;
@property UILabel *editLabel;
@property UISlider *sizeSlider, *opacitySlider;
@property UISwitch *visibleSwitch;
@property CGPoint dragStart;
@property CGRect selectedBaseFrame;
@end

@implementation SKControls

- (NSString *)characters:(NSInteger)c {
    NSDictionary *s = @{
        @6: @"z", @7: @"x", @8: @"c", @0: @"a", @1: @"s", @2: @"d", @3: @"f",
        @9: @"v", @46: @"m", @38: @"j", @12: @"q", @17: @"t", @34: @"i",
        @48: @"\t", @36: @"\r", @53: @"\x1b"
    };
    if (s[@(c)]) return s[@(c)];
    unichar ch = c == 123 ? 0xf702 : c == 124 ? 0xf703 : c == 125 ? 0xf701 : 0xf700;
    return [NSString stringWithCharacters:&ch length:1];
}

- (void)sync {
    NSMutableSet *next = [self.stickKeys mutableCopy];
    [next unionSet:self.buttonKeys];
    [next unionSet:self.padKeys];
    for (NSNumber *k in self.sentKeys) {
        if (![next containsObject:k]) ShimPostVirtualKey(k.unsignedShortValue, NO, [self characters:k.integerValue]);
    }
    for (NSNumber *k in next) {
        if (![self.sentKeys containsObject:k]) ShimPostVirtualKey(k.unsignedShortValue, YES, [self characters:k.integerValue]);
    }
    self.sentKeys = next;
}

- (void)rebuildButtonKeys {
    [self.buttonKeys removeAllObjects];
    NSMutableSet<SKHUDButton *> *pressedSet = [NSMutableSet new];
    for (UITouch *t in self.activeButtonTouches) {
        SKHUDButton *b = [self.activeButtonTouches objectForKey:t];
        if (!b) continue;
        [pressedSet addObject:b];
        if (b.tag == SKPogoTag) {
            [self.buttonKeys addObject:@125]; // Down
            [self.buttonKeys addObject:@7];   // Attack
        } else {
            [self.buttonKeys addObject:@([self keyForButton:b])];
        }
    }
    for (SKHUDButton *b in self.buttons) b.pressedVisual = [pressedSet containsObject:b];
    [self sync];
}

- (void)releaseAll {
    [self.stickKeys removeAllObjects];
    [self.buttonKeys removeAllObjects];
    [self.padKeys removeAllObjects];
    [self.activeButtonTouches removeAllObjects];
    for (SKHUDButton *b in self.buttons) b.pressedVisual = NO;
    [self sync];
    self.stickTouch = nil;
    if (self.stickMode == 0 && !CGPointEqualToPoint(self.stickRestCenter, CGPointZero)) {
        self.stick.center = self.stickRestCenter;
    }
    self.knob.center = CGPointMake(self.stick.bounds.size.width / 2, self.stick.bounds.size.height / 2);
}

- (BOOL)shouldHideTouchControls {
    if (self.editing) return NO;
    if (self.inputMode == 1) return YES;
    if (self.inputMode == 0 && self.controllerConnected) return YES;
    return NO;
}

- (void)updateControllerPresence {
    BOOL connected = NO;
    for (GCController *c in GCController.controllers) {
        if (c.extendedGamepad) { connected = YES; break; }
    }
    if (self.controllerConnected != connected) {
        self.controllerConnected = connected;
        [self releaseAll];
        [self setNeedsLayout];
    }
}

- (void)styleActionButton:(SKHUDButton *)b title:(NSString *)title image:(UIImage *)image {
    b.userInteractionEnabled = NO; // Unified multi-touch + slide-to-press handled by SKControls
    b.tintColor = UIColor.whiteColor;
    if (image) {
        [b setImage:image forState:UIControlStateNormal];
        b.imageView.contentMode = UIViewContentModeScaleAspectFit;
    } else {
        [b setTitle:title forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        b.titleLabel.adjustsFontSizeToFitWidth = YES;
        b.titleLabel.minimumScaleFactor = 0.7;
    }
    if (SKUtilityTag(b.tag)) {
        b.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.35];
        b.layer.cornerRadius = 11;
        b.layer.borderWidth = 0.9;
        b.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.45].CGColor;
    } else if (b.tag == SKPogoTag) {
        b.backgroundColor = [UIColor colorWithRed:0.75 green:0.15 blue:0.20 alpha:0.32];
        b.layer.cornerRadius = 28;
        b.layer.borderWidth = 1.4;
        b.layer.borderColor = [UIColor colorWithRed:1.0 green:0.55 blue:0.55 alpha:0.85].CGColor;
    } else {
        b.backgroundColor = [UIColor colorWithWhite:0.05 alpha:0.26];
        b.layer.cornerRadius = 32;
        b.layer.borderWidth = 1.1;
        b.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.40].CGColor;
    }
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        self.multipleTouchEnabled = YES;
        self.customLayouts = [[NSUserDefaults.standardUserDefaults dictionaryForKey:@"SKCustomLayoutsV2"] mutableCopy] ?: [NSMutableDictionary new];
        self.activeButtonTouches = [NSMapTable strongToWeakObjectsMapTable];
        self.stickKeys = [NSMutableSet new];
        self.buttonKeys = [NSMutableSet new];
        self.padKeys = [NSMutableSet new];
        self.sentKeys = [NSMutableSet new];
        self.buttons = [NSMutableArray new];
        self.haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [self.haptic prepare];

        // Stick / D-Pad visual
        self.stick = [[UIImageView alloc] initWithImage:[self icon:@"Ring"]];
        self.stick.tag = -100;
        self.stick.accessibilityLabel = @"Movement stick";
        self.stick.tintColor = UIColor.whiteColor;
        self.stick.userInteractionEnabled = NO;
        [self addSubview:self.stick];

        self.dpadCrossH = [UIView new];
        self.dpadCrossH.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.28];
        self.dpadCrossH.layer.cornerRadius = 6;
        self.dpadCrossH.userInteractionEnabled = NO;
        self.dpadCrossH.hidden = YES;
        [self.stick addSubview:self.dpadCrossH];

        self.dpadCrossV = [UIView new];
        self.dpadCrossV.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.28];
        self.dpadCrossV.layer.cornerRadius = 6;
        self.dpadCrossV.userInteractionEnabled = NO;
        self.dpadCrossV.hidden = YES;
        [self.stick addSubview:self.dpadCrossV];

        self.knob = [[UIImageView alloc] initWithImage:[self icon:@"Knob"]];
        self.knob.tintColor = UIColor.whiteColor;
        self.knob.bounds = CGRectMake(0, 0, 38, 38);
        [self.stick addSubview:self.knob];
        [self installEditGestures:self.stick];

        NSArray *titles = @[@"OK", @"Pause", @"Jump", @"Attack", @"Dash", @"Bind", @"Inv", @"Harpoon", @"Skill", @"Needolin", @"Taunt", @"Map", @"下劈"];
        NSArray *codes  = @[@36, @53, @6, @7, @8, @0, @34, @1, @3, @2, @9, @46, @(SKPogoTag)];
        NSDictionary *icons = @{
            @53: @"Options", @6: @"Jump", @7: @"Attack", @8: @"Dash", @0: @"Cast",
            @34: @"InventoryGlyph", @1: @"SuperDash", @3: @"QuickCast",
            @2: @"DreamNail", @9: @"Taunt", @46: @"MapRectFantasy"
        };
        for (NSUInteger i = 0; i < codes.count; i++) {
            SKHUDButton *b = [[SKHUDButton alloc] initWithFrame:CGRectZero];
            b.tag = [codes[i] integerValue];
            b.accessibilityLabel = titles[i];
            [self styleActionButton:b title:titles[i] image:[self icon:icons[codes[i]]]];
            [self installEditGestures:b];
            [self.buttons addObject:b];
            if (b.tag == SKPogoTag) self.pogoButton = b;
            [self addSubview:b];
        }

        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        if (![defaults boolForKey:@"SKProTouchV3"]) {
            [defaults setBool:YES forKey:@"SKGameplayControls"];
            [defaults setBool:NO  forKey:@"SKHideOptions"];
            [defaults setBool:YES forKey:@"SKHaptics"];
            [defaults setBool:YES forKey:@"SKPogoButton"];
            [defaults setInteger:0 forKey:@"SKStickMode"]; // 0 = Floating stick
            [defaults setInteger:0 forKey:@"SKInputMode"];
            [defaults setBool:YES forKey:@"SKProTouchV3"];
        }
        self.gameplay = [defaults boolForKey:@"SKGameplayControls"];
        self.showFPS = [defaults boolForKey:@"SKShowFPS"];
        self.hideOptions = [defaults boolForKey:@"SKHideOptions"];
        self.hapticsEnabled = [defaults boolForKey:@"SKHaptics"];
        self.pogoEnabled = [defaults boolForKey:@"SKPogoButton"];
        self.stickMode = [defaults integerForKey:@"SKStickMode"];
        self.inputMode = [defaults integerForKey:@"SKInputMode"];
        self.layoutMode = [defaults integerForKey:@"SKLayout"];

        self.modeButton = [[SKHUDButton alloc] initWithFrame:CGRectZero];
        [self.modeButton setImage:[self icon:@"PortOptionsGlyph"] forState:UIControlStateNormal];
        self.modeButton.tintColor = UIColor.whiteColor;
        self.modeButton.imageView.contentMode = UIViewContentModeScaleAspectFit;
        self.modeButton.backgroundColor = [UIColor colorWithWhite:0.06 alpha:0.35];
        self.modeButton.layer.cornerRadius = 11;
        self.modeButton.layer.borderWidth = 0.9;
        self.modeButton.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.45].CGColor;
        [self.modeButton addTarget:self action:@selector(showSettings) forControlEvents:UIControlEventTouchUpInside];
        self.modeButton.tag = -101;
        self.modeButton.accessibilityLabel = @"Port Options";
        [self installEditGestures:self.modeButton];
        [self addSubview:self.modeButton];

        self.fpsLabel = [UILabel new];
        self.fpsLabel.textColor = UIColor.whiteColor;
        self.fpsLabel.backgroundColor = UIColor.clearColor;
        self.fpsLabel.textAlignment = NSTextAlignmentRight;
        self.fpsLabel.layer.shadowColor = UIColor.blackColor.CGColor;
        self.fpsLabel.layer.shadowOpacity = 0.8;
        self.fpsLabel.layer.shadowRadius = 2;
        self.fpsLabel.layer.shadowOffset = CGSizeMake(0, 1);
        self.fpsLabel.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
        [self addSubview:self.fpsLabel];

        [self updateControllerPresence];
        __weak SKControls *weak = self;
        self.statusTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) {
            SKControls *v = weak;
            if (!v) { [timer invalidate]; return; }
            v.fpsLabel.text = [NSString stringWithFormat:@"%u FPS", ShimPresentedFPS()];
            if (!v.editing) {
                BOOL quiet = (v.hideOptions || [v shouldHideTouchControls]) && !v.panel;
                NSDictionary *entry = v.customLayouts[[v layoutKey:v.modeButton]];
                v.modeButton.alpha = quiet ? 0.03 : (entry[@"alpha"] ? [entry[@"alpha"] doubleValue] : 0.50);
            }
        }];
        self.poll = [CADisplayLink displayLinkWithTarget:self selector:@selector(controllerTick:)];
        [self.poll addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
        [self applyFPS];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(releaseAll) name:UIApplicationWillResignActiveNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(updateControllerPresence) name:GCControllerDidConnectNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(updateControllerPresence) name:GCControllerDidDisconnectNotification object:nil];
    }
    return self;
}

- (void)saveSettings {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setBool:self.gameplay forKey:@"SKGameplayControls"];
    [d setBool:self.showFPS forKey:@"SKShowFPS"];
    [d setBool:self.hideOptions forKey:@"SKHideOptions"];
    [d setBool:self.hapticsEnabled forKey:@"SKHaptics"];
    [d setBool:self.pogoEnabled forKey:@"SKPogoButton"];
    [d setInteger:self.stickMode forKey:@"SKStickMode"];
    [d setInteger:self.inputMode forKey:@"SKInputMode"];
    [d setInteger:self.layoutMode forKey:@"SKLayout"];
    [self setNeedsLayout];
}

- (void)applyFPS {
    int maxHz = (int)UIScreen.mainScreen.maximumFramesPerSecond;
    int fps = MIN(ShimTargetFPS(), maxHz >= 120 ? 120 : 60);
    self.poll.preferredFrameRateRange = CAFrameRateRangeMake(fps == 120 ? 80 : 60, fps, fps);
    Dl_info info = {0};
    if (dladdr((const void *)ShimPostVirtualKey, &info) && info.dli_fname) {
        NSString *path = [[@(info.dli_fname) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"libShim_CoreVideo.dylib"];
        void *h = dlopen(path.UTF8String, RTLD_LAZY | RTLD_NOLOAD);
        void (*setFPS)(int) = h ? dlsym(h, "ShimCVSetTargetFPS") : NULL;
        if (setFPS) setFPS(fps);
    }
}

- (void)changed:(UIControl *)c {
    [self releaseAll];
    switch (c.tag) {
        case 100: self.stickMode = ((UISegmentedControl *)c).selectedSegmentIndex; break;
        case 101: self.layoutMode = ((UISegmentedControl *)c).selectedSegmentIndex; break;
        case 102: self.gameplay = ((UISegmentedControl *)c).selectedSegmentIndex == 1; break;
        case 103: self.pogoEnabled = ((UISwitch *)c).on; break;
        case 104: self.hapticsEnabled = ((UISwitch *)c).on; break;
        case 105: self.showFPS = ((UISwitch *)c).on; break;
        case 106: self.hideOptions = ((UISwitch *)c).on; break;
        case 107:
            [NSUserDefaults.standardUserDefaults setInteger:((UISegmentedControl *)c).selectedSegmentIndex == 1 ? 120 : 60 forKey:@"SKTargetFPS"];
            [self applyFPS];
            break;
    }
    [self saveSettings];
}

- (void)closeSettings { [self.panel removeFromSuperview]; self.panel = nil; [self releaseAll]; [self setNeedsLayout]; }
- (void)addLabel:(NSString *)text stack:(UIStackView *)stack {
    UILabel *l = [UILabel new]; l.text = text; l.numberOfLines = 0; l.textColor = UIColor.whiteColor;
    l.font = [UIFont systemFontOfSize:14]; [stack addArrangedSubview:l];
}

- (void)showSettings {
    if (self.editing) return;
    [self releaseAll];
    if (self.panel) { [self closeSettings]; return; }
    self.modeButton.alpha = 1;
    self.panel = [UIView new];
    self.panel.backgroundColor = [UIColor colorWithWhite:0.07 alpha:0.96];
    self.panel.layer.cornerRadius = 18;
    self.panel.frame = CGRectInset(self.bounds, MAX(20, self.safeAreaInsets.left + 10), 12);
    [self addSubview:self.panel];
    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:self.panel.bounds];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.panel addSubview:scroll];
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical; stack.spacing = 10; stack.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:20],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-20],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:16],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-16],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-40]
    ]];
    [self addLabel:@"Silksong • 触屏操控与画面设置" stack:stack];
    NSArray *labels = @[@"左手方向模式", @"按键布局", @"控制模式（菜单可用 Jump 确认）", @"一键「下劈 (Pogo)」辅助键", @"轻触震动反馈 (Haptics)", @"显示实时帧率", @"隐藏设置按钮", @"目标刷新率"];
    for (NSInteger i = 0; i < 8; i++) {
        [self addLabel:labels[i] stack:stack];
        UIControl *control;
        if (i >= 3 && i <= 6) {
            UISwitch *v = [UISwitch new];
            v.on = (i == 3) ? self.pogoEnabled : (i == 4) ? self.hapticsEnabled : (i == 5) ? self.showFPS : self.hideOptions;
            control = v;
        } else {
            NSArray *names = (i == 0) ? @[@"浮动摇杆", @"固定摇杆", @"十字键 D-Pad"] :
                             (i == 1) ? @[@"标准右手", @"左手镜像", @"紧凑布局"] :
                             (i == 2) ? @[@"仅菜单键", @"完整游玩"] : @[@"60 Hz", @"120 Hz"];
            UISegmentedControl *v = [[UISegmentedControl alloc] initWithItems:names];
            v.backgroundColor = [UIColor colorWithWhite:0.85 alpha:1];
            v.selectedSegmentIndex = (i == 0) ? self.stickMode : (i == 1) ? self.layoutMode : (i == 2) ? self.gameplay : (ShimTargetFPS() == 120);
            if (i == 7) [v setEnabled:UIScreen.mainScreen.maximumFramesPerSecond >= 120 forSegmentAtIndex:1];
            control = v;
        }
        control.tag = 100 + i;
        [control addTarget:self action:@selector(changed:) forControlEvents:UIControlEventValueChanged];
        [stack addArrangedSubview:control];
    }
    UIButton *edit = [UIButton buttonWithType:UIButtonTypeSystem];
    [edit setTitle:@"自定义按键位置 / 大小 / 透明度" forState:UIControlStateNormal];
    [edit addTarget:self action:@selector(beginEditing) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:edit];
    [self addLabel:@"提示：浮动摇杆可在左半屏任意空白处触发；右手按键支持手指滑动连按（如 Jump 直接滑向 Attack/Dash）。" stack:stack];
    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
    [done setTitle:@"完成" forState:UIControlStateNormal];
    [done addTarget:self action:@selector(closeSettings) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:done];
    [self setNeedsLayout];
}

- (UIImage *)icon:(NSString *)name {
    if (!name) return nil;
    Dl_info info = {0};
    if (!dladdr((const void *)ShimPostVirtualKey, &info) || !info.dli_fname) return nil;
    NSString *app = [[@(info.dli_fname) stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    NSString *path = [[app stringByAppendingPathComponent:@"SilksongControls"] stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"png"]];
    UIImage *image = [UIImage imageWithContentsOfFile:path];
    if (!image) return HollowPublicGlyph(name);
    CGRect crop = CGRectMake(0, 0, 1, 1);
    if ([name isEqualToString:@"SuperDash"] || [name isEqualToString:@"QuickCast"]) crop = CGRectMake(0.07, 0.13, 0.86, 0.74);
    else if ([name isEqualToString:@"Options"]) crop = CGRectMake(0.10, 0.08, 0.80, 0.82);
    else if ([name isEqualToString:@"MapRectFantasy"]) crop = CGRectMake(0.15, 0.16, 0.70, 0.70);
    else if ([name isEqualToString:@"InventoryGlyph"]) crop = CGRectMake(0.18, 0.16, 0.70, 0.66);
    else if ([name isEqualToString:@"PortOptionsGlyph"]) crop = CGRectMake(0.13, 0.12, 0.74, 0.76);
    if (!CGRectEqualToRect(crop, CGRectMake(0, 0, 1, 1))) {
        size_t w = CGImageGetWidth(image.CGImage), h = CGImageGetHeight(image.CGImage);
        CGImageRef clipped = CGImageCreateWithImageInRect(image.CGImage, CGRectMake(crop.origin.x * w, crop.origin.y * h, crop.size.width * w, crop.size.height * h));
        if (clipped) { image = [UIImage imageWithCGImage:clipped]; CGImageRelease(clipped); }
    }
    return [image imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
}

- (CGFloat)normalBorder:(UIView *)v { return SKUtilityTag(v.tag) ? 0.9 : (v.tag == SKPogoTag ? 1.4 : 1.1); }
- (NSString *)layoutKey:(UIView *)v { return [NSString stringWithFormat:@"%ld.%@.%ld", (long)self.layoutMode, self.gameplay ? @"play" : @"menu", (long)v.tag]; }

- (void)applyCustom:(UIView *)v {
    NSDictionary *d = self.customLayouts[[self layoutKey:v]];
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height, m = MIN(W, H);
    if (d && W > 0 && H > 0) {
        CGFloat w = MAX(26, MIN(W, [d[@"w"] doubleValue] * m));
        CGFloat h = MAX(26, MIN(H, [d[@"h"] doubleValue] * m));
        CGFloat x = MAX(w / 2, MIN(W - w / 2, [d[@"x"] doubleValue] * W));
        CGFloat y = MAX(h / 2, MIN(H - h / 2, [d[@"y"] doubleValue] * H));
        v.bounds = CGRectMake(0, 0, w, h);
        v.center = CGPointMake(x, y);
    }
    if (!SKUtilityTag(v.tag) && v != self.stick) v.layer.cornerRadius = MIN(v.bounds.size.width, v.bounds.size.height) * 0.5;
    CGFloat defaultAlpha = SKUtilityTag(v.tag) ? 0.52 : 0.70;
    CGFloat alpha = d[@"alpha"] ? MAX(0.15, MIN(1.0, [d[@"alpha"] doubleValue])) : defaultAlpha;
    v.alpha = self.editing ? MAX(0.45, alpha) : alpha;
    if (v != self.modeButton && [d[@"hidden"] boolValue]) {
        if (self.editing) { if (!v.hidden) v.alpha = 0.25; }
        else v.hidden = YES;
    }
    if (self.editing && v == self.selectedControl) {
        v.layer.borderWidth = 2;
        v.layer.borderColor = UIColor.systemCyanColor.CGColor;
    }
}

- (void)storeCustom:(UIView *)v {
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height, m = MIN(W, H);
    if (m <= 0) return;
    NSMutableDictionary *d = [self.customLayouts[[self layoutKey:v]] mutableCopy] ?: [NSMutableDictionary new];
    d[@"x"] = @(v.center.x / W); d[@"y"] = @(v.center.y / H);
    d[@"w"] = @(v.bounds.size.width / m); d[@"h"] = @(v.bounds.size.height / m);
    if (!d[@"alpha"]) d[@"alpha"] = @(SKUtilityTag(v.tag) ? 0.52 : 0.70);
    self.customLayouts[[self layoutKey:v]] = d;
}

- (void)installEditGestures:(UIView *)v {
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragControl:)];
    pan.enabled = NO; pan.maximumNumberOfTouches = 1; [v addGestureRecognizer:pan];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(selectControl:)];
    tap.enabled = NO; [tap requireGestureRecognizerToFail:pan]; [v addGestureRecognizer:tap];
}

- (void)selectView:(UIView *)v {
    if (self.selectedControl) {
        self.selectedControl.layer.borderWidth = [self normalBorder:self.selectedControl];
        self.selectedControl.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.45].CGColor;
    }
    self.selectedControl = v; self.selectedBaseFrame = v.frame;
    v.layer.borderWidth = 2; v.layer.borderColor = UIColor.systemCyanColor.CGColor;
    self.editLabel.text = v.accessibilityLabel ?: @"Control";
    self.sizeSlider.value = v.bounds.size.width;
    NSDictionary *d = self.customLayouts[[self layoutKey:v]];
    self.opacitySlider.value = d[@"alpha"] ? [d[@"alpha"] floatValue] : 0.70;
    self.visibleSwitch.on = (v == self.modeButton) ? YES : ![d[@"hidden"] boolValue];
    self.visibleSwitch.enabled = (v != self.modeButton);
}

- (void)selectControl:(UITapGestureRecognizer *)g { if (self.editing) [self selectView:g.view]; }
- (void)dragControl:(UIPanGestureRecognizer *)g {
    if (!self.editing) return;
    UIView *v = g.view;
    if (g.state == UIGestureRecognizerStateBegan) { [self selectView:v]; self.dragStart = v.center; }
    CGPoint d = [g translationInView:self]; CGFloat w = v.bounds.size.width, h = v.bounds.size.height;
    v.center = CGPointMake(MAX(w / 2, MIN(self.bounds.size.width - w / 2, self.dragStart.x + d.x)),
                           MAX(h / 2, MIN(self.bounds.size.height - h / 2, self.dragStart.y + d.y)));
    [self storeCustom:v];
}

- (void)editValueChanged:(UIControl *)c {
    UIView *v = self.selectedControl; if (!v) return;
    [self storeCustom:v];
    NSMutableDictionary *d = [self.customLayouts[[self layoutKey:v]] mutableCopy];
    if (c == self.sizeSlider) {
        CGFloat aspect = v.bounds.size.height / MAX(1, v.bounds.size.width), w = self.sizeSlider.value;
        v.bounds = CGRectMake(0, 0, w, w * aspect);
        [self storeCustom:v];
        d = [self.customLayouts[[self layoutKey:v]] mutableCopy];
    }
    if (c == self.opacitySlider) d[@"alpha"] = @(self.opacitySlider.value);
    if (c == self.visibleSwitch) d[@"hidden"] = @(!self.visibleSwitch.on);
    self.customLayouts[[self layoutKey:v]] = d;
    [self setNeedsLayout];
}

- (UIButton *)editorButton:(NSString *)title action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal]; [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)beginEditing {
    [self closeSettings]; [self releaseAll]; self.layoutSnapshot = [self.customLayouts copy]; self.editing = YES;
    NSMutableArray *controls = [self.buttons mutableCopy]; [controls addObjectsFromArray:@[self.stick, self.modeButton]];
    for (UIView *v in controls) {
        v.userInteractionEnabled = YES;
        for (UIGestureRecognizer *g in v.gestureRecognizers) g.enabled = YES;
    }
    self.editorBar = [UIView new]; self.editorBar.backgroundColor = [UIColor colorWithWhite:0.04 alpha:0.94];
    self.editorBar.layer.cornerRadius = 12; [self addSubview:self.editorBar];
    UIStackView *stack = [UIStackView new]; stack.axis = UILayoutConstraintAxisVertical; stack.spacing = 4; stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.editorBar addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:self.editorBar.leadingAnchor constant:10],
        [stack.trailingAnchor constraintEqualToAnchor:self.editorBar.trailingAnchor constant:-10],
        [stack.topAnchor constraintEqualToAnchor:self.editorBar.topAnchor constant:6],
        [stack.bottomAnchor constraintEqualToAnchor:self.editorBar.bottomAnchor constant:-6]
    ]];
    UIStackView *top = [UIStackView new]; top.axis = UILayoutConstraintAxisHorizontal; top.spacing = 10;
    self.editLabel = [UILabel new]; self.editLabel.text = @"拖动调整位置 • 点击选中"; self.editLabel.textColor = UIColor.whiteColor; self.editLabel.font = [UIFont systemFontOfSize:12];
    [top addArrangedSubview:self.editLabel];
    [top addArrangedSubview:[self editorButton:@"重置" action:@selector(resetEditingLayout)]];
    [top addArrangedSubview:[self editorButton:@"取消" action:@selector(cancelEditing)]];
    [top addArrangedSubview:[self editorButton:@"保存" action:@selector(saveEditing)]];
    [stack addArrangedSubview:top];
    for (int i = 0; i < 2; i++) {
        UIStackView *row = [UIStackView new]; row.axis = UILayoutConstraintAxisHorizontal; row.spacing = 8;
        UILabel *label = [UILabel new]; label.text = i ? @"透明" : @"大小"; label.textColor = UIColor.whiteColor; label.font = [UIFont systemFontOfSize:12];
        [label.widthAnchor constraintEqualToConstant:36].active = YES; [row addArrangedSubview:label];
        UISlider *slider = [UISlider new]; slider.minimumValue = i ? 0.15 : 32; slider.maximumValue = i ? 1.0 : 220;
        [slider addTarget:self action:@selector(editValueChanged:) forControlEvents:UIControlEventValueChanged];
        [row addArrangedSubview:slider];
        if (i) {
            self.opacitySlider = slider;
            UILabel *visible = [UILabel new]; visible.text = @"显示"; visible.font = [UIFont systemFontOfSize:12]; visible.textColor = UIColor.whiteColor;
            [row addArrangedSubview:visible];
            self.visibleSwitch = [UISwitch new]; [self.visibleSwitch addTarget:self action:@selector(editValueChanged:) forControlEvents:UIControlEventValueChanged];
            [row addArrangedSubview:self.visibleSwitch];
        } else self.sizeSlider = slider;
        [stack addArrangedSubview:row];
    }
    [self setNeedsLayout]; [self layoutIfNeeded]; [self selectView:self.stick];
}

- (void)finishEditing {
    self.editing = NO; [self releaseAll];
    if (self.selectedControl) {
        self.selectedControl.layer.borderWidth = [self normalBorder:self.selectedControl];
        self.selectedControl.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.45].CGColor;
    }
    self.selectedControl = nil;
    for (UIView *v in self.buttons) { v.userInteractionEnabled = NO; for (UIGestureRecognizer *g in v.gestureRecognizers) g.enabled = NO; }
    self.stick.userInteractionEnabled = NO; for (UIGestureRecognizer *g in self.stick.gestureRecognizers) g.enabled = NO;
    for (UIGestureRecognizer *g in self.modeButton.gestureRecognizers) g.enabled = NO;
    [self.editorBar removeFromSuperview]; self.editorBar = nil; self.layoutSnapshot = nil; [self setNeedsLayout];
}

- (void)saveEditing { [NSUserDefaults.standardUserDefaults setObject:self.customLayouts forKey:@"SKCustomLayoutsV2"]; [self finishEditing]; }
- (void)cancelEditing { self.customLayouts = [self.layoutSnapshot mutableCopy] ?: [NSMutableDictionary new]; [self finishEditing]; }
- (void)resetEditingLayout {
    NSString *prefix = [NSString stringWithFormat:@"%ld.%@.", (long)self.layoutMode, self.gameplay ? @"play" : @"menu"];
    for (NSString *k in [self.customLayouts.allKeys copy]) if ([k hasPrefix:prefix]) [self.customLayouts removeObjectForKey:k];
    [self setNeedsLayout]; [self layoutIfNeeded];
    if (self.selectedControl) [self selectView:self.selectedControl];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat l = MAX(18, self.safeAreaInsets.left + 8);
    CGFloat r = self.bounds.size.width - MAX(18, self.safeAreaInsets.right + 8);
    CGFloat h = self.bounds.size.height;
    CGFloat b = MAX(14, self.safeAreaInsets.bottom + 8);
    CGFloat t = MAX(8, self.safeAreaInsets.top + 4);
    CGFloat u = (self.layoutMode == 2) ? 0.86 : 1.0;
    BOOL hideTouch = [self shouldHideTouchControls];

    // Left stick / D-Pad default position
    CGFloat stickSz = (self.stickMode == 2) ? 132 : 118;
    self.stick.hidden = NO;
    self.modeButton.hidden = NO;
    if (!self.stickTouch) {
        self.stick.frame = CGRectMake(l + 18, h - b - stickSz - 16, stickSz, stickSz);
    }
    // Minimal top-left options & utility pills
    self.modeButton.frame = CGRectMake(l, t + 6, 44, 34);

    // Ergonomic thumb-arc layout for right-hand combat controls
    for (SKHUDButton *v in self.buttons) {
        v.hidden = !self.gameplay;
        CGFloat x = 0, y = 0, w = 60, ht = 60;
        switch (v.tag) {
            case 36: x = r - 84; y = h - b - 74; w = 78; ht = 60; v.hidden = self.gameplay; break; // OK (menu only)
            case 53: x = r - 44; y = t + 6; w = 44; ht = 34; v.hidden = NO; break;                 // Pause (top right)
            case 46: x = r - 96; y = t + 6; w = 44; ht = 34; break;                                 // Map (top right)
            case 34: x = l + 52; y = t + 6; w = 44; ht = 34; break;                                 // Inventory (top left)

            // Primary thumb arc (bottom-right)
            case 7:  x = r - 152; y = h - b - 82;  w = 72; ht = 72; break; // Attack (primary thumb)
            case 6:  x = r - 76;  y = h - b - 116; w = 72; ht = 72; break; // Jump (primary thumb)
            case 8:  x = r - 70;  y = h - b - 190; w = 60; ht = 60; break; // Dash (upper right)
            case 0:  x = r - 224; y = h - b - 72;  w = 56; ht = 56; break; // Bind / Heal (inner left)

            // Secondary arc (skills, harpoon, needolin, pogo)
            case 3:  x = r - 146; y = h - b - 164; w = 56; ht = 56; break; // Skill / Tool
            case 1:  x = r - 216; y = h - b - 144; w = 54; ht = 54; break; // Harpoon
            case 2:  x = r - 138; y = h - b - 230; w = 50; ht = 50; break; // Needolin
            case 9:  x = r - 202; y = h - b - 212; w = 46; ht = 46; break; // Taunt / Challenge
            case SKPogoTag:
                x = r - 286; y = h - b - 102; w = 56; ht = 56;
                v.hidden = !self.gameplay || !self.pogoEnabled;
                break;
        }
        if (self.layoutMode == 2 && !SKUtilityTag(v.tag)) {
            x = r - (r - x) * u; y = h - b - (h - b - y) * u; w *= u; ht *= u;
        }
        v.frame = CGRectMake(x, y, w, ht);
        if (self.layoutMode == 1) { CGRect f = v.frame; f.origin.x = self.bounds.size.width - CGRectGetMaxX(f); v.frame = f; }
        [self applyCustom:v];
        if (hideTouch) v.hidden = YES;
    }
    if (self.layoutMode == 1 && !self.stickTouch) { CGRect f = self.stick.frame; f.origin.x = self.bounds.size.width - CGRectGetMaxX(f); self.stick.frame = f; }
    if (self.layoutMode == 1) { CGRect f = self.modeButton.frame; f.origin.x = self.bounds.size.width - CGRectGetMaxX(f); self.modeButton.frame = f; }

    if (!self.stickTouch) {
        [self applyCustom:self.stick];
        self.stickRestCenter = self.stick.center;
    }
    [self applyCustom:self.modeButton];
    if (hideTouch) self.stick.hidden = YES;
    if (!self.editing && !self.panel && (self.hideOptions || hideTouch)) self.modeButton.alpha = 0.03;

    // D-pad vs Stick visual geometry
    BOOL isDpad = (self.stickMode == 2);
    self.dpadCrossH.hidden = !isDpad;
    self.dpadCrossV.hidden = !isDpad;
    CGFloat sw = self.stick.bounds.size.width, sh = self.stick.bounds.size.height;
    if (isDpad) {
        CGFloat arm = sw * 0.28;
        self.dpadCrossH.frame = CGRectMake(sw * 0.08, (sh - arm) / 2, sw * 0.84, arm);
        self.dpadCrossV.frame = CGRectMake((sw - arm) / 2, sh * 0.08, arm, sh * 0.84);
    }
    self.stick.userInteractionEnabled = self.editing;
    if (!self.stickTouch) {
        self.knob.bounds = CGRectMake(0, 0, sw * (isDpad ? 0.24 : 0.34), sw * (isDpad ? 0.24 : 0.34));
        self.knob.center = CGPointMake(sw / 2, sh / 2);
    }

    self.fpsLabel.frame = CGRectMake(self.bounds.size.width / 2 - 45, t + 4, 90, 20);
    self.fpsLabel.hidden = !self.showFPS || self.editing;
    if (self.panel) { self.panel.frame = CGRectInset(self.bounds, MAX(20, self.safeAreaInsets.left + 10), 12); [self bringSubviewToFront:self.panel]; }
    if (self.editorBar) {
        CGFloat w = MIN(520, self.bounds.size.width - self.safeAreaInsets.left - self.safeAreaInsets.right - 24);
        self.editorBar.frame = CGRectMake((self.bounds.size.width - w) / 2, h - 116 - MAX(8, self.safeAreaInsets.bottom), w, 116);
        [self bringSubviewToFront:self.editorBar];
    }
}

- (SKHUDButton *)buttonAtPoint:(CGPoint)p {
    SKHUDButton *best = nil;
    CGFloat bestDist = CGFLOAT_MAX;
    for (SKHUDButton *b in self.buttons) {
        if (b.hidden || b.alpha < 0.05) continue;
        CGFloat slop = SKUtilityTag(b.tag) ? 8.0 : 12.0;
        CGRect hitRect = CGRectInset(b.frame, -slop, -slop);
        if (!CGRectContainsPoint(hitRect, p)) continue;
        CGFloat d = hypot(p.x - b.center.x, p.y - b.center.y);
        if (d < bestDist) { bestDist = d; best = b; }
    }
    return best;
}

- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)e {
    if (!self.editing && CGRectContainsPoint(CGRectInset(self.modeButton.frame, -8, -8), p)) {
        if (self.modeButton.alpha < 0.1) self.modeButton.alpha = 1;
        return self.modeButton;
    }
    if (self.panel) return [super hitTest:p withEvent:e] ?: self.panel;
    if (self.editing) return [super hitTest:p withEvent:e] ?: self;
    if ([self shouldHideTouchControls]) return nil;
    if ([self buttonAtPoint:p] || [self isPointInStickZone:p]) return self;
    return nil; // Pass through center/menu taps to AppKit mouse events
}

// Keep tag 46 as saved-layout identity; its action is QuickMap (Tab).
- (NSInteger)keyForButton:(UIButton *)b { return b.tag == 46 ? 48 : b.tag; }

- (void)updateStickFromTouch:(UITouch *)t {
    CGPoint p = [t locationInView:self.stick];
    CGFloat mid = self.stick.bounds.size.width / 2;
    CGFloat x = (p.x - mid) / (mid * 0.78), y = (p.y - mid) / (mid * 0.78);
    CGFloat d = hypot(x, y);
    if (d > 1.0) { x /= d; y /= d; }
    self.knob.center = CGPointMake(mid + x * mid * 0.62, mid + y * mid * 0.62);

    [self.stickKeys removeAllObjects];
    CGFloat deadzone = (self.stickMode == 2) ? 0.18 : 0.22;
    if (d >= deadzone) {
        // Polar angle sectors for clean 4-way + diagonal control (makes Down-Pogo crisp)
        double deg = atan2(y, x) * 180.0 / M_PI; // -180..180, +y is down
        if (deg > -67.5 && deg < 67.5)  [self.stickKeys addObject:@124]; // Right
        if (deg > 112.5 || deg < -112.5) [self.stickKeys addObject:@123]; // Left
        if (deg > 22.5  && deg < 157.5)  [self.stickKeys addObject:@125]; // Down
        if (deg < -22.5 && deg > -157.5) [self.stickKeys addObject:@126]; // Up
    }
    [self sync];
}

- (BOOL)isPointInStickZone:(CGPoint)p {
    if (self.stick.hidden) return NO;
    if (self.stickMode == 0) {
        // Floating stick: anywhere on the stick side (excluding top utility bar)
        if (p.y < self.safeAreaInsets.top + 52) return NO;
        BOOL isLeftHalf = (self.layoutMode == 1) ? (p.x > self.bounds.size.width * 0.52) : (p.x < self.bounds.size.width * 0.48);
        return isLeftHalf;
    }
    return CGRectContainsPoint(CGRectInset(self.stick.frame, -28, -28), p);
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e {
    if (self.editing || self.panel || [self shouldHideTouchControls]) return;
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        SKHUDButton *btn = [self buttonAtPoint:p];
        if (btn) {
            [self.activeButtonTouches setObject:btn forKey:t];
            if (self.hapticsEnabled) [self.haptic impactOccurred];
            [self rebuildButtonKeys];
            continue;
        }
        if (!self.stickTouch && [self isPointInStickZone:p]) {
            self.stickTouch = t;
            if (self.stickMode == 0) {
                CGFloat r = self.stick.bounds.size.width * 0.5;
                CGFloat cx = MAX(r + 8, MIN(self.bounds.size.width - r - 8, p.x));
                CGFloat cy = MAX(r + 48, MIN(self.bounds.size.height - r - 8, p.y));
                self.stick.center = CGPointMake(cx, cy);
            }
            [self updateStickFromTouch:t];
        }
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e {
    if (self.editing || self.panel) return;
    BOOL buttonsDirty = NO;
    for (UITouch *t in touches) {
        if (t == self.stickTouch) {
            [self updateStickFromTouch:t];
            continue;
        }
        SKHUDButton *prev = [self.activeButtonTouches objectForKey:t];
        CGPoint p = [t locationInView:self];
        SKHUDButton *curr = [self buttonAtPoint:p];
        if (curr != prev) {
            if (curr) {
                [self.activeButtonTouches setObject:curr forKey:t];
                if (self.hapticsEnabled) [self.haptic impactOccurred];
            } else {
                [self.activeButtonTouches removeObjectForKey:t];
            }
            buttonsDirty = YES;
        }
    }
    if (buttonsDirty) [self rebuildButtonKeys];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e {
    BOOL buttonsDirty = NO;
    for (UITouch *t in touches) {
        if (t == self.stickTouch) {
            self.stickTouch = nil;
            [self.stickKeys removeAllObjects];
            if (self.stickMode == 0 && !CGPointEqualToPoint(self.stickRestCenter, CGPointZero)) {
                self.stick.center = self.stickRestCenter;
            }
            self.knob.center = CGPointMake(self.stick.bounds.size.width / 2, self.stick.bounds.size.height / 2);
            [self sync];
        } else if ([self.activeButtonTouches objectForKey:t]) {
            [self.activeButtonTouches removeObjectForKey:t];
            buttonsDirty = YES;
        }
    }
    if (buttonsDirty) [self rebuildButtonKeys];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)e { [self touchesEnded:touches withEvent:e]; }

- (void)controllerTick:(CADisplayLink *)link {
    [self.padKeys removeAllObjects];
    if (self.panel || self.editing || self.inputMode == 2) { [self sync]; return; }
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) { [self sync]; return; }
    for (GCController *c in GCController.controllers) {
        GCExtendedGamepad *p = c.extendedGamepad;
        if (!p) continue;
        if (p.dpad.left.pressed || p.leftThumbstick.xAxis.value < -0.35) [self.padKeys addObject:@123];
        if (p.dpad.right.pressed || p.leftThumbstick.xAxis.value > 0.35) [self.padKeys addObject:@124];
        if (p.dpad.up.pressed || p.leftThumbstick.yAxis.value > 0.35) [self.padKeys addObject:@126];
        if (p.dpad.down.pressed || p.leftThumbstick.yAxis.value < -0.35) [self.padKeys addObject:@125];
        if (p.buttonA.pressed) [self.padKeys addObject:@6];
        if (p.buttonB.pressed) [self.padKeys addObject:@0];
        if (p.buttonX.pressed) [self.padKeys addObject:@7];
        if (p.buttonY.pressed) [self.padKeys addObject:@2];
        if (p.rightTrigger.pressed) [self.padKeys addObject:@8];
        if (p.leftTrigger.pressed) [self.padKeys addObject:@1];
        if (p.rightShoulder.pressed) [self.padKeys addObject:@3];
        if (p.leftShoulder.pressed) [self.padKeys addObject:@48];
        if (p.rightThumbstickButton.pressed) [self.padKeys addObject:@9];
        if (p.buttonMenu.pressed) [self.padKeys addObject:@53];
        if (p.buttonOptions.pressed) [self.padKeys addObject:@34];
        if ([p isKindOfClass:GCDualShockGamepad.class] && ((GCDualShockGamepad *)p).touchpadButton.pressed) [self.padKeys addObject:@34];
        if ([p isKindOfClass:GCDualSenseGamepad.class] && ((GCDualSenseGamepad *)p).touchpadButton.pressed) [self.padKeys addObject:@34];
    }
    [self sync];
}

- (void)dealloc { [self.poll invalidate]; [self.statusTimer invalidate]; [NSNotificationCenter.defaultCenter removeObserver:self]; }
@end

__attribute__((constructor)) static void SKInstallControls(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        __block SKControls *overlay;
        __block NSUInteger attempts = 0;
        [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *timer) {
            for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
                if (![s isKindOfClass:UIWindowScene.class]) continue;
                for (UIWindow *w in ((UIWindowScene *)s).windows) {
                    if (!w.isKeyWindow || !w.rootViewController.view) continue;
                    UIView *root = w.rootViewController.view;
                    if (!overlay) {
                        overlay = [[SKControls alloc] initWithFrame:root.bounds];
                        [root addSubview:overlay];
                        NSLog(@"SHIM Silksong Pro Touch controls installed");
                    }
                    [root bringSubviewToFront:overlay];
                    return;
                }
            }
            if (!overlay && ++attempts > 30) [timer invalidate];
        }];
    });
}
