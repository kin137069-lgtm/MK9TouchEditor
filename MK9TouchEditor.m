// MK9TouchEditor.m
//
// Injected dylib: adds a per-button move + resize editor to the MK9 iOS
// touch overlay (class MK9TouchOverlay). Hooks are installed with the
// public ObjC runtime API (method_setImplementation) — never by writing
// the method list directly, because this binary uses relative method
// lists with ptrauth-signed IMPs.
//
// What it does:
//  - Swizzles -controlLayout: calls the original, then applies the
//    built-in phone-like default layout (MK Mobile style: stick
//    bottom-left, face buttons as a big 2x2 cluster bottom-right,
//    shoulders small along the top-right, Back/Start small top-left)
//    plus any per-control overrides the user saved in the editor.
//    A saved override always wins; Reset restores the phone-like
//    default, not the stock controller layout.
//  - Swizzles -controlFrame: so a button can have its own drawn size
//    (the shared `size` field cannot express per-button sizes).
//  - Swizzles -hitTest:withEvent: so the gear button and editor panel
//    (subviews of the overlay) receive touches, and so every touch is
//    claimed by the overlay while edit mode is on.
//  - Swizzles the touch handlers: in edit mode a touch is editor input
//    (tap to select, drag to move) and the game never sees it.
//  - Swizzles -drawRect: to paint a highlight ring around the selected
//    control, and -layoutSubviews: to install/position the editor UI.
//  - Persists overrides in NSUserDefaults under
//    MK9TouchEditorLayoutV1. Edit mode itself is never persisted.
//
// Outside edit mode the game behaves exactly as stock: every swizzled
// method calls the original implementation unchanged. Button-action
// rebinding is deliberately NOT part of this tweak.

#import "MK9TouchEditor.h"
#import <objc/runtime.h>

NSString * const MK9TouchEditorDefaultsKey = @"MK9TouchEditorLayoutV1";

// ---------------------------------------------------------------------------
// Control ids
// ---------------------------------------------------------------------------
static const NSInteger MK9ControlStick = 100; // joystick
static const NSInteger MK9ControlNone  = -1;  // nothing selected

// ---------------------------------------------------------------------------
// Original IMPs (saved by the swizzle)
// ---------------------------------------------------------------------------
typedef MK9Layout (*MK9ControlLayoutFn)(id, SEL);
typedef CGRect    (*MK9ControlFrameFn)(id, SEL, NSInteger);
typedef UIView *  (*MK9HitTestFn)(id, SEL, CGPoint, UIEvent *);
typedef void      (*MK9TouchFn)(id, SEL, NSSet *, UIEvent *);
typedef void      (*MK9DrawRectFn)(id, SEL, CGRect);
typedef void      (*MK9VoidFn)(id, SEL);

static MK9ControlLayoutFn origControlLayout   = NULL;
static MK9ControlFrameFn  origControlFrame    = NULL;
static MK9HitTestFn       origHitTest         = NULL;
static MK9HitTestFn       origSuperHitTest    = NULL; // UIView's hitTest:
static MK9TouchFn         origTouchesBegan    = NULL;
static MK9TouchFn         origTouchesMoved    = NULL;
static MK9TouchFn         origTouchesEnded    = NULL;
static MK9TouchFn         origTouchesCancelled = NULL;
static MK9DrawRectFn      origDrawRect        = NULL;
static MK9VoidFn          origLayoutSubviews  = NULL;

// ---------------------------------------------------------------------------
// Editor state
// ---------------------------------------------------------------------------
static BOOL      gEditMode        = NO;
static NSInteger gSelectedControl = MK9ControlNone; // 4..13, 100 = stick
static BOOL      gDragging        = NO;
static UITouch  *gDragTouch       = nil;
static CGPoint   gDragStartPoint  = {0, 0}; // (CGPointZero is not a compile-time constant)
static CGFloat   gDragStartDX     = 0;
static CGFloat   gDragStartDY     = 0;

