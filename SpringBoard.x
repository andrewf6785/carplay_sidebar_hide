// CarPlay Sidebar Auto-Hide, SpringBoard part: makes CarBridge apps use the freed space.
//
// CarBridge draws its apps in a SpringBoard window on the car screen, right next to the sidebar, so
// CarPlay's own layout never reaches them. When the CarPlay part reports the sidebar hidden, the app's
// view is scaled to cover the sidebar's area too, and restored when the sidebar returns.
//
// Nothing is hooked, and nothing runs until CarPlay reports a hidden sidebar.
// The approach (find the view by position, scale it) follows CarPlayFull by adrielmendes28 (MIT).

#import <UIKit/UIKit.h>
#import <sys/stat.h>
#import "Shared.h"

@interface UIWindow (CSHPrivate)
+ (NSArray<UIWindow *> *)allWindowsIncludingInternalWindows:(BOOL)internal onlyVisibleWindows:(BOOL)visible;
@end

static CSHState gState;
static NSTimer *gTimer;
static __weak UIView *gAppView;             // the view currently scaled
static CGAffineTransform gOriginalTransform;
static CGAffineTransform gAppliedTransform;
static UIView *gEdgeView;
static int gStateToken;
static int gTicks;                          // since the sidebar was last hidden
static int gFailures;

#pragma mark - Log

static FILE *gLogFile;

static void SBLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void SBLog(NSString *format, ...) {
	va_list args;
	va_start(args, format);
	NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
	va_end(args);
	if (VERBOSE) NSLog(@"[SidebarHide] %@", line);
	if (!gLogFile) {
		// Keep earlier sessions unless the file has grown large.
		const char *path = "/var/mobile/Documents/carplaysidebarhide-springboard.log";
		struct stat info;
		gLogFile = fopen(path, stat(path, &info) == 0 && info.st_size > 256 * 1024 ? "w" : "a");
	}
	if (!gLogFile || ftell(gLogFile) > 512 * 1024) return;
	fprintf(gLogFile, "%.2f %s\n", CFAbsoluteTimeGetCurrent(), line.UTF8String);
	fflush(gLogFile);
}

static void SBLogTree(UIView *view, int depth, int *lines) {
	if (depth > 20 || (*lines)++ > 300) return;
	SBLog(@"%*s%@ %@%@%@", depth * 2, "", NSStringFromClass(view.class), NSStringFromCGRect([view convertRect:view.bounds toView:nil]),
	      CGAffineTransformIsIdentity(view.transform) ? @"" : [@" transform " stringByAppendingString:NSStringFromCGAffineTransform(view.transform)],
	      view.hidden ? @" hidden" : view.alpha < 0.01 ? @" transparent" : @"");
	for (UIView *subview in view.subviews) SBLogTree(subview, depth + 1, lines);
}

#pragma mark - Finding the CarBridge app

static UIScreen *SBScreen(UIWindow *window) {
	return window.windowScene.screen ?: window.screen;
}

static NSArray<UIWindow *> *SBCarWindows(void) {
	if (![UIWindow respondsToSelector:@selector(allWindowsIncludingInternalWindows:onlyVisibleWindows:)]) return @[];
	NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
	for (UIWindow *window in [UIWindow allWindowsIncludingInternalWindows:YES onlyVisibleWindows:NO]) {
		UIScreen *screen = SBScreen(window);
		if (screen && screen != UIScreen.mainScreen) [windows addObject:window];
	}
	return windows;
}

// Is this exactly the area beside the sidebar?
static BOOL SBIsBesideSidebar(CGRect rect, CGRect screen) {
	CGRect sidebar, area;
	CGRectDivide(screen, &sidebar, &area, gState.thickness, gState.edge);
	if (gState.edge == CGRectMinXEdge || gState.edge == CGRectMaxXEdge) {
		return fabs(CGRectGetMinX(rect) - CGRectGetMinX(area)) < 3 && fabs(CGRectGetMaxX(rect) - CGRectGetMaxX(area)) < 3 && rect.size.height > area.size.height * 0.8;
	}
	return fabs(CGRectGetMinY(rect) - CGRectGetMinY(area)) < 3 && fabs(CGRectGetMaxY(rect) - CGRectGetMaxY(area)) < 3 && rect.size.width > area.size.width * 0.8;
}

