// CarPlay Sidebar Auto-Hide
//
// Hides the CarPlay sidebar (clock, dock icons, home button) after 7 seconds without
// interaction and lets the rest of CarPlay use the freed space.
//
// This file runs inside the CarPlay process (com.apple.CarPlayApp). CarBridge apps are drawn by
// SpringBoard instead; see SpringBoard.x. How it works:
//   DBDashboardLayoutEngine        reports how much room the sidebar takes. While hidden we report
//                                  none, and CarPlay's own layout code does the rest.
//   DBDashboard                    owns the windows and app scenes; asked to re-layout on each change.
//   DBDashboardRootViewController  home screen / app container; laid out again in the same animation.
//   DBRootStatusBarViewController  the sidebar itself (it contains DBStatusBarViewController).
//
// The hooks are installed by hand instead of with %hook so that every private method's signature
// is checked first. If this iOS version doesn't match, the tweak logs it and stays inactive
// instead of crashing CarPlay.

#import <UIKit/UIKit.h>
#import <UIKit/UIGestureRecognizerSubclass.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/NSUserDefaults+Private.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <sys/stat.h>
#import "Shared.h"

static NSString *const kPrefsDomain = @"com.andre.carplaysidebarhide";
#define kPrefsNotification CFSTR("com.andre.carplaysidebarhide/preferences.changed")

static const NSTimeInterval kIdleSeconds = 7.0;
// Wait for a tap to finish before moving anything, so the tapped icon doesn't slide away.
static const NSTimeInterval kRevealDelay = 0.3;

// make LOAD_ONLY=1: only checks the private API and logs it. Hooks nothing, changes nothing.
#ifndef LOAD_ONLY
#define LOAD_ONLY 0
#endif

static BOOL gEnabled = YES;
static BOOL gHooksReady;
static BOOL gCollapsed;
static int gBypass;                 // > 0: layout hooks report CarPlay's real values
static __weak id gDashboard;
static __weak id gEngine;
static UIEdgeInsets gBarInsets;     // room the sidebar normally takes (one edge is non-zero)
static CGRect gShownFrame;          // sidebar window frame while visible
static BOOL gEngineDrivesFrame;     // sidebar window frame == layout engine's statusBarWindowFrame
static NSUInteger gHideGeneration;
static NSUInteger gRevealGeneration;
static BOOL gTouchDown;
static BOOL gRevealAfterTouch;
static CFTimeInterval gTouchDownTime;

static void SBHide(void);
static void SBShow(NSString *reason);

#pragma mark - Log

static FILE *gLogFile;
static NSString *gLogDirectory;

static void SBLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void SBLog(NSString *format, ...) {
	va_list args;
	va_start(args, format);
	NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
	va_end(args);
	if (VERBOSE) NSLog(@"[SidebarHide] %@", line);
	if (!gLogFile) return;
	fprintf(gLogFile, "%.2f %s\n", CFAbsoluteTimeGetCurrent(), line.UTF8String);
	fflush(gLogFile);
}

static void SBOpenLog(void) {
	for (NSString *dir in @[ @"/var/mobile/Documents", @"/var/mobile/Library/Logs", NSTemporaryDirectory() ]) {
		NSString *path = [dir stringByAppendingPathComponent:@"carplaysidebarhide.log"];
		struct stat info;
		BOOL tooBig = stat(path.fileSystemRepresentation, &info) == 0 && info.st_size > 512 * 1024;
		gLogFile = fopen(path.fileSystemRepresentation, tooBig ? "w" : "a");
		if (gLogFile) {
			gLogDirectory = dir;
			SBDebug(@"---- log file: %@", path);
			return;
		}
	}
	SBLog(@"no writable log location");
}

#pragma mark - Automatic shutoff

// CarPlay dying right after launch would break every connection to the car. Each launch adds one to a
// counter file, and surviving kSurvivalSeconds clears it. After kMaxFailedLaunches the tweak stays off
// until the switch in Settings is changed.
static const NSTimeInterval kSurvivalSeconds = 30.0;
static const int kMaxFailedLaunches = 2;

static NSString *SBCounterPath(void) {
	return [gLogDirectory stringByAppendingPathComponent:@"carplaysidebarhide.launches"];
}