// Overrides: key (@"4".."13", @"stick") ->
//            @{@"dx": NSNumber, @"dy": NSNumber, @"scale": NSNumber}
static NSMutableDictionary<NSString *, NSMutableDictionary *> *gOverrides = nil;

// The single overlay instance (weak; set when the editor UI is installed).
static __weak UIView *gOverlay = nil;

// Associated-object keys for the editor UI subviews.
static const char kGearKey;
static const char kPanelKey;
static const char kSliderKey;
static const char kTitleKey;

// ---------------------------------------------------------------------------
// Persistence
// ---------------------------------------------------------------------------
static NSString *KeyForControl(NSInteger control) {
    if (control == MK9ControlStick) return @"stick";
    return [NSString stringWithFormat:@"%ld", (long)control];
}

static NSString *NameForControl(NSInteger control) {
    switch (control) {
        case 4:  return @"A";
        case 5:  return @"B";
        case 6:  return @"X";
        case 7:  return @"Y";
        case 8:  return @"LB";
        case 9:  return @"RB";
        case 10: return @"LT";
        case 11: return @"RT";
        case 12: return @"Back";
        case 13: return @"Start";
        case MK9ControlStick: return @"Joystick";
        default: return @"?";
    }
}

static void LoadOverrides(void) {
    if (gOverrides) return;
    gOverrides = [NSMutableDictionary dictionary];
    NSDictionary *saved =
        [[NSUserDefaults standardUserDefaults] dictionaryForKey:MK9TouchEditorDefaultsKey];
    for (NSString *key in saved) {
        NSDictionary *v = saved[key];
        if (![v isKindOfClass:[NSDictionary class]]) continue;
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        entry[@"dx"]    = v[@"dx"]    ?: @0;
        entry[@"dy"]    = v[@"dy"]    ?: @0;
        entry[@"scale"] = v[@"scale"] ?: @1;
        gOverrides[key] = entry;
    }
}

static void SaveOverrides(void) {
    if (!gOverrides) return;
    [[NSUserDefaults standardUserDefaults] setObject:gOverrides
                                               forKey:MK9TouchEditorDefaultsKey];
}

static NSDictionary *OverrideForControl(NSInteger control) {
    LoadOverrides();
    return gOverrides[KeyForControl(control)];
}

// Effective values are defined below (built-in phone-like defaults);
// forward-declared here because ScaleForControl is used above them.
static CGFloat EffectiveDX(NSInteger control);
static CGFloat EffectiveDY(NSInteger control);
static CGFloat EffectiveScale(NSInteger control);

static CGFloat ScaleForControl(NSInteger control) {
    return EffectiveScale(control);
}

static void SetOverride(NSInteger control, CGFloat dx, CGFloat dy, CGFloat scale) {
    LoadOverrides();
    NSString *key = KeyForControl(control);
    NSMutableDictionary *entry = gOverrides[key];
    if (!entry) {
        entry = [NSMutableDictionary dictionary];
        gOverrides[key] = entry;
    }
    entry[@"dx"]    = @(dx);
    entry[@"dy"]    = @(dy);
    entry[@"scale"] = @(scale);
}

static void RemoveOverride(NSInteger control) {
    LoadOverrides();
    [gOverrides removeObjectForKey:KeyForControl(control)];
}