// Does this view show an app? Either CarBridge's own class or one of the system's scene host views.
static BOOL SBShowsApp(UIView *view) {
	Class bridged = NSClassFromString(@"CBBridgedUIAppView");
	for (UIView *parent = view; parent && bridged; parent = parent.superview) {
		if ([parent isKindOfClass:bridged]) return YES;
	}
	NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:view];
	for (NSUInteger index = 0; index < queue.count && index < 500; index++) {
		NSString *name = NSStringFromClass(queue[index].class);
		if (bridged && [queue[index] isKindOfClass:bridged]) return YES;
		if ([name containsString:@"LayerHost"] || [name containsString:@"SceneView"] || [name containsString:@"ScenePresentation"]) return YES;
		[queue addObjectsFromArray:queue[index].subviews];
	}
	return NO;
}

static UIView *SBFindAppView(NSArray<UIWindow *> *windows) {
	for (UIWindow *window in windows) {
		if (window.hidden) continue;
		CGRect screen = SBScreen(window).bounds;
		NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithArray:window.subviews];
		// Outermost match first, so everything belonging to the app is scaled together.
		for (NSUInteger index = 0; index < queue.count && index < 2000; index++) {
			UIView *view = queue[index];
			if (view.hidden || view.alpha < 0.01 || view == gEdgeView) continue;
			if (SBIsBesideSidebar([view convertRect:view.bounds toView:nil], screen) && SBShowsApp(view)) return view;
			[queue addObjectsFromArray:view.subviews];
		}
	}
	return nil;
}

// Without this, a failed search would leave no trace of what was on the car screen.
static void SBLogNothingFound(NSArray<UIWindow *> *windows) {
	static int logged;
	if (!VERBOSE || logged++ >= 6) return;
	SBLog(@"no app found beside the sidebar; %lu car windows, %lu screens", (unsigned long)windows.count, (unsigned long)UIScreen.screens.count);
	for (UIWindow *window in windows) {
		int lines = 0;
		SBLog(@"window %@ level %.0f, screen %@:", NSStringFromClass(window.class), window.windowLevel, NSStringFromCGRect(SBScreen(window).bounds));
		SBLogTree(window, 1, &lines);
	}
}

#pragma mark - Touching the edge brings the sidebar back

@interface CSHEdgeView : UIView
@end

@implementation CSHEdgeView
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
	notify_post(kRevealNotification);
}
@end

static void SBShowEdgeView(UIWindow *window) {
	CGRect strip, rest;
	CGRectDivide(SBScreen(window).bounds, &strip, &rest, kEdgeStripThickness, gState.edge);
	if (!gEdgeView) {
		gEdgeView = [CSHEdgeView new];
		// Fully transparent views may not receive touches.
		gEdgeView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.01];
	}
	if (gEdgeView.superview != window) [window addSubview:gEdgeView];
	if (window.subviews.lastObject != gEdgeView) [window bringSubviewToFront:gEdgeView];
	gEdgeView.frame = [window convertRect:strip fromView:nil];
}

#pragma mark - Scaling

static void SBAnimate(void (^changes)(void)) {
	[UIView animateWithDuration:kSlideSeconds delay:0
	                    options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
	                 animations:changes completion:nil];
}

static void SBRestore(void) {
	[gEdgeView removeFromSuperview];
	UIView *view = gAppView;
	gAppView = nil;
	// If CarBridge changed the transform meanwhile, its value wins.
	if (!view || !CGAffineTransformEqualToTransform(view.transform, gAppliedTransform)) return;
	CGAffineTransform original = gOriginalTransform;
	SBAnimate(^{ view.transform = original; });
}