static void SBClearFailedLaunches(void) {
	if (gLogDirectory) unlink(SBCounterPath().fileSystemRepresentation);
}

static BOOL SBLaunchAllowed(void) {
	if (!gLogDirectory) {
		SBLog(@"can't track failed launches here, staying off to be safe");
		return NO;
	}
	int failed = 0;
	FILE *file = fopen(SBCounterPath().fileSystemRepresentation, "r");
	if (file) {
		if (fscanf(file, "%d", &failed) != 1) failed = 0;
		fclose(file);
	}
	if (failed >= kMaxFailedLaunches) {
		SBLog(@"SHUT OFF: CarPlay ended early %d times in a row. Turn the switch off and on to retry.", failed);
		return NO;
	}
	file = fopen(SBCounterPath().fileSystemRepresentation, "w");
	if (!file) {
		SBLog(@"can't write the launch counter, staying off to be safe");
		return NO;
	}
	fprintf(file, "%d", failed + 1);
	fclose(file);
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kSurvivalSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		SBDebug(@"still running after %.0f seconds", kSurvivalSeconds);
		SBClearFailedLaunches();
	});
	return YES;
}

#pragma mark - Private API helpers

static id SBGet(id object, NSString *name) {
	if (!object) return nil;
	SEL selector = NSSelectorFromString(name);
	Method method = class_getInstanceMethod(object_getClass(object), selector);
	if (method) {
		char type[8] = {0};
		method_getReturnType(method, type, sizeof(type));
		if (type[0] == '@') return ((id (*)(id, SEL))objc_msgSend)(object, selector);
	}
	Ivar ivar = class_getInstanceVariable(object_getClass(object), [@"_" stringByAppendingString:name].UTF8String);
	const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
	return (type && type[0] == '@') ? object_getIvar(object, ivar) : nil;
}

static BOOL SBCall(id object, NSString *name) {
	SEL selector = NSSelectorFromString(name);
	if (![object respondsToSelector:selector]) return NO;
	((void (*)(id, SEL))objc_msgSend)(object, selector);
	return YES;
}

static BOOL SBGetRect(id object, NSString *name, CGRect *rect) {
	SEL selector = NSSelectorFromString(name);
	if (![object respondsToSelector:selector]) return NO;
	*rect = ((CGRect (*)(id, SEL))objc_msgSend)(object, selector);
	return YES;
}

static BOOL SBGetInsets(id object, NSString *name, UIEdgeInsets *insets) {
	SEL selector = NSSelectorFromString(name);
	if (![object respondsToSelector:selector]) return NO;
	*insets = ((UIEdgeInsets (*)(id, SEL))objc_msgSend)(object, selector);
	return YES;
}

// Replaces a method only if it exists with exactly the expected return type and argument count.
static BOOL SBHook(NSString *className, NSString *name, const char *returnType, unsigned int arguments, IMP replacement, IMP *original) {
	Class cls = NSClassFromString(className);
	SEL selector = NSSelectorFromString(name);
	Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
	if (!method) {
		SBLog(@"MISSING -[%@ %@]", className, name);
		return NO;
	}
	char *actual = method_copyReturnType(method);
	BOOL matches = actual && strncmp(actual, returnType, strlen(returnType)) == 0 && method_getNumberOfArguments(method) == arguments + 2;
	if (!matches) SBLog(@"MISMATCH -[%@ %@] %s", className, name, method_getTypeEncoding(method));
	free(actual);
	if (!matches) return NO;
	if (LOAD_ONLY) {
		SBDebug(@"ok -[%@ %@] %s", className, name, method_getTypeEncoding(method));
		return YES;
	}

	*original = method_getImplementation(method);
	// Adds an override if the method is inherited, so the superclass is left alone.
	if (!class_addMethod(cls, selector, replacement, method_getTypeEncoding(method))) {
		method_setImplementation(class_getInstanceMethod(cls, selector), replacement);
	}
	return YES;
}

#pragma mark - Layout engine hooks

static BOOL SBActive(id engine) {
	return gCollapsed && gBypass == 0 && engine == gEngine;
}