// ---------------------------------------------------------------------------
// Built-in phone-like default layout (MK Mobile style)
//
// The stock layout spreads all 10 buttons across the screen like a
// physical controller. The default below rearranges them the way a
// normal phone fighting game does: joystick bottom-left, the four face
// buttons as one big 2x2 cluster bottom-right, the four shoulder
// buttons small in a row along the top-right, Back/Start small
// top-left next to the gear button. Values are (dx, dy, scale) in
// points relative to the stock layout on iPhone 11 Pro landscape
// (896x414 pt, safe area L44/R44/T0/B21, stock size 54 pt):
//   stick (168,287) scale 1.15; face cluster 2x2 centred ~(730,310),
//   75 pt buttons; shoulders top-right row y=37, 43 pt; Back/Start
//   top-left y=37, 40 pt.
// These apply when the user has NO saved override for a control, so
// Reset / Reset all restores this layout instead of the stock one.
// A saved override always wins over the default.
static BOOL MK9DefaultOverride(NSInteger control, CGFloat *dx, CGFloat *dy, CGFloat *scale) {
    switch (control) {
        case MK9ControlStick: *dx = 0;    *dy = 0;    *scale = 1.15; return YES;
        case 4:  *dx = 44;   *dy = -2;   *scale = 1.39; return YES; // A, bottom-right
        case 5:  *dx = -18;  *dy = -15;  *scale = 1.39; return YES; // B, top-right
        case 6:  *dx = 22;   *dy = 61;   *scale = 1.39; return YES; // X, bottom-left
        case 7:  *dx = -40;  *dy = 47;   *scale = 1.39; return YES; // Y, top-left
        case 8:  *dx = 459;  *dy = 0;    *scale = 0.80; return YES; // LB, top-right row
        case 9:  *dx = 0;    *dy = 0;    *scale = 0.80; return YES; // RB, top-right row
        case 10: *dx = 459;  *dy = 0;    *scale = 0.80; return YES; // LT, top-right row
        case 11: *dx = 0;    *dy = 0;    *scale = 0.80; return YES; // RT, top-right row
        case 12: *dx = -353; *dy = -318; *scale = 0.75; return YES; // Back, top-left
        case 13: *dx = -333; *dy = -318; *scale = 0.75; return YES; // Start, top-left
        default: return NO;
    }
}

// Effective value for a control: the saved override if one exists,
// otherwise the built-in phone-like default.
static CGFloat EffectiveDX(NSInteger control) {
    NSDictionary *o = OverrideForControl(control);
    if (o) return [o[@"dx"] doubleValue];
    CGFloat dx, dy, scale;
    return MK9DefaultOverride(control, &dx, &dy, &scale) ? dx : 0;
}

static CGFloat EffectiveDY(NSInteger control) {
    NSDictionary *o = OverrideForControl(control);
    if (o) return [o[@"dy"] doubleValue];
    CGFloat dx, dy, scale;
    return MK9DefaultOverride(control, &dx, &dy, &scale) ? dy : 0;
}

static CGFloat EffectiveScale(NSInteger control) {
    NSDictionary *o = OverrideForControl(control);
    if (o) return [o[@"scale"] doubleValue];
    CGFloat dx, dy, scale;
    return MK9DefaultOverride(control, &dx, &dy, &scale) ? scale : 1.0;
}

// ---------------------------------------------------------------------------
// Swizzled implementations
// ---------------------------------------------------------------------------

// -controlLayout returns the 120-byte struct by value (indirect return
// via x8 on arm64). Declaring the replacement with the same return type
// makes the compiler handle the ABI on both entry and on the call to
// the original IMP.
static MK9Layout MK9ControlLayout(id self, SEL _cmd) {
    MK9Layout layout = origControlLayout(self, _cmd);
    LoadOverrides();
    for (NSInteger i = 4; i <= 13; i++) {
        layout.points[i].x += EffectiveDX(i);
        layout.points[i].y += EffectiveDY(i);
    }
    CGFloat stickScale = EffectiveScale(MK9ControlStick);
    for (NSInteger i = 0; i <= 3; i++) {
        layout.points[i].x += EffectiveDX(MK9ControlStick);
        layout.points[i].y += EffectiveDY(MK9ControlStick);
    }
    // Joystick size follows `pitch` (base radius, knob travel and
    // dead zone are all pitch-derived), so scaling pitch scales it.
    if (stickScale > 0) layout.pitch *= stickScale;
    return layout;
}

