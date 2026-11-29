// MK9TouchEditor.h
//
// Per-button move + resize editor for the MK9 iOS touch overlay.
// The overlay is one ObjC class (MK9TouchOverlay) whose -controlLayout
// returns a 120-byte struct: 14 float CGPoints + one shared `size` +
// one shared `pitch`. There are no per-button values in the game code,
// so this tweak swizzles -controlLayout / -controlFrame: at runtime and
// applies per-control overrides stored in NSUserDefaults.
//
// Control indices (match the overlay's layout):
//   0-3  joystick zone (center = points[0].x, points[2].y)
//   4=A 5=B 6=X 7=Y 8=LB 9=RB 10=LT 11=RT 12=Back 13=Start

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

typedef struct {
    float x;
    float y;
} MK9Point;

typedef struct {
    MK9Point points[14]; // 14 x 8 = 112 bytes
    float size;          // offset 0x70 — shared button diameter
    float pitch;         // offset 0x74 — shared spacing unit (1.15 x size)
} MK9Layout;             // 120 bytes total

// NSUserDefaults key. Value: dictionary keyed by control index
// (@"4".."13", @"stick"), each @{@"dx": NSNumber, @"dy": NSNumber,
// @"scale": NSNumber} in points, relative to the stock layout.
extern NSString * const MK9TouchEditorDefaultsKey;