static CGRect SBOffscreen(CGRect frame) {
	// A window much larger than the bar only has to move by the bar's thickness.
	if (gBarInsets.left > 0) {
		CGFloat distance = frame.size.width > gBarInsets.left * 3 ? gBarInsets.left : MAX(frame.size.width, gBarInsets.left);
		return CGRectOffset(frame, -distance, 0);
	}
	if (gBarInsets.right > 0) {
		CGFloat distance = frame.size.width > gBarInsets.right * 3 ? gBarInsets.right : MAX(frame.size.width, gBarInsets.right);
		return CGRectOffset(frame, distance, 0);
	}
	if (gBarInsets.bottom > 0) {
		CGFloat distance = frame.size.height > gBarInsets.bottom * 3 ? gBarInsets.bottom : MAX(frame.size.height, gBarInsets.bottom);
		return CGRectOffset(frame, 0, distance);
	}
	CGFloat distance = frame.size.height > gBarInsets.top * 3 ? gBarInsets.top : MAX(frame.size.height, gBarInsets.top);
	return CGRectOffset(frame, 0, -distance);
}

static CGFloat SBStripEdge(CGFloat value, CGFloat bar) {
	return bar > 0 && fabs(value - bar) <= 1.0 ? 0 : value;
}

// Most values follow statusBarInsets by themselves. If one ignores it (same result with and without
// our override) but still contains the sidebar's thickness, remove that here.
static UIEdgeInsets SBAdjust(UIEdgeInsets current, UIEdgeInsets real) {
	if (!UIEdgeInsetsEqualToEdgeInsets(current, real)) return current;
	return UIEdgeInsetsMake(SBStripEdge(current.top, gBarInsets.top), SBStripEdge(current.left, gBarInsets.left),
	                        SBStripEdge(current.bottom, gBarInsets.bottom), SBStripEdge(current.right, gBarInsets.right));
}

static UIEdgeInsets (*origStatusBarInsets)(id, SEL);
static UIEdgeInsets newStatusBarInsets(id self, SEL _cmd) {
	return SBActive(self) ? UIEdgeInsetsZero : origStatusBarInsets(self, _cmd);
}

static UIEdgeInsets (*origRootInsets)(id, SEL);
static UIEdgeInsets newRootInsets(id self, SEL _cmd) {
	UIEdgeInsets current = origRootInsets(self, _cmd);
	if (!SBActive(self)) return current;
	gBypass++;
	UIEdgeInsets real = origRootInsets(self, _cmd);
	gBypass--;
	return SBAdjust(current, real);
}

static UIEdgeInsets (*origHomeInsets)(id, SEL);
static UIEdgeInsets newHomeInsets(id self, SEL _cmd) {
	UIEdgeInsets current = origHomeInsets(self, _cmd);
	if (!SBActive(self)) return current;
	gBypass++;
	UIEdgeInsets real = origHomeInsets(self, _cmd);
	gBypass--;
	return SBAdjust(current, real);
}

static UIEdgeInsets (*origAppInsets)(id, SEL, id);
static UIEdgeInsets newAppInsets(id self, SEL _cmd, id application) {
	UIEdgeInsets current = origAppInsets(self, _cmd, application);
	if (!SBActive(self)) return current;
	gBypass++;
	UIEdgeInsets real = origAppInsets(self, _cmd, application);
	gBypass--;
	return SBAdjust(current, real);
}

// The sidebar keeps its real size; it is only moved off screen while hidden.
static CGRect (*origBarWindowFrame)(id, SEL);
static CGRect newBarWindowFrame(id self, SEL _cmd) {
	gBypass++;
	CGRect frame = origBarWindowFrame(self, _cmd);
	gBypass--;
	return SBActive(self) ? SBOffscreen(frame) : frame;
}

static CGRect (*origBarHostWindowFrame)(id, SEL);
static CGRect newBarHostWindowFrame(id self, SEL _cmd) {
	gBypass++;
	CGRect frame = origBarHostWindowFrame(self, _cmd);
	gBypass--;
	return frame;
}

static CGRect (*origBarHostSceneFrame)(id, SEL);
static CGRect newBarHostSceneFrame(id self, SEL _cmd) {
	gBypass++;
	CGRect frame = origBarHostSceneFrame(self, _cmd);
	gBypass--;
	return frame;
}