// -controlFrame: also returns a struct (CGRect, 32 bytes) by value.
static CGRect MK9ControlFrame(id self, SEL _cmd, NSInteger index) {
    CGRect frame = origControlFrame(self, _cmd, index);
    if (index < 4 || index > 13) return frame;
    CGFloat scale = ScaleForControl(index);
    if (scale == 1.0) return frame;
    MK9Layout layout = MK9ControlLayout(self, @selector(controlLayout));
    CGFloat side = layout.size * scale;
    CGFloat cx = CGRectGetMidX(frame);
    CGFloat cy = CGRectGetMidY(frame);
    return CGRectMake(cx - side / 2.0, cy - side / 2.0, side, side);
}

// Which control (if any) is at point `p` in the overlay's coordinates,
// using the overridden layout. Buttons first, then the joystick base.
static NSInteger ControlAtPoint(id self, CGPoint p) {
    MK9Layout layout = MK9ControlLayout(self, @selector(controlLayout));
    for (NSInteger i = 4; i <= 13; i++) {
        CGFloat scale  = ScaleForControl(i);
        CGFloat side   = layout.size * scale;
        CGFloat margin = 10.0;
        CGRect f = CGRectMake(layout.points[i].x - side / 2.0 - margin,
                              layout.points[i].y - side / 2.0 - margin,
                              side + 2.0 * margin,
                              side + 2.0 * margin);
        if (CGRectContainsPoint(f, p)) return i;
    }
    CGFloat cx = layout.points[0].x;
    CGFloat cy = layout.points[2].y;
    CGFloat r  = 1.48 * layout.pitch; // joystick base radius
    CGFloat dx = p.x - cx, dy = p.y - cy;
    if (dx * dx + dy * dy <= r * r) return MK9ControlStick;
    return MK9ControlNone;
}

static UIView *MK9HitTest(id self, SEL _cmd, CGPoint point, UIEvent *event) {
    // UIView's own hitTest: first, so subviews (gear button, editor
    // panel) still receive their touches in both modes.
    UIView *sub = origSuperHitTest ? origSuperHitTest(self, _cmd, point, event) : nil;
    if (sub == nil) return nil;
    if (sub != self) return sub; // a subview claimed the touch
    if (gEditMode) return self;  // in edit mode the overlay takes all touches
    return origHitTest(self, _cmd, point, event);
}

// ---------------------------------------------------------------------------
// Editor UI (forward declarations; implementation below)
// ---------------------------------------------------------------------------
static void MK9EnsureEditorUI(id self);
static void MK9LayoutEditorUI(id self);
static void MK9RefreshEditorUI(id self);

static void MK9TouchesBegan(id self, SEL _cmd, NSSet *touches, UIEvent *event) {
    if (!gEditMode) {
        origTouchesBegan(self, _cmd, touches, event);
        return;
    }
    if (gDragging) return; // one drag at a time
    UITouch *touch = [touches anyObject];
    if (!touch) return;
    CGPoint p = [touch locationInView:(UIView *)self];
    NSInteger hit = ControlAtPoint(self, p);
    gSelectedControl = hit;
    if (hit != MK9ControlNone) {
        gDragging = YES;
        gDragTouch = touch;
        gDragStartPoint = p;
        // Effective values (saved override or phone-like default), so
        // dragging a control starts from where it is drawn, not from
        // the stock position.
        gDragStartDX = EffectiveDX(hit);
        gDragStartDY = EffectiveDY(hit);
    } else {
        gDragging = NO;
        gDragTouch = nil;
    }
    MK9RefreshEditorUI(self);
    [(UIView *)self setNeedsDisplay];
}

static void MK9TouchesMoved(id self, SEL _cmd, NSSet *touches, UIEvent *event) {
    if (!gEditMode) {
        origTouchesMoved(self, _cmd, touches, event);
        return;
    }
    if (!gDragging || !gDragTouch) return;
    if (![touches containsObject:gDragTouch]) return;
    CGPoint p = [gDragTouch locationInView:(UIView *)self];
    CGFloat dx = gDragStartDX + (p.x - gDragStartPoint.x);
    CGFloat dy = gDragStartDY + (p.y - gDragStartPoint.y);
    SetOverride(gSelectedControl, dx, dy, ScaleForControl(gSelectedControl));
    [(UIView *)self setNeedsDisplay];
}

