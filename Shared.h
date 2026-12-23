// Messages between the CarPlay part (Tweak.x) and the SpringBoard part (SpringBoard.x).
// Darwin notifications carry a single 64-bit number, so the sidebar state is packed into one.

#import <Foundation/Foundation.h>
#import <notify.h>

// Normal builds log only startup and problems, to the tweak's own files. VERBOSE=1 also logs every
// layout and view tree, and copies all lines to the system log.
#ifndef VERBOSE
#define VERBOSE 0
#endif
#define SBDebug(...) do { if (VERBOSE) SBLog(__VA_ARGS__); } while (0)

#define CSH_STRING_(x) #x
#define CSH_STRING(x) CSH_STRING_(x)
#define kVersion CSH_STRING(TWEAK_VERSION)

// CarPlay -> SpringBoard: the sidebar was hidden or shown.
#define kStateNotification "com.andre.carplaysidebarhide.state"
// SpringBoard -> CarPlay: the hidden sidebar's edge was touched over a CarBridge app.
#define kRevealNotification "com.andre.carplaysidebarhide.reveal"

static const NSTimeInterval kSlideSeconds = 0.35;
static const CGFloat kEdgeStripThickness = 16.0;

typedef struct {
	BOOL hidden;
	CGRectEdge edge;
	CGFloat thickness;
} CSHState;

static inline uint64_t CSHPack(CSHState state) {
	return (state.hidden ? 1 : 0) | (uint64_t)state.edge << 1 | (uint64_t)llround(state.thickness * 100) << 8;
}

static inline CSHState CSHUnpack(uint64_t value) {
	return (CSHState){ (value & 1) != 0, (CGRectEdge)(value >> 1 & 3), (value >> 8) / 100.0 };
}