#pragma mark - Idle timer and activity

static void SBScheduleHide(void) {
	NSUInteger generation = ++gHideGeneration;
	if (!gEnabled || !gHooksReady) return;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kIdleSeconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		if (generation == gHideGeneration) SBHide();
	});
}

static BOOL SBTouchInProgress(void) {
	return gTouchDown && CACurrentMediaTime() - gTouchDownTime < 30;
}

// Any interaction restarts the 7 seconds and, if the sidebar is hidden, brings it back.
static void SBActivity(NSTimeInterval delay, NSString *reason) {
	SBScheduleHide();
	if (!gCollapsed) return;
	NSUInteger generation = ++gRevealGeneration;
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		if (generation != gRevealGeneration) return;
		if (SBTouchInProgress()) gRevealAfterTouch = YES;
		else SBShow(reason);
	});
}

// Watches touches without ever claiming them: it fails at once, so apps get every touch as usual.
@interface CSHTouchObserver : UIGestureRecognizer <UIGestureRecognizerDelegate>
@property (nonatomic) BOOL revealsImmediately;
@end

@implementation CSHTouchObserver
- (instancetype)init {
	if ((self = [super initWithTarget:nil action:NULL])) {
		self.cancelsTouchesInView = NO;
		self.delaysTouchesBegan = NO;
		self.delaysTouchesEnded = NO;
		self.delegate = self;
	}
	return self;
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
	if (self.revealsImmediately) SBShow(@"edge touch");
	else SBActivity(kRevealDelay, @"touch");
	self.state = UIGestureRecognizerStateFailed;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)recognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
	return YES;
}
@end

static CSHTouchObserver *gSystemObserver;
static id gObservedDisplay;
static UIWindow *gEdgeStrip;

static id SBGestureManager(void) {
	Class cls = NSClassFromString(@"_UISystemGestureManager");
	return [cls respondsToSelector:NSSelectorFromString(@"sharedInstance")] ? ((id (*)(id, SEL))objc_msgSend)(cls, NSSelectorFromString(@"sharedInstance")) : nil;
}

// Apps such as Maps run in their own process, so their touches are only visible as system gestures.
static void SBInstallTouchObserver(void) {
	if (gSystemObserver) return;
	id manager = SBGestureManager();
	id display = SBGet(SBGet(gDashboard, @"environmentConfiguration"), @"displayIdentity");
	if (!display) {
		UIWindow *window = SBGet(gDashboard, @"mainWindow");
		display = SBGet(window.windowScene.screen ?: window.screen, @"displayIdentity");
	}
	SEL add = NSSelectorFromString(@"addGestureRecognizer:toDisplayWithIdentity:");
	if (!display || ![manager respondsToSelector:add]) {
		SBLog(@"system touch observer unavailable (manager %d, display %d); edge strip only for apps", manager != nil, display != nil);
		return;
	}
	gSystemObserver = [CSHTouchObserver new];
	gObservedDisplay = display;
	((void (*)(id, SEL, id, id))objc_msgSend)(manager, add, gSystemObserver, display);
	SBDebug(@"system touch observer installed");
}

static void SBRemoveTouchObserver(void) {
	if (!gSystemObserver) return;
	id manager = SBGestureManager();
	SEL remove = NSSelectorFromString(@"removeGestureRecognizer:fromDisplayWithIdentity:");
	if ([manager respondsToSelector:remove]) {
		((void (*)(id, SEL, id, id))objc_msgSend)(manager, remove, gSystemObserver, gObservedDisplay);
	}
	gSystemObserver = nil;
	gObservedDisplay = nil;
}