static void MK9TouchesEnded(id self, SEL _cmd, NSSet *touches, UIEvent *event) {
    if (!gEditMode) {
        origTouchesEnded(self, _cmd, touches, event);
        return;
    }
    if (gDragging && gDragTouch && [touches containsObject:gDragTouch]) {
        gDragging = NO;
        gDragTouch = nil;
        SaveOverrides();
    }
    [(UIView *)self setNeedsDisplay];
}

static void MK9TouchesCancelled(id self, SEL _cmd, NSSet *touches, UIEvent *event) {
    if (!gEditMode) {
        if (origTouchesCancelled) origTouchesCancelled(self, _cmd, touches, event);
        return;
    }
    if (gDragging && gDragTouch && [touches containsObject:gDragTouch]) {
        gDragging = NO;
        gDragTouch = nil;
        SaveOverrides();
    }
    [(UIView *)self setNeedsDisplay];
}

static void MK9DrawRect(id self, SEL _cmd, CGRect rect) {
    origDrawRect(self, _cmd, rect);
    MK9EnsureEditorUI(self);
    if (!gEditMode || gSelectedControl == MK9ControlNone) return;
    MK9Layout layout = MK9ControlLayout(self, @selector(controlLayout));
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    CGContextSaveGState(ctx);
    CGContextSetStrokeColorWithColor(ctx, [UIColor yellowColor].CGColor);
    CGContextSetLineWidth(ctx, 3.0);
    if (gSelectedControl == MK9ControlStick) {
        CGFloat cx = layout.points[0].x;
        CGFloat cy = layout.points[2].y;
        CGFloat r  = 1.48 * layout.pitch;
        CGContextStrokeEllipseInRect(ctx, CGRectMake(cx - r, cy - r, 2.0 * r, 2.0 * r));
    } else {
        CGFloat side = layout.size * ScaleForControl(gSelectedControl);
        CGFloat cx = layout.points[gSelectedControl].x;
        CGFloat cy = layout.points[gSelectedControl].y;
        CGRect f = CGRectMake(cx - side / 2.0, cy - side / 2.0, side, side);
        CGContextStrokeEllipseInRect(ctx, CGRectInset(f, -4, -4));
    }
    CGContextRestoreGState(ctx);
}

static void MK9LayoutSubviews(id self, SEL _cmd) {
    origLayoutSubviews(self, _cmd);
    MK9EnsureEditorUI(self);
    MK9LayoutEditorUI(self);
}

// ---------------------------------------------------------------------------
// Editor UI: gear button + slider panel
// ---------------------------------------------------------------------------

@interface MK9TouchEditor : NSObject
+ (instancetype)shared;
- (void)toggleEditMode:(UIButton *)sender;
- (void)sliderChanged:(UISlider *)sender;
- (void)resetSelected:(UIButton *)sender;
- (void)resetAll:(UIButton *)sender;
@end

@implementation MK9TouchEditor

+ (instancetype)shared {
    static MK9TouchEditor *instance = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ instance = [[MK9TouchEditor alloc] init]; });
    return instance;
}

- (void)toggleEditMode:(UIButton *)sender {
    gEditMode = !gEditMode;
    if (!gEditMode) {
        gDragging = NO;
        gDragTouch = nil;
        gSelectedControl = MK9ControlNone;
        SaveOverrides();
    }
    [sender setTitle:gEditMode ? @"Done" : @"\u2699" forState:UIControlStateNormal];
    MK9RefreshEditorUI(gOverlay);
    [gOverlay setNeedsDisplay];
}

- (void)sliderChanged:(UISlider *)sender {
    if (gSelectedControl == MK9ControlNone || !gOverlay) return;
    CGFloat dx = EffectiveDX(gSelectedControl);
    CGFloat dy = EffectiveDY(gSelectedControl);
    SetOverride(gSelectedControl, dx, dy, sender.value);
    SaveOverrides();
    [gOverlay setNeedsDisplay];
    MK9RefreshEditorUI(gOverlay);
}