static void SBStretch(UIView *view) {
	UIView *superview = view.superview;
	UIWindow *window = view.window;
	if (!superview || !window) return;
	CGRect screen = SBScreen(window).bounds;
	CGRect rect = [view convertRect:view.bounds toView:nil];
	BOOL horizontal = gState.edge == CGRectMinXEdge || gState.edge == CGRectMaxXEdge;
	CGRect wanted = horizontal ? CGRectMake(0, rect.origin.y, screen.size.width, rect.size.height)
	                           : CGRectMake(rect.origin.x, 0, rect.size.width, screen.size.height);

	// Work in the superview's coordinates, on top of any transform CarBridge already uses.
	CGRect from = [superview convertRect:rect fromView:nil];
	CGRect to = [superview convertRect:wanted fromView:nil];
	if (from.size.width < 1 || from.size.height < 1) return;
	CGFloat sx = to.size.width / from.size.width;
	CGFloat sy = to.size.height / from.size.height;
	// The view transforms around this point of its superview.
	CGPoint anchor = view.layer.position;
	CGFloat dx = CGRectGetMidX(to) - anchor.x - sx * (CGRectGetMidX(from) - anchor.x);
	CGFloat dy = CGRectGetMidY(to) - anchor.y - sy * (CGRectGetMidY(from) - anchor.y);
	CGAffineTransform original = view.transform;
	CGAffineTransform stretched = CGAffineTransformConcat(original, CGAffineTransformMake(sx, 0, 0, sy, dx, dy));

	// Check the result before showing it.
	__block CGRect result;
	[UIView performWithoutAnimation:^{
		view.transform = stretched;
		result = [view convertRect:view.bounds toView:nil];
		view.transform = original;
	}];
	static int logged;
	if (VERBOSE && logged++ < 3) {
		int lines = 0;
		SBLog(@"car window %@ level %.0f:", NSStringFromClass(window.class), window.windowLevel);
		SBLogTree(window, 1, &lines);
	}
	SBDebug(@"%@ %@ -> %@ (wanted %@)", NSStringFromClass(view.class), NSStringFromCGRect(rect), NSStringFromCGRect(result), NSStringFromCGRect(wanted));
	if (fabs(result.origin.x - wanted.origin.x) > 2 || fabs(result.origin.y - wanted.origin.y) > 2 ||
	    fabs(result.size.width - wanted.size.width) > 2 || fabs(result.size.height - wanted.size.height) > 2) {
		// The app may still be opening, so try again a few times.
		SBDebug(@"unexpected result, leaving the app as it is");
		if (++gFailures >= 10) {
			SBLog(@"gave up stretching %@: %@ would become %@, wanted %@", NSStringFromClass(view.class), NSStringFromCGRect(rect), NSStringFromCGRect(result), NSStringFromCGRect(wanted));
			[gTimer invalidate];
			gTimer = nil;
		}
		return;
	}
	gAppView = view;
	gOriginalTransform = original;
	gAppliedTransform = stretched;
	SBAnimate(^{ view.transform = stretched; });
	SBShowEdgeView(window);
}

#pragma mark - State

static void SBTick(void) {
	@try {
		UIView *view = gAppView;
		// Still in place and still scaled: only keep the edge strip on top.
		if (view.window && !view.hidden && CGAffineTransformEqualToTransform(view.transform, gAppliedTransform)) {
			SBShowEdgeView(view.window);
			return;
		}
		if (view) SBRestore();
		gAppView = nil;
		[gEdgeView removeFromSuperview];
		NSArray<UIWindow *> *windows = SBCarWindows();
		view = SBFindAppView(windows);
		gTicks++;
		if (view) SBStretch(view);
		else if (gTicks == 4 || gTicks == 40) SBLogNothingFound(windows);
	} @catch (NSException *exception) {
		SBLog(@"exception: %@", exception);
		[gTimer invalidate];
		gTimer = nil;
	}
}

static void SBStateChanged(void) {
	uint64_t value = 0;
	notify_get_state(gStateToken, &value);
	CSHState state = CSHUnpack(value);
	if (state.hidden == gState.hidden) return;
	gState = state;
	[gTimer invalidate];
	gTimer = nil;
	SBDebug(@"sidebar %@ (edge %d, %.1f points), CarBridge %@", state.hidden ? @"hidden" : @"shown", (int)state.edge, state.thickness,
	      NSClassFromString(@"CBBridgedUIAppView") ? @"found" : @"not found");
	if (!state.hidden) {
		SBRestore();
		return;
	}
	if (state.thickness <= 0) return;
	gTicks = 0;
	gFailures = 0;
	// Only while the sidebar is hidden: a CarBridge app may open or be replaced meanwhile.
	gTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) { SBTick(); }];
	SBTick();
}

%ctor {
	notify_register_dispatch(kStateNotification, &gStateToken, dispatch_get_main_queue(), ^(int token) { SBStateChanged(); });
	dispatch_async(dispatch_get_main_queue(), ^{
		SBLog(@"---- %s loaded in SpringBoard", kVersion);
		// SpringBoard may have restarted while the sidebar was hidden.
		SBStateChanged();
	});
}