// Invisible strip where the sidebar was: touching it always brings the sidebar back.
static void SBSetEdgeStripVisible(BOOL visible) {
	if (!visible) {
		gEdgeStrip.hidden = YES;
		return;
	}
	UIWindow *mainWindow = SBGet(gDashboard, @"mainWindow");
	UIWindow *hostWindow = SBGet(gDashboard, @"statusBarHostWindow");
	UIWindowScene *scene = mainWindow.windowScene;
	if (!scene) {
		SBLog(@"no window scene for the edge strip");
		return;
	}
	if (gEdgeStrip.windowScene != scene) {
		gEdgeStrip.hidden = YES;
		gEdgeStrip = [[UIWindow alloc] initWithWindowScene:scene];
		// Fully transparent windows don't receive touches.
		gEdgeStrip.backgroundColor = [UIColor colorWithWhite:0 alpha:0.01];
		CSHTouchObserver *observer = [CSHTouchObserver new];
		observer.revealsImmediately = YES;
		[gEdgeStrip addGestureRecognizer:observer];
	}
	CGRect area = mainWindow.frame;
	CGRect strip, rest;
	CGRectEdge edge = gBarInsets.left > 0 ? CGRectMinXEdge : gBarInsets.right > 0 ? CGRectMaxXEdge : gBarInsets.bottom > 0 ? CGRectMaxYEdge : CGRectMinYEdge;
	CGRectDivide(area, &strip, &rest, kEdgeStripThickness, edge);
	gEdgeStrip.frame = strip;
	gEdgeStrip.windowLevel = MAX(mainWindow.windowLevel, hostWindow.windowLevel) + 1;
	gEdgeStrip.hidden = NO;
}

#pragma mark - Hide / show

static void SBLogLayout(NSString *title) {
	if (!VERBOSE) return;
	id engine = gEngine;
	SBLog(@"== %@", title);
	for (NSString *name in @[ @"statusBarInsets", @"rootViewControllerContentInsets", @"homeViewControllerInsets" ]) {
		UIEdgeInsets insets;
		if (SBGetInsets(engine, name, &insets)) SBLog(@"  %@ %@", name, NSStringFromUIEdgeInsets(insets));
	}
	for (NSString *name in @[ @"mainWindowFrame", @"statusBarWindowFrame", @"statusBarHostWindowFrame", @"statusBarHostSceneFrame" ]) {
		CGRect rect;
		if (SBGetRect(engine, name, &rect)) SBLog(@"  %@ %@", name, NSStringFromCGRect(rect));
	}
	for (NSString *name in @[ @"mainWindow", @"statusBarWindow", @"statusBarHostWindow" ]) {
		UIWindow *window = SBGet(gDashboard, name);
		SBLog(@"  %@: %@ %@ level %.0f hidden %d", name, NSStringFromClass(window.class), NSStringFromCGRect(window.frame), window.windowLevel, window.hidden);
	}
	UIViewController *root = SBGet(gDashboard, @"rootViewController");
	for (NSString *name in @[ @"contentView", @"baseContainerView", @"stackedContainerView" ]) {
		UIView *view = SBGet(root, name);
		SBLog(@"  root.%@ %@", name, NSStringFromCGRect([view convertRect:view.bounds toView:nil]));
	}
	UIView *homeView = [SBGet(root, @"homeViewController") viewIfLoaded];
	SBLog(@"  home screen %@ safe area %@", NSStringFromCGRect([homeView convertRect:homeView.bounds toView:nil]), NSStringFromUIEdgeInsets(homeView.safeAreaInsets));
}

static void SBLayoutTree(UIViewController *controller) {
	[controller.viewIfLoaded setNeedsUpdateConstraints];
	[controller.viewIfLoaded setNeedsLayout];
	for (UIViewController *child in controller.childViewControllers) SBLayoutTree(child);
}

static void SBApplyLayout(void (^completion)(void)) {
	id dashboard = gDashboard;
	id engine = gEngine;
	UIWindow *barWindow = SBGet(dashboard, @"statusBarWindow");
	UIViewController *root = SBGet(dashboard, @"rootViewController");

	CGRect barFrame = gCollapsed ? SBOffscreen(gShownFrame) : gShownFrame;
	if (gEngineDrivesFrame) SBGetRect(engine, @"statusBarWindowFrame", &barFrame);

	[UIView animateWithDuration:kSlideSeconds delay:0
	                    options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
	                 animations:^{
		@try {
			static dispatch_once_t once;
			BOOL frames = SBCall(dashboard, @"_updateWindowFrames");
			if (!CGRectEqualToRect(barWindow.frame, barFrame)) barWindow.frame = barFrame;
			BOOL home = SBCall(root, @"_updateHomeConstraints");
			SBLayoutTree(root);
			[root.viewIfLoaded layoutIfNeeded];
			BOOL scenes = SBCall(dashboard, @"_updateAppScenesViewArea");
			dispatch_once(&once, ^{
				SBDebug(@"layout calls: windowFrames %d, homeConstraints %d, appScenes %d", frames, home, scenes);
			});
		} @catch (NSException *exception) {
			SBLog(@"layout exception: %@", exception);
		}
	} completion:^(BOOL finished) {
		if (completion) completion();
	}];
}