- (void)resetSelected:(UIButton *)sender {
    (void)sender;
    if (gSelectedControl == MK9ControlNone || !gOverlay) return;
    RemoveOverride(gSelectedControl);
    SaveOverrides();
    [gOverlay setNeedsDisplay];
    MK9RefreshEditorUI(gOverlay);
}

- (void)resetAll:(UIButton *)sender {
    (void)sender;
    LoadOverrides();
    [gOverrides removeAllObjects];
    SaveOverrides();
    if (gOverlay) {
        [gOverlay setNeedsDisplay];
        MK9RefreshEditorUI(gOverlay);
    }
}

@end

static void MK9EnsureEditorUI(id self) {
    UIView *overlay = (UIView *)self;
    gOverlay = overlay;
    if (objc_getAssociatedObject(self, &kGearKey)) return;

    // Gear button, top-left corner.
    UIButton *gear = [UIButton buttonWithType:UIButtonTypeCustom];
    gear.frame = CGRectMake(8, 8, 44, 44);
    [gear setTitle:@"\u2699" forState:UIControlStateNormal];
    gear.titleLabel.font = [UIFont systemFontOfSize:24];
    gear.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.35];
    gear.layer.cornerRadius = 10;
    gear.layer.masksToBounds = YES;
    [gear addTarget:[MK9TouchEditor shared]
             action:@selector(toggleEditMode:)
   forControlEvents:UIControlEventTouchUpInside];
    [overlay addSubview:gear];
    objc_setAssociatedObject(self, &kGearKey, gear, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    // Editor panel, top-center. Hidden until edit mode is on.
    UIView *panel = [[UIView alloc] initWithFrame:CGRectMake(0, 8, 340, 104)];
    panel.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.6];
    panel.layer.cornerRadius = 12;
    panel.layer.masksToBounds = YES;
    panel.hidden = YES;

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(8, 6, 324, 20)];
    title.textAlignment = NSTextAlignmentCenter;
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont systemFontOfSize:14];
    title.text = @"Tap a button to move / resize it";
    [panel addSubview:title];
    objc_setAssociatedObject(self, &kTitleKey, title, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UISlider *slider = [[UISlider alloc] initWithFrame:CGRectMake(16, 30, 308, 30)];
    slider.minimumValue = 0.5;
    slider.maximumValue = 2.0;
    slider.value = 1.0;
    slider.continuous = YES;
    slider.enabled = NO;
    [slider addTarget:[MK9TouchEditor shared]
               action:@selector(sliderChanged:)
     forControlEvents:UIControlEventValueChanged];
    [panel addSubview:slider];
    objc_setAssociatedObject(self, &kSliderKey, slider, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem];
    reset.frame = CGRectMake(16, 66, 140, 30);
    [reset setTitle:@"Reset" forState:UIControlStateNormal];
    [reset setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [reset addTarget:[MK9TouchEditor shared]
              action:@selector(resetSelected:)
    forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:reset];

    UIButton *resetAll = [UIButton buttonWithType:UIButtonTypeSystem];
    resetAll.frame = CGRectMake(184, 66, 140, 30);
    [resetAll setTitle:@"Reset all" forState:UIControlStateNormal];
    [resetAll setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    [resetAll addTarget:[MK9TouchEditor shared]
                 action:@selector(resetAll:)
       forControlEvents:UIControlEventTouchUpInside];
    [panel addSubview:resetAll];

    [overlay addSubview:panel];
    objc_setAssociatedObject(self, &kPanelKey, panel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    MK9LayoutEditorUI(self);
    MK9RefreshEditorUI(self);
}

static void MK9LayoutEditorUI(id self) {
    UIView *overlay = (UIView *)self;
    UIView *panel = objc_getAssociatedObject(self, &kPanelKey);
    if (panel) {
        CGFloat w = overlay.bounds.size.width;
        panel.frame = CGRectMake((w - 340.0) / 2.0, 8, 340, 104);
    }
}

static void MK9RefreshEditorUI(id self) {
    if (!self) return;
    UIView *panel = objc_getAssociatedObject(self, &kPanelKey);
    UISlider *slider = objc_getAssociatedObject(self, &kSliderKey);
    UILabel *title = objc_getAssociatedObject(self, &kTitleKey);
    if (panel) panel.hidden = !gEditMode;
    if (slider) {
        slider.enabled = (gSelectedControl != MK9ControlNone);
        if (gSelectedControl != MK9ControlNone) {
            slider.value = (float)ScaleForControl(gSelectedControl);
        }
    }
    if (title) {
        if (!gEditMode) {
            title.text = @"";
        } else if (gSelectedControl == MK9ControlNone) {
            title.text = @"Tap a button to move / resize it";
        } else {
            title.text = [NSString stringWithFormat:@"%@ — drag to move, slider to resize",
                          NameForControl(gSelectedControl)];
        }
    }
}

// ---------------------------------------------------------------------------
// Hook installation
// ---------------------------------------------------------------------------

static BOOL MethodDefinedOnClass(Class cls, SEL sel) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL found = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel) { found = YES; break; }
    }
    free(methods);
    return found;
}