// Tells the SpringBoard part, which resizes CarBridge apps.
static void SBPublishState(void) {
	static int token = NOTIFY_TOKEN_INVALID;
	if (token == NOTIFY_TOKEN_INVALID && notify_register_check(kStateNotification, &token) != NOTIFY_STATUS_OK) {
		token = NOTIFY_TOKEN_INVALID;
		SBLog(@"can't publish the sidebar state");
		return;
	}
	CSHState state = { gCollapsed, CGRectMinYEdge, gBarInsets.top };
	if (gBarInsets.left > 0) state = (CSHState){ gCollapsed, CGRectMinXEdge, gBarInsets.left };
	else if (gBarInsets.right > 0) state = (CSHState){ gCollapsed, CGRectMaxXEdge, gBarInsets.right };
	else if (gBarInsets.bottom > 0) state = (CSHState){ gCollapsed, CGRectMaxYEdge, gBarInsets.bottom };
	notify_set_state(token, CSHPack(state));
	notify_post(kStateNotification);
}

static void SBReset(void) {
	gCollapsed = NO;
	SBPublishState();
	gHideGeneration++;
	gRevealGeneration++;
	gTouchDown = NO;
	gRevealAfterTouch = NO;
	gEdgeStrip.hidden = YES;
	gEdgeStrip = nil;
	SBRemoveTouchObserver();
	gDashboard = nil;
	gEngine = nil;
}

static BOOL SBAttach(void) {
	if (!gDashboard) {
		id application = UIApplication.sharedApplication;
		id dashboard = [application respondsToSelector:NSSelectorFromString(@"_currentDashboard")] ? SBGet(application, @"_currentDashboard") : nil;
		id engine = SBGet(dashboard, @"layoutEngine");
		if (!engine) {
			static int logged;
			if (VERBOSE || logged++ == 0) SBLog(@"no dashboard yet (dashboard %@)", NSStringFromClass([dashboard class]));
			return NO;
		}
		gDashboard = dashboard;
		gEngine = engine;
		SBDebug(@"attached to %@", NSStringFromClass([dashboard class]));
	}
	SBInstallTouchObserver();
	return YES;
}

static void SBHide(void) {
	if (!gEnabled || !gHooksReady || gCollapsed) return;
	if (SBTouchInProgress() || !SBAttach()) {
		SBScheduleHide();
		return;
	}
	@try {
		UIWindow *barWindow = SBGet(gDashboard, @"statusBarWindow");
		UIEdgeInsets insets = UIEdgeInsetsZero;
		CGRect engineFrame = CGRectZero;
		SBGetInsets(gEngine, @"statusBarInsets", &insets);
		SBGetRect(gEngine, @"statusBarWindowFrame", &engineFrame);
		if (!barWindow || barWindow.hidden || MAX(MAX(insets.left, insets.right), MAX(insets.top, insets.bottom)) <= 0) {
			SBDebug(@"sidebar not on screen, trying again later (window %d, insets %@)", barWindow != nil, NSStringFromUIEdgeInsets(insets));
			SBScheduleHide();
			return;
		}
		gBarInsets = insets;
		gShownFrame = barWindow.frame;
		gEngineDrivesFrame = CGRectEqualToRect(engineFrame, gShownFrame);

		static int logged;
		BOOL verbose = logged++ < 5;
		if (verbose) SBLogLayout(@"before hiding");
		gCollapsed = YES;
		SBPublishState();
		SBApplyLayout(^{
			if (!gCollapsed) return;
			SBSetEdgeStripVisible(YES);
			if (verbose) SBLogLayout(@"hidden");
		});
	} @catch (NSException *exception) {
		SBLog(@"hide exception: %@", exception);
		gCollapsed = NO;
		SBPublishState();
	}
}

static void SBShow(NSString *reason) {
	gRevealGeneration++;
	gRevealAfterTouch = NO;
	SBScheduleHide();
	if (!gCollapsed) return;
	SBDebug(@"showing (%@)", reason);
	gCollapsed = NO;
	SBPublishState();
	SBSetEdgeStripVisible(NO);
	SBApplyLayout(nil);
}

#pragma mark - Event hooks

static void (*origBarDidLoad)(id, SEL);
static void newBarDidLoad(id self, SEL _cmd) {
	origBarDidLoad(self, _cmd);
	SBDebug(@"sidebar loaded");
	// A new CarPlay session: forget anything left from the previous one.
	SBReset();
	SBScheduleHide();
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
		if (gEnabled && gHooksReady) SBAttach();
	});
}

static void (*origDashboardInvalidate)(id, SEL);
static void newDashboardInvalidate(id self, SEL _cmd) {
	if (self == gDashboard) {
		SBDebug(@"dashboard closed");
		SBReset();
	}
	origDashboardInvalidate(self, _cmd);
}

static void (*origHomeEvent)(id, SEL, id);
static void newHomeEvent(id self, SEL _cmd, id event) {
	origHomeEvent(self, _cmd, event);
	SBActivity(kRevealDelay, @"home button");
}

// Knob / touchpad moving out of an app towards the sidebar.
static void (*origFocusMovement)(id, SEL, id, id);
static void newFocusMovement(id self, SEL _cmd, id action, id scene) {
	origFocusMovement(self, _cmd, action, scene);
	SBActivity(0, @"focus movement");
}

static void (*origSendEvent)(id, SEL, UIEvent *);
static void newSendEvent(id self, SEL _cmd, UIEvent *event) {
	origSendEvent(self, _cmd, event);
	if (!gEnabled) return;
	if (event.type == UIEventTypePresses) {
		SBActivity(kRevealDelay, @"button");
		return;
	}
	if (event.type != UIEventTypeTouches) return;

	BOOL down = NO;
	for (UITouch *touch in event.allTouches) {
		if (touch.phase != UITouchPhaseEnded && touch.phase != UITouchPhaseCancelled) down = YES;
	}
	if (down == gTouchDown) return;
	gTouchDown = down;
	if (down) {
		gTouchDownTime = CACurrentMediaTime();
		SBScheduleHide();
	} else if (gRevealAfterTouch) {
		SBShow(@"touch ended");
	} else {
		SBActivity(0.05, @"touch");
	}
}

#pragma mark - Preferences

static void SBLoadPreferences(void) {
	id value = [[NSUserDefaults standardUserDefaults] objectForKey:@"enabled" inDomain:kPrefsDomain];
	NSString *source = @"defaults";
	if (!value) {
		// In case CarPlay's sandbox blocks other apps' defaults.
		NSString *path = [NSString stringWithFormat:@"/var/mobile/Library/Preferences/%@.plist", kPrefsDomain];
		value = [NSDictionary dictionaryWithContentsOfFile:path][@"enabled"];
		source = value ? @"file" : @"default value";
	}
	gEnabled = [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : YES;
	SBLog(@"enabled %d (from %@)", gEnabled, source);
}

static void SBPreferencesChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
	dispatch_async(dispatch_get_main_queue(), ^{
		SBLoadPreferences();
		SBClearFailedLaunches();
		if (gEnabled) SBScheduleHide();
		else SBShow(@"turned off");
	});
}