static void Swizzle(Class cls, SEL sel, IMP newImp, IMP *origOut) {
    if (!MethodDefinedOnClass(cls, sel)) {
        NSLog(@"[MK9TouchEditor] method not defined on MK9TouchOverlay: %@",
              NSStringFromSelector(sel));
        return;
    }
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    *origOut = method_setImplementation(m, newImp);
}

static BOOL gHooksInstalled = NO;

static void InstallHooks(void) {
    if (gHooksInstalled) return;
    Class cls = objc_getClass("MK9TouchOverlay");
    if (!cls) return; // caller retries

    Method superHit = class_getInstanceMethod([UIView class],
                                              @selector(hitTest:withEvent:));
    if (superHit) {
        origSuperHitTest = (MK9HitTestFn)method_getImplementation(superHit);
    }

    Swizzle(cls, @selector(controlLayout),
            (IMP)MK9ControlLayout, (IMP *)&origControlLayout);
    Swizzle(cls, @selector(controlFrame:),
            (IMP)MK9ControlFrame, (IMP *)&origControlFrame);
    Swizzle(cls, @selector(hitTest:withEvent:),
            (IMP)MK9HitTest, (IMP *)&origHitTest);
    Swizzle(cls, @selector(touchesBegan:withEvent:),
            (IMP)MK9TouchesBegan, (IMP *)&origTouchesBegan);
    Swizzle(cls, @selector(touchesMoved:withEvent:),
            (IMP)MK9TouchesMoved, (IMP *)&origTouchesMoved);
    Swizzle(cls, @selector(touchesEnded:withEvent:),
            (IMP)MK9TouchesEnded, (IMP *)&origTouchesEnded);
    Swizzle(cls, @selector(touchesCancelled:withEvent:),
            (IMP)MK9TouchesCancelled, (IMP *)&origTouchesCancelled);
    Swizzle(cls, @selector(drawRect:),
            (IMP)MK9DrawRect, (IMP *)&origDrawRect);
    Swizzle(cls, @selector(layoutSubviews),
            (IMP)MK9LayoutSubviews, (IMP *)&origLayoutSubviews);

    gHooksInstalled = YES;
    LoadOverrides();
    NSLog(@"[MK9TouchEditor] hooks installed");
}

static void TryInstallHooks(void) {
    if (gHooksInstalled) return;
    if (!objc_getClass("MK9TouchOverlay")) {
        // The game image may not have registered its classes yet.
        // Retry briefly on the main queue; the overlay is created by
        // the game after load, so a short delay is harmless.
        static int attempts = 0;
        if (attempts < 40) {
            attempts++;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(0.25 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                TryInstallHooks();
            });
        } else {
            NSLog(@"[MK9TouchEditor] MK9TouchOverlay class not found");
        }
        return;
    }
    InstallHooks();
}

__attribute__((constructor)) static void MK9TouchEditorInit(void) {
    TryInstallHooks();
}