// Load-only build: waits for the car screen, then logs its real layout once.
static void SBProbe(int attemptsLeft) {
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
		id application = UIApplication.sharedApplication;
		id dashboard = [application respondsToSelector:NSSelectorFromString(@"_currentDashboard")] ? SBGet(application, @"_currentDashboard") : nil;
		id engine = SBGet(dashboard, @"layoutEngine");
		if (!engine) {
			SBLog(@"no dashboard yet (application %@)", NSStringFromClass([application class]));
			if (attemptsLeft > 0) SBProbe(attemptsLeft - 1);
			return;
		}
		gDashboard = dashboard;
		gEngine = engine;
		SBLogLayout(@"layout, unmodified");
		id root = SBGet(dashboard, @"rootViewController");
		SBLog(@"_updateWindowFrames %d, _updateAppScenesViewArea %d, _updateHomeConstraints %d",
		      [dashboard respondsToSelector:NSSelectorFromString(@"_updateWindowFrames")],
		      [dashboard respondsToSelector:NSSelectorFromString(@"_updateAppScenesViewArea")],
		      [root respondsToSelector:NSSelectorFromString(@"_updateHomeConstraints")]);
		id display = SBGet(SBGet(dashboard, @"environmentConfiguration"), @"displayIdentity");
		SBLog(@"displayIdentity %@, gesture manager %@", NSStringFromClass([display class]), NSStringFromClass([SBGestureManager() class]));
	});
}

%ctor {
	@autoreleasepool {
		SBOpenLog();
		SBLog(@"---- %s loaded in CarPlay on iOS %@", kVersion, NSProcessInfo.processInfo.operatingSystemVersionString);
		SBLoadPreferences();
		if (!SBLaunchAllowed()) return;
		CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, SBPreferencesChanged, kPrefsNotification, NULL, CFNotificationSuspensionBehaviorCoalesce);

		// The framework may not be loaded yet when the tweak is.
		[[NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/DashBoard.framework"] load];

		NSString *engine = @"DBDashboardLayoutEngine";
		// Without these four the tweak can't work, so it stays inactive.
		BOOL ready = SBHook(engine, @"statusBarInsets", "{UIEdgeInsets=", 0, (IMP)newStatusBarInsets, (IMP *)&origStatusBarInsets);
		ready &= SBHook(engine, @"statusBarWindowFrame", "{CGRect=", 0, (IMP)newBarWindowFrame, (IMP *)&origBarWindowFrame);
		ready &= SBHook(@"DBRootStatusBarViewController", @"viewDidLoad", "v", 0, (IMP)newBarDidLoad, (IMP *)&origBarDidLoad);
		ready &= SBHook(@"DBDashboard", @"invalidate", "v", 0, (IMP)newDashboardInvalidate, (IMP *)&origDashboardInvalidate);
		// These refine the behaviour and may be missing.
		SBHook(engine, @"statusBarHostWindowFrame", "{CGRect=", 0, (IMP)newBarHostWindowFrame, (IMP *)&origBarHostWindowFrame);
		SBHook(engine, @"statusBarHostSceneFrame", "{CGRect=", 0, (IMP)newBarHostSceneFrame, (IMP *)&origBarHostSceneFrame);
		SBHook(engine, @"rootViewControllerContentInsets", "{UIEdgeInsets=", 0, (IMP)newRootInsets, (IMP *)&origRootInsets);
		SBHook(engine, @"homeViewControllerInsets", "{UIEdgeInsets=", 0, (IMP)newHomeInsets, (IMP *)&origHomeInsets);
		SBHook(engine, @"safeAreaInsetsForApplication:", "{UIEdgeInsets=", 1, (IMP)newAppInsets, (IMP *)&origAppInsets);
		SBHook(@"DBDashboard", @"_handleHomeEvent:", "v", 1, (IMP)newHomeEvent, (IMP *)&origHomeEvent);
		SBHook(@"DBDashboard", @"handleFocusMovementAction:fromScene:", "v", 2, (IMP)newFocusMovement, (IMP *)&origFocusMovement);
		SBHook(@"UIApplication", @"sendEvent:", "v", 1, (IMP)newSendEvent, (IMP *)&origSendEvent);
		gHooksReady = ready && !LOAD_ONLY;
		if (VERBOSE || !ready) SBLog(@"hooks %@", LOAD_ONLY ? @"checked only (load-only build)" : ready ? @"ready" : @"INCOMPLETE - tweak inactive");
		if (LOAD_ONLY) SBProbe(12);

		// A previous CarPlay process may have ended with the sidebar hidden.
		SBPublishState();
		static int revealToken;
		notify_register_dispatch(kRevealNotification, &revealToken, dispatch_get_main_queue(), ^(int token) {
			if (gHooksReady) SBShow(@"edge touch over a CarBridge app");
		});
	}
}
