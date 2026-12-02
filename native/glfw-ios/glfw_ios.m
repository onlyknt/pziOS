// Minimal GLFW 3.4 API implementation for iOS, enough to run LWJGL 3 games (Project Zomboid).
//  - one fullscreen UIView backed by a CAMetalLayer, rendered through MetalANGLE's EGL (OpenGL ES 3 on Metal)
//  - glfwGetProcAddress resolves from gl4es (desktop GL on top of GLES) when loaded, else from EGL
//  - touches become mouse events, hardware keyboard presses become key/char events
// All 125 functions LWJGL's GLFW$Functions resolves are exported; unsupported ones return benign defaults.
#import <UIKit/UIKit.h>
#import <QuartzCore/CAMetalLayer.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach/mach_time.h>
#import <GameController/GameController.h>
#import <ImageIO/ImageIO.h>
#import <Metal/Metal.h>
#import <sys/stat.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define GLFW_API __attribute__((visibility("default"), used))

// ---------------------------------------------------------------- minimal EGL (resolved from MetalANGLE) ---
typedef void *EGLDisplay, *EGLConfig, *EGLContext, *EGLSurface;
typedef int EGLint;
typedef unsigned int EGLBoolean, EGLenum;
#define EGL_NO_CONTEXT ((EGLContext)0)
#define EGL_NO_SURFACE ((EGLSurface)0)
#define EGL_NONE 0x3038
#define EGL_RED_SIZE 0x3024
#define EGL_GREEN_SIZE 0x3023
#define EGL_BLUE_SIZE 0x3022
#define EGL_ALPHA_SIZE 0x3021
#define EGL_DEPTH_SIZE 0x3025
#define EGL_STENCIL_SIZE 0x3026
#define EGL_RENDERABLE_TYPE 0x3040
#define EGL_SURFACE_TYPE 0x3033
#define EGL_WINDOW_BIT 0x0004
#define EGL_OPENGL_ES2_BIT 0x0004
#define EGL_OPENGL_ES3_BIT 0x0040
#define EGL_OPENGL_ES_API 0x30A0
#define EGL_CONTEXT_CLIENT_VERSION 0x3098

static struct {
    void *lib;
    EGLDisplay (*GetDisplay)(void *);
    EGLBoolean (*Initialize)(EGLDisplay, EGLint *, EGLint *);
    EGLBoolean (*BindAPI)(EGLenum);
    EGLBoolean (*ChooseConfig)(EGLDisplay, const EGLint *, EGLConfig *, EGLint, EGLint *);
    EGLContext (*CreateContext)(EGLDisplay, EGLConfig, EGLContext, const EGLint *);
    EGLSurface (*CreateWindowSurface)(EGLDisplay, EGLConfig, void *, const EGLint *);
    EGLBoolean (*MakeCurrent)(EGLDisplay, EGLSurface, EGLSurface, EGLContext);
    EGLBoolean (*SwapBuffers)(EGLDisplay, EGLSurface);
    EGLBoolean (*SwapInterval)(EGLDisplay, EGLint);
    void *(*GetProcAddress)(const char *);
    EGLint (*GetError)(void);
    EGLContext (*GetCurrentContext)(void);
    EGLSurface (*GetCurrentSurface)(EGLint);
    EGLDisplay (*GetCurrentDisplay)(void);
    EGLBoolean (*Terminate)(EGLDisplay);
    EGLSurface (*CreatePbufferSurface)(EGLDisplay, EGLConfig, const EGLint *);     // Zink backend only
} egl;

// Experimental: ZOMIOS_ZINK=1 swaps the graphics stack from gl4es + MetalANGLE to Mesa Zink (full desktop OpenGL) over MoltenVK. Mesa has no
// window surface here, so the game renders into a pbuffer and every swap blits the frame into the CAMetalLayer (zink_present).
static int g_zink, g_zinkLog;      // g_zinkLog: ZOMIOS_ZINKLOG=1 (Developer Tools > Zink Detailed Log) adds performance and device details to jvm.log
static char g_zinkDir[1024];

static void glfwi_log(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void glfwi_log(const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    fputs("[glfw-ios] ", stderr); vfprintf(stderr, fmt, ap); fputc('\n', stderr);
    va_end(ap);
}

static int load_egl(void) {
    if (egl.lib) return 1;
    const char *ze = getenv("ZOMIOS_ZINK"); g_zink = ze && atoi(ze) > 0;
    if (g_zink) {
        Dl_info info; g_zinkDir[0] = 0;
        if (dladdr((void *)&load_egl, &info) && info.dli_fname) { strlcpy(g_zinkDir, info.dli_fname, sizeof g_zinkDir); char *sl = strrchr(g_zinkDir, '/'); if (sl) *sl = 0; strlcat(g_zinkDir, "/zink", sizeof g_zinkDir); }
        char path[1100]; snprintf(path, sizeof path, "%s/libMoltenVK.dylib", g_zinkDir); setenv("ZINK_VK_LIB", path, 1);
        setenv("LIBGL_DRIVERS_PATH", g_zinkDir, 1); setenv("GALLIUM_DRIVER", "zink", 1); setenv("MESA_LOADER_DRIVER_OVERRIDE", "zink", 1); setenv("ZINK_NO_NULLDESC_OK", "1", 1);
        setenv("MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS", "1", 0);      // lifts Metal's 16-samplers-per-stage limit (Viewpoint's shaders need more)
        { const char *zl = getenv("ZOMIOS_ZINKLOG"); g_zinkLog = zl && atoi(zl) > 0;
          setenv("MVK_CONFIG_LOG_LEVEL", g_zinkLog ? "3" : "1", 0); }     // detailed log: MoltenVK info (device, extensions, limits) + warnings; otherwise errors only
        setenv("MESA_GL_VERSION_OVERRIDE", "4.5COMPAT", 0); setenv("MESA_GLSL_VERSION_OVERRIDE", "450", 0);
        const char *cd = getenv("ZOMIOS_CACHE_DIR"); if (cd) { snprintf(path, sizeof path, "%s/mesa-shader-cache", cd); mkdir(path, 0755); setenv("MESA_SHADER_CACHE_DIR", path, 1); }
        snprintf(path, sizeof path, "%s/libEGL.1.dylib", g_zinkDir);
        egl.lib = dlopen(path, RTLD_NOW | RTLD_LOCAL);
        if (!egl.lib) { glfwi_log("cannot load Mesa EGL (%s): %s", path, dlerror()); return 0; }
        glfwi_log("graphics backend: Mesa Zink over MoltenVK (%s)", g_zinkDir);
#define LZ(n) *(void **)&egl.n = dlsym(egl.lib, "egl" #n); if (!egl.n) { glfwi_log("missing egl" #n); return 0; }
        LZ(GetDisplay) LZ(Initialize) LZ(BindAPI) LZ(ChooseConfig) LZ(CreateContext) LZ(CreatePbufferSurface)
        LZ(MakeCurrent) LZ(SwapBuffers) LZ(SwapInterval) LZ(GetProcAddress) LZ(GetError)
        LZ(GetCurrentContext) LZ(GetCurrentSurface) LZ(GetCurrentDisplay) LZ(Terminate)
#undef LZ
        return 1;
    }
    const char *names[] = {"@rpath/MetalANGLE.framework/MetalANGLE", "MetalANGLE.framework/MetalANGLE", NULL};
    for (int i = 0; names[i] && !egl.lib; i++) egl.lib = dlopen(names[i], RTLD_NOW | RTLD_LOCAL);
    if (!egl.lib) { glfwi_log("cannot load MetalANGLE: %s", dlerror()); return 0; }
#define L(n) *(void **)&egl.n = dlsym(egl.lib, "egl" #n); if (!egl.n) { glfwi_log("missing egl" #n); return 0; }
    L(GetDisplay) L(Initialize) L(BindAPI) L(ChooseConfig) L(CreateContext) L(CreateWindowSurface)
    L(MakeCurrent) L(SwapBuffers) L(SwapInterval) L(GetProcAddress) L(GetError)
    L(GetCurrentContext) L(GetCurrentSurface) L(GetCurrentDisplay) L(Terminate)
#undef L
    return 1;
}

// ---------------------------------------------------------------- GLFW ABI types ---
typedef struct GLFWwindow GLFWwindow;
typedef struct GLFWmonitor GLFWmonitor;
typedef struct GLFWcursor GLFWcursor;
typedef struct { int width, height, redBits, greenBits, blueBits, refreshRate; } GLFWvidmode;
typedef struct { unsigned short *red, *green, *blue; unsigned int size; } GLFWgammaramp;
typedef struct { int width, height; unsigned char *pixels; } GLFWimage;
typedef struct { unsigned char buttons[15]; float axes[6]; } GLFWgamepadstate;
typedef struct { void *allocate, *reallocate, *deallocate, *user; } GLFWallocator;

#define GLFW_PRESS 1
#define GLFW_RELEASE 0
#define GLFW_REPEAT 2
#define GLFW_CURSOR 0x33001
#define GLFW_PLATFORM_COCOA 0x00060002
#define GLFW_NO_ERROR 0

// Window attributes
#define GLFW_FOCUSED 0x20001
#define GLFW_ICONIFIED 0x20002
#define GLFW_RESIZABLE 0x20003
#define GLFW_VISIBLE 0x20004
#define GLFW_DECORATED 0x20005
#define GLFW_AUTO_ICONIFY 0x20006
#define GLFW_FLOATING 0x20007
#define GLFW_MAXIMIZED 0x20008
#define GLFW_HOVERED 0x2000B
#define GLFW_FOCUS_ON_SHOW 0x2000C
#define GLFW_CLIENT_API 0x22001
#define GLFW_CONTEXT_VERSION_MAJOR 0x22002
#define GLFW_CONTEXT_VERSION_MINOR 0x22003
#define GLFW_CONTEXT_REVISION 0x22004
#define GLFW_OPENGL_FORWARD_COMPAT 0x22006
#define GLFW_OPENGL_PROFILE 0x22008
#define GLFW_OPENGL_ANY_PROFILE 0
#define GLFW_OPENGL_API 0x30001

typedef void (*errorfun)(int, const char *);
typedef void (*posfun)(GLFWwindow *, int, int);
typedef void (*sizefun)(GLFWwindow *, int, int);
typedef void (*closefun)(GLFWwindow *);
typedef void (*focusfun)(GLFWwindow *, int);
typedef void (*keyfun)(GLFWwindow *, int, int, int, int);
typedef void (*charfun)(GLFWwindow *, unsigned int);
typedef void (*mbfun)(GLFWwindow *, int, int, int);
typedef void (*cursorposfun)(GLFWwindow *, double, double);
typedef void (*scrollfun)(GLFWwindow *, double, double);

struct GLFWwindow {
    int width, height;           // window (point) size
    int fbWidth, fbHeight;       // framebuffer (pixel) size
    float scale;
    int shouldClose;
    int inputMode[8];
    double cursorX, cursorY;
    unsigned char keys[512];
    unsigned char mouse[8];
    char *title;
    void *userPtr;
    void *view;                  // retained UIView (+1 via CFBridgingRetain)
    void *layer;
    EGLSurface surface;
    errorfun dummy;
    posfun posCb; sizefun sizeCb, fbCb; closefun closeCb; focusfun focusCb;
    keyfun keyCb; charfun charCb; mbfun mbCb; cursorposfun cursorCb; scrollfun scrollCb;
};

static GLFWwindow *g_window;
static GLFWwindow *g_current;
static errorfun g_errorCb;
static int g_lastError;
static const char *g_lastErrorDesc = "";
static int g_initialized;
static EGLDisplay g_dpy;
static EGLConfig g_cfg;
static EGLContext g_ctx;
static void *g_gl4es;
static void *gl4es_handle(void);
static void mouse_init(void);
static mach_timebase_info_data_t g_tb;
static uint64_t g_t0;
static int g_hints[64][2];
static int g_hintCount;
static pthread_mutex_t g_evMutex = PTHREAD_MUTEX_INITIALIZER;

static void set_error(int code, const char *desc) {
    g_lastError = code; g_lastErrorDesc = desc;
    if (g_errorCb) g_errorCb(code, desc);
}

// ---------------------------------------------------------------- event queue ---
typedef enum { EV_KEY, EV_CHAR, EV_MOUSEBTN, EV_CURSOR, EV_SCROLL, EV_SIZE, EV_FOCUS, EV_JOY } EvType;
typedef struct { EvType type; int a, b, c, d; double x, y; } Ev;
typedef void (*joystickfun)(int, int);
static joystickfun g_joyCb;
static void pads_init(void);
static BOOL pad_any_connected(void);
static BOOL kbm_connected(void);
static Ev g_ev[4096];
static int g_evHead, g_evTail;

static void push_event(Ev e) {
    pthread_mutex_lock(&g_evMutex);
    int next = (g_evTail + 1) % 4096;
    if (next != g_evHead) { g_ev[g_evTail] = e; g_evTail = next; }
    pthread_mutex_unlock(&g_evMutex);
}

// ---------------------------------------------------------------- UIKit side ---
static int glfw_key_from_hid(UIKeyboardHIDUsage u) {
    if (u >= 0x04 && u <= 0x1D) return 65 + (int)(u - 0x04);            // A-Z
    if (u >= 0x1E && u <= 0x26) return 49 + (int)(u - 0x1E);            // 1-9
    if (u == 0x27) return 48;                                           // 0
    if (u >= 0x3A && u <= 0x45) return 290 + (int)(u - 0x3A);           // F1-F12
    switch (u) {
        case 0x28: return 257; case 0x29: return 256; case 0x2A: return 259; case 0x2B: return 258;
        case 0x2C: return 32;  case 0x2D: return 45;  case 0x2E: return 61;  case 0x2F: return 91;
        case 0x30: return 93;  case 0x31: return 92;  case 0x33: return 59;  case 0x34: return 39;
        case 0x35: return 96;  case 0x36: return 44;  case 0x37: return 46;  case 0x38: return 47;
        case 0x39: return 280; case 0x49: return 260; case 0x4A: return 268; case 0x4B: return 266;
        case 0x4C: return 261; case 0x4D: return 269; case 0x4E: return 267; case 0x4F: return 262;
        case 0x50: return 263; case 0x51: return 264; case 0x52: return 265;
        case 0xE0: return 341; case 0xE1: return 340; case 0xE2: return 342; case 0xE3: return 343;
        case 0xE4: return 345; case 0xE5: return 344; case 0xE6: return 346; case 0xE7: return 347;
    }
    return -1;
}

static float g_ptrScale = 1.0f;   // logical (game) pixels per UIKit point
static int input_log_enabled(void) { static int v = -1; if (v < 0) v = getenv("ZOMIOS_INPUT_LOG") != NULL; return v; }
static void push_key(int key, int action) { Ev e = {.type = EV_KEY, .a = key, .b = key, .c = action}; push_event(e); if (input_log_enabled()) glfwi_log("key %d action %d", key, action); }
static void push_mouse(int btn, int action) { Ev e = {.type = EV_MOUSEBTN, .a = btn, .b = action, .c = 0}; push_event(e); if (input_log_enabled()) glfwi_log("mouse button %d action %d", btn, action); }
static void push_cursor(double x, double y) { Ev e = {.type = EV_CURSOR, .x = x, .y = y}; push_event(e); }

// The aim stance is the right mouse button. The aiming stick and the auto-attack button can both want it, so it is reference counted: pressed by the
// first holder, released by the last.
static int g_aimRefs;
static void aim_hold(BOOL on) {
    if (on) { if (g_aimRefs++ == 0) push_mouse(1, GLFW_PRESS); }
    else if (g_aimRefs > 0 && --g_aimRefs == 0) push_mouse(1, GLFW_RELEASE);
}
static void click_left(double hold) {
    push_mouse(0, GLFW_PRESS);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hold * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ push_mouse(0, GLFW_RELEASE); });
}
// Auto-attack: left-clicks about three times a second for as long as active() says so (the first click comes right away). The timer stops itself afterwards.
static NSTimer *auto_attack_start(BOOL (^active)(void)) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ if (active()) click_left(0.10); });
    return [NSTimer scheduledTimerWithTimeInterval:0.35 repeats:YES block:^(NSTimer *t) { if (active()) click_left(0.10); else [t invalidate]; }];
}

// ---- virtual gamepad: on-screen controls that the game sees as a standard controller (a GLFW joystick, GLFW gamepad ordering)
static unsigned char g_vpadBtn[15]; static float g_vpadAx[6] = {0, 0, 0, 0, -1, -1};      // triggers rest at -1 in GLFW
static void vpad_button(int b, BOOL down) { if (b >= 0 && b < 15) g_vpadBtn[b] = down ? 1 : 0; }
static void vpad_axis(int a, float v) { if (a >= 0 && a < 6) g_vpadAx[a] = v; }
static void vpad_refresh(void);
static void pads_init(void);

// ---- on-screen controls -------------------------------------------------------------------------------
// kind: 0 = key, 1 = mouse button, 2 = toggle soft keyboard, 3 = toggle overlay, 4 = PAD/TCH, 5 = virtual gamepad button, 6 = virtual gamepad trigger, 7 = radial/list menu (code 0 radial, 1 list), 8 = zoom/scroll (code >=0 in, <0 out)

static UIColor *zo_color_hex(NSString *hex, UIColor *fallback) {
    if (![hex isKindOfClass:NSString.class] || hex.length == 0) return fallback;
    NSString *s = [[hex stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] stringByReplacingOccurrencesOfString:@"#" withString:@""];
    if (s.length == 3 || s.length == 4) {
        NSMutableString *exp = [NSMutableString stringWithCapacity:s.length * 2];
        for (NSUInteger i = 0; i < s.length; i++) { unichar c = [s characterAtIndex:i]; [exp appendFormat:@"%C%C", c, c]; }
        s = exp;
    }
    if (s.length != 6 && s.length != 8) return fallback;
    unsigned long long val = 0;
    NSScanner *sc = [NSScanner scannerWithString:s];
    if (![sc scanHexLongLong:&val]) return fallback;
    if (s.length == 6) return [UIColor colorWithRed:((val >> 16) & 0xFF) / 255.0 green:((val >> 8) & 0xFF) / 255.0 blue:(val & 0xFF) / 255.0 alpha:1.0];
    return [UIColor colorWithRed:((val >> 24) & 0xFF) / 255.0 green:((val >> 16) & 0xFF) / 255.0 blue:((val >> 8) & 0xFF) / 255.0 alpha:(val & 0xFF) / 255.0];
}

static NSDictionary *zo_merge_style(NSDictionary *theme, NSDictionary *local) {
    if (![theme isKindOfClass:NSDictionary.class]) return [local isKindOfClass:NSDictionary.class] ? local : nil;
    if (![local isKindOfClass:NSDictionary.class]) return theme;
    NSMutableDictionary *m = [theme mutableCopy];
    [m addEntriesFromDictionary:local];
    return m;
}

static CGPathRef zo_diamond_path(CGRect r) {
    UIBezierPath *p = [UIBezierPath bezierPath];
    [p moveToPoint:CGPointMake(CGRectGetMidX(r), CGRectGetMinY(r))];
    [p addLineToPoint:CGPointMake(CGRectGetMaxX(r), CGRectGetMidY(r))];
    [p addLineToPoint:CGPointMake(CGRectGetMidX(r), CGRectGetMaxY(r))];
    [p addLineToPoint:CGPointMake(CGRectGetMinX(r), CGRectGetMidY(r))];
    [p closePath];
    return p.CGPath;
}

@class ZOButton;

@interface ZOPieWheel : UIView
@property (nonatomic, strong) NSArray<ZOButton *> *slices;
@property (nonatomic, strong) NSMutableArray<CAShapeLayer *> *wedgeLayers;
@property (nonatomic, weak) ZOButton *owner;
@property (nonatomic) CGFloat innerRadius, outerRadius, startAngleDeg, sweepAngleDeg, baseAlpha, borderW;
@property (nonatomic) NSInteger highlightedIndex;
@property (nonatomic, strong) UIColor *normalFill, *activeFill, *normalBorder, *activeBorder, *textColor;
- (instancetype)initWithSlices:(NSArray<ZOButton *> *)slices innerRadius:(CGFloat)ir outerRadius:(CGFloat)orad startAngle:(CGFloat)start sweepAngle:(CGFloat)sweep style:(NSDictionary *)st;
- (NSInteger)sliceIndexAtPoint:(CGPoint)ptInSelf;
- (void)fireSliceAtIndex:(NSInteger)idx;
@end

@interface ZOButton : UIView
@property (nonatomic) int kind, code;
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UIVisualEffectView *blurView;
@property (nonatomic, strong) CAShapeLayer *shapeFillLayer, *shapeStrokeLayer;
@property (nonatomic) BOOL down;
@property (nonatomic) CGPoint norm;      // centre as a fraction of the view (from the saved layout); (0,0) = use the built-in position
// Custom design language
@property (nonatomic, strong) NSDictionary *resolvedStyle;
@property (nonatomic, strong) NSString *shapeName;
@property (nonatomic) CGFloat customCornerRadius, borderW, baseAlpha;
@property (nonatomic, strong) UIColor *normalFill, *activeFill, *normalBorder, *activeBorder, *textColor;
// Menu configuration (kind == 7)
@property (nonatomic, strong) NSMutableArray<ZOButton *> *menuChildren;
@property (nonatomic, strong) NSString *menuLayout, *menuTrigger;
@property (nonatomic) CGFloat menuRadius, menuInnerRadius, menuStartAngle, menuSweepAngle, menuGap;
@property (nonatomic) NSInteger menuColumns, holdHoverIndex;
@property (nonatomic) BOOL menuAutoClose, menuOpen;
@property (nonatomic, strong) ZOPieWheel *pieWheel;
// Custom behaviors
@property (nonatomic) BOOL toggleMode, toggledOn, swipeConsumed;
@property (nonatomic, strong) NSArray<NSNumber *> *chordCodes;
@property (nonatomic) NSInteger repeatMs;
@property (nonatomic, strong) NSDictionary *swipeUp, *swipeDown, *swipeLeft, *swipeRight;
@property (nonatomic) CGPoint touchStartPt;
@property (nonatomic, weak) ZOButton *parentMenu;
@property (nonatomic, strong) NSTimer *repeatTimer;
+ (instancetype)buttonWithTitle:(NSString *)t kind:(int)k code:(int)c size:(CGFloat)size;
+ (instancetype)buttonWithTitle:(NSString *)t kind:(int)k code:(int)c size:(CGFloat)size style:(NSDictionary *)st;
- (void)setMenuOpen:(BOOL)open animated:(BOOL)animated;
- (void)layoutMenuInView:(UIView *)host;
- (void)emitActionDown:(BOOL)d;
@end
@interface GLFWiOSView : UIView <UIGestureRecognizerDelegate>
@property (nonatomic) GLFWwindow *win;
@property (nonatomic, strong) NSMutableArray<UIView *> *controls;     // hidden together by the HIDE toggle
@property (nonatomic, strong) ZOButton *hideButton;
@property (nonatomic, strong) UIView *kbInput;       // hidden text-input responder, first responder only while the soft keyboard is shown
@property (nonatomic) BOOL keyboardShown, controlsHidden, padConnected;
@property (nonatomic) CFTimeInterval pressTime;
@property (nonatomic) BOOL pointerDown;
@property (nonatomic, weak) UITouch *pointerTouch;
@property (nonatomic, strong) NSMapTable<UITouch *, NSNumber *> *touchStarts;      // when each finger on empty screen landed (for the two-finger scroll rule)
@property (nonatomic) UIPanGestureRecognizer *scrollPan;
@property (nonatomic) BOOL trackpad;                 // YES: relative virtual cursor; NO: direct touch
@property (nonatomic) CGPoint cursorPt, lastPt, startPt;
@property (nonatomic) CFTimeInterval startTime;
@property (nonatomic) BOOL moved, holding;
@property (nonatomic, strong) CAShapeLayer *cursorLayer;
@property (nonatomic, strong) ZOButton *modeButton;
@property (nonatomic) BOOL mouseActive;              // a physical mouse is connected: it drives the cursor, touch no longer moves it
- (void)mouseDelta:(CGPoint)d;
- (void)moveCursorTo:(CGPoint)p;
- (void)setMouseConnected:(BOOL)on;
- (void)toggleMode;
- (void)toggleKeyboard;
- (void)toggleControls;
- (void)updateControlVisibility;
- (void)updateCursorVisibility;
- (void)setPadConnected:(BOOL)on;
- (void)installControls;
- (BOOL)installSavedLayout;
@end

@implementation ZOPieWheel
- (instancetype)initWithSlices:(NSArray<ZOButton *> *)slices innerRadius:(CGFloat)ir outerRadius:(CGFloat)orad startAngle:(CGFloat)start sweepAngle:(CGFloat)sweep style:(NSDictionary *)st {
    CGFloat dim = orad * 2.0 + 8.0;
    if ((self = [super initWithFrame:CGRectMake(0, 0, dim, dim)])) {
        self.multipleTouchEnabled = NO;
        self.backgroundColor = UIColor.clearColor;
        _slices = slices; _innerRadius = ir; _outerRadius = orad; _startAngleDeg = start; _sweepAngleDeg = sweep; _highlightedIndex = -1;
        _normalFill = zo_color_hex(st[@"fill"], [UIColor colorWithWhite:0.1 alpha:0.65]);
        _activeFill = zo_color_hex(st[@"activeFill"], [UIColor colorWithRed:0.9 green:0.3 blue:0.2 alpha:0.8]);
        _normalBorder = zo_color_hex(st[@"border"], [UIColor colorWithWhite:1 alpha:0.55]);
        _activeBorder = zo_color_hex(st[@"activeBorder"], UIColor.whiteColor);
        _textColor = zo_color_hex(st[@"textColor"], UIColor.whiteColor);
        _borderW = [st[@"borderWidth"] respondsToSelector:@selector(doubleValue)] ? MAX(0, MIN(8, [st[@"borderWidth"] doubleValue])) : 1.5;
        _wedgeLayers = [NSMutableArray arrayWithCapacity:slices.count];
        NSUInteger n = slices.count;
        if (n > 0) {
            CGPoint c = CGPointMake(dim * 0.5, dim * 0.5);
            CGFloat totalRad = sweep * M_PI / 180.0;
            CGFloat startRad = start * M_PI / 180.0;
            CGFloat step = totalRad / (CGFloat)n;
            CGFloat gapRad = (n > 1) ? MIN(0.06, 3.0 / MAX(ir, 20.0)) : 0.0;
            CGFloat midR = (ir + orad) * 0.5;
            for (NSUInteger i = 0; i < n; i++) {
                CGFloat a0 = startRad + (CGFloat)i * step + gapRad * 0.5;
                CGFloat a1 = startRad + (CGFloat)(i + 1) * step - gapRad * 0.5;
                UIBezierPath *p = [UIBezierPath bezierPath];
                [p addArcWithCenter:c radius:orad startAngle:a0 endAngle:a1 clockwise:YES];
                [p addArcWithCenter:c radius:ir startAngle:a1 endAngle:a0 clockwise:NO];
                [p closePath];
                CAShapeLayer *wl = [CAShapeLayer layer];
                wl.path = p.CGPath;
                ZOButton *sb = slices[i];
                wl.fillColor = (sb.normalFill ?: _normalFill).CGColor;
                wl.strokeColor = (sb.normalBorder ?: _normalBorder).CGColor;
                wl.lineWidth = _borderW;
                [self.layer addSublayer:wl];
                [_wedgeLayers addObject:wl];

                CGFloat amid = (a0 + a1) * 0.5;
                CGPoint lp = CGPointMake(c.x + cos(amid) * midR, c.y + sin(amid) * midR);
                NSString *sym = [sb.resolvedStyle[@"icon"] isKindOfClass:NSString.class] ? sb.resolvedStyle[@"icon"] : nil;
                if (sym.length) {
                    UIImage *img = [UIImage systemImageNamed:sym];
                    if (img) {
                        UIImageView *iv = [[UIImageView alloc] initWithImage:img];
                        iv.tintColor = sb.textColor ?: _textColor;
                        iv.contentMode = UIViewContentModeScaleAspectFit;
                        iv.frame = CGRectMake(0, 0, 18, 18);
                        iv.center = CGPointMake(lp.x, sb.label.text.length ? lp.y - 7 : lp.y);
                        iv.userInteractionEnabled = NO;
                        [self addSubview:iv];
                    }
                }
                if (sb.label.text.length) {
                    UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 56, 18)];
                    lbl.text = sb.label.text; lbl.textAlignment = NSTextAlignmentCenter;
                    lbl.textColor = sb.textColor ?: _textColor;
                    lbl.font = [UIFont boldSystemFontOfSize:12];
                    lbl.userInteractionEnabled = NO;
                    lbl.center = sym.length ? CGPointMake(lp.x, lp.y + 8) : lp;
                    [self addSubview:lbl];
                }
            }
        }
    }
    return self;
}
- (NSInteger)sliceIndexAtPoint:(CGPoint)pt {
    NSUInteger n = self.slices.count;
    if (n == 0) return -1;
    CGPoint c = CGPointMake(self.bounds.size.width * 0.5, self.bounds.size.height * 0.5);
    CGFloat dx = pt.x - c.x, dy = pt.y - c.y, r = hypot(dx, dy);
    if (r < self.innerRadius * 0.8 || r > self.outerRadius * 1.45) return -1;
    CGFloat ang = atan2(dy, dx) * 180.0 / M_PI;
    CGFloat rel = fmod(ang - self.startAngleDeg, 360.0);
    if (rel < 0) rel += 360.0;
    CGFloat sweep = fabs(self.sweepAngleDeg);
    if (sweep < 359.0 && rel > sweep) return -1;
    NSInteger idx = (NSInteger)floor((rel / MAX(sweep, 1.0)) * (CGFloat)n);
    return (idx >= 0 && idx < (NSInteger)n) ? idx : -1;
}
- (void)setHighlightedIndex:(NSInteger)idx {
    if (_highlightedIndex == idx) return;
    _highlightedIndex = idx;
    for (NSUInteger i = 0; i < self.wedgeLayers.count; i++) {
        BOOL hi = ((NSInteger)i == idx);
        ZOButton *sb = self.slices[i];
        self.wedgeLayers[i].fillColor = (hi ? (sb.activeFill ?: self.activeFill) : (sb.normalFill ?: self.normalFill)).CGColor;
        self.wedgeLayers[i].strokeColor = (hi ? (sb.activeBorder ?: self.activeBorder) : (sb.normalBorder ?: self.normalBorder)).CGColor;
    }
}
- (void)fireSliceAtIndex:(NSInteger)idx {
    if (idx < 0 || idx >= (NSInteger)self.slices.count) return;
    ZOButton *sb = self.slices[idx];
    if (sb.toggleMode) {
        sb.toggledOn = !sb.toggledOn;
        [sb emitActionDown:sb.toggledOn];
    } else {
        [sb emitActionDown:YES];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.09 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [sb emitActionDown:NO];
        });
    }
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    self.highlightedIndex = [self sliceIndexAtPoint:[ts.anyObject locationInView:self]];
}
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    self.highlightedIndex = [self sliceIndexAtPoint:[ts.anyObject locationInView:self]];
}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    NSInteger idx = [self sliceIndexAtPoint:[ts.anyObject locationInView:self]];
    [self fireSliceAtIndex:idx];
    self.highlightedIndex = -1;
    if (self.owner && self.owner.menuAutoClose) [self.owner setMenuOpen:NO animated:YES];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { self.highlightedIndex = -1; }
@end

@implementation ZOButton
+ (instancetype)buttonWithTitle:(NSString *)t kind:(int)k code:(int)c size:(CGFloat)size {
    return [self buttonWithTitle:t kind:k code:c size:size style:nil];
}
+ (instancetype)buttonWithTitle:(NSString *)t kind:(int)k code:(int)c size:(CGFloat)size style:(NSDictionary *)st {
    CGFloat w = [st[@"width"] respondsToSelector:@selector(doubleValue)] ? MAX(24, MIN(240, [st[@"width"] doubleValue])) : size;
    CGFloat h = [st[@"height"] respondsToSelector:@selector(doubleValue)] ? MAX(24, MIN(240, [st[@"height"] doubleValue])) : size;
    ZOButton *b = [[ZOButton alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    b.kind = k; b.code = c; b.baseAlpha = 1.0; b.multipleTouchEnabled = YES;
    b.resolvedStyle = st;
    b.shapeName = [st[@"shape"] isKindOfClass:NSString.class] ? [st[@"shape"] lowercaseString] : @"circle";
    b.customCornerRadius = [st[@"cornerRadius"] respondsToSelector:@selector(doubleValue)] ? MAX(0, MIN(100, [st[@"cornerRadius"] doubleValue])) : (MIN(w, h) * 0.25);
    b.borderW = [st[@"borderWidth"] respondsToSelector:@selector(doubleValue)] ? MAX(0, MIN(8, [st[@"borderWidth"] doubleValue])) : 2.0;
    b.normalFill = zo_color_hex(st[@"fill"], [UIColor colorWithWhite:0.1 alpha:0.45]);
    b.activeFill = zo_color_hex(st[@"activeFill"], [UIColor colorWithRed:0.9 green:0.3 blue:0.2 alpha:0.75]);
    b.normalBorder = zo_color_hex(st[@"border"], [UIColor colorWithWhite:1 alpha:0.6]);
    b.activeBorder = zo_color_hex(st[@"activeBorder"], [UIColor colorWithWhite:1 alpha:0.95]);
    b.textColor = zo_color_hex(st[@"textColor"], UIColor.whiteColor);
    b.menuLayout = (k == 7 && c == 1) ? @"list" : @"ring";
    b.menuTrigger = @"tap";
    b.menuAutoClose = NO;
    b.holdHoverIndex = -1;

    if ([st[@"blur"] respondsToSelector:@selector(boolValue)] && [st[@"blur"] boolValue]) {
        UIVisualEffectView *bv = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
        bv.frame = b.bounds; bv.userInteractionEnabled = NO; bv.clipsToBounds = YES;
        [b addSubview:bv]; b.blurView = bv;
    }

    if ([b.shapeName isEqualToString:@"diamond"]) {
        b.backgroundColor = UIColor.clearColor;
        CAShapeLayer *fl = [CAShapeLayer layer]; fl.path = zo_diamond_path(b.bounds); fl.fillColor = b.normalFill.CGColor;
        [b.layer addSublayer:fl]; b.shapeFillLayer = fl;
        CAShapeLayer *sl = [CAShapeLayer layer]; sl.path = zo_diamond_path(b.bounds); sl.fillColor = UIColor.clearColor.CGColor; sl.strokeColor = b.normalBorder.CGColor; sl.lineWidth = b.borderW;
        [b.layer addSublayer:sl]; b.shapeStrokeLayer = sl;
        if (b.blurView) { CAShapeLayer *ml = [CAShapeLayer layer]; ml.path = zo_diamond_path(b.bounds); b.blurView.layer.mask = ml; }
    } else {
        CGFloat cr = ([b.shapeName isEqualToString:@"rounded"] || [b.shapeName isEqualToString:@"roundedrect"]) ? b.customCornerRadius : (MIN(w, h) / 2.0);
        b.layer.cornerRadius = cr;
        b.layer.borderWidth = b.borderW;
        b.layer.borderColor = b.normalBorder.CGColor;
        b.backgroundColor = b.normalFill;
        if (b.blurView) b.blurView.layer.cornerRadius = cr;
    }

    NSString *sym = [st[@"icon"] isKindOfClass:NSString.class] ? st[@"icon"] : nil;
    CGFloat fs = [st[@"fontSize"] respondsToSelector:@selector(doubleValue)] ? MAX(8, MIN(36, [st[@"fontSize"] doubleValue])) : (MIN(w, h) > 50 ? 15 : 12);
    if (sym.length) {
        UIImage *img = [UIImage systemImageNamed:sym];
        if (img) {
            UIImageView *iv = [[UIImageView alloc] initWithImage:img];
            iv.tintColor = b.textColor; iv.contentMode = UIViewContentModeScaleAspectFit;
            CGFloat isz = MIN(w, h) * 0.34;
            iv.frame = CGRectMake((w - isz) * 0.5, t.length ? (h * 0.20) : (h - isz) * 0.5, isz, isz);
            iv.userInteractionEnabled = NO;
            [b addSubview:iv]; b.iconView = iv;
        }
    }
    b.label = [[UILabel alloc] initWithFrame:b.iconView ? CGRectMake(4, h * 0.54, w - 8, h * 0.36) : b.bounds];
    b.label.text = t; b.label.textAlignment = NSTextAlignmentCenter; b.label.textColor = b.textColor;
    b.label.font = [UIFont boldSystemFontOfSize:b.iconView ? MAX(9, MIN(w, h) * 0.18) : fs];
    b.label.adjustsFontSizeToFitWidth = YES; b.label.minimumScaleFactor = 0.6;
    b.label.userInteractionEnabled = NO;
    [b addSubview:b.label];
    return b;
}
- (void)refreshAppearance {
    BOOL lit = self.down || self.toggledOn || (self.kind == 7 && self.menuOpen);
    UIColor *fc = lit ? (self.activeFill ?: [UIColor colorWithRed:0.9 green:0.3 blue:0.2 alpha:0.75]) : (self.normalFill ?: [UIColor colorWithWhite:0.1 alpha:0.45]);
    UIColor *bc = lit ? (self.activeBorder ?: [UIColor colorWithWhite:1 alpha:0.95]) : (self.normalBorder ?: [UIColor colorWithWhite:1 alpha:0.6]);
    if (self.shapeFillLayer) {
        self.shapeFillLayer.fillColor = fc.CGColor;
        self.shapeStrokeLayer.strokeColor = bc.CGColor;
    } else {
        self.backgroundColor = fc;
        self.layer.borderColor = bc.CGColor;
    }
}
- (NSArray<NSValue *> *)targetCentersInView:(UIView *)host {
    NSUInteger n = self.menuChildren.count;
    NSMutableArray<NSValue *> *out = [NSMutableArray arrayWithCapacity:n];
    if (n == 0 || !host) return out;
    UIEdgeInsets in = host.safeAreaInsets;
    CGFloat W = host.bounds.size.width, H = host.bounds.size.height;
    CGFloat L = MAX(in.left, 12), R = MAX(in.right, 12), T = MAX(in.top, 10), B = MAX(in.bottom, 12);
    CGFloat cs = self.menuChildren.firstObject.bounds.size.width;
    CGFloat hw = cs * 0.5;
    CGFloat gap = self.menuGap > 0 ? self.menuGap : 8.0;
    NSString *ml = self.menuLayout ?: ((self.code == 1) ? @"list" : @"ring");
    if ([ml isEqualToString:@"list"]) {
        CGFloat step = cs + gap;
        BOOL up = self.center.y > H * 0.5;
        CGFloat avail = up ? MAX(step, self.center.y - self.bounds.size.height * 0.5 - T - hw) : MAX(step, H - B - hw - (self.center.y + self.bounds.size.height * 0.5));
        NSUInteger perCol = MAX(1, (NSUInteger)floor(avail / step));
        CGFloat colDir = (self.center.x > W * 0.5) ? -1.0 : 1.0;
        for (NSUInteger i = 0; i < n; i++) {
            NSUInteger col = i / perCol, row = i % perCol;
            CGFloat cx = self.center.x + colDir * (CGFloat)col * step;
            CGFloat offset = self.bounds.size.height * 0.5 + 10.0 + hw + (CGFloat)row * step;
            CGFloat cy = up ? (self.center.y - offset) : (self.center.y + offset);
            [out addObject:[NSValue valueWithCGPoint:CGPointMake(MIN(MAX(cx, L + hw), W - R - hw), MIN(MAX(cy, T + hw), H - B - hw))]];
        }
    } else if ([ml isEqualToString:@"grid"]) {
        NSUInteger cols = MAX(1, (NSUInteger)(self.menuColumns > 0 ? self.menuColumns : 3));
        CGFloat step = cs + gap;
        NSUInteger rows = (n + cols - 1) / cols;
        BOOL up = self.center.y > H * 0.5;
        CGFloat totalW = (CGFloat)MIN(n, cols) * step - gap;
        CGFloat startX = MIN(MAX(self.center.x - totalW * 0.5 + hw, L + hw), W - R - hw - MAX(0, totalW - cs));
        for (NSUInteger i = 0; i < n; i++) {
            NSUInteger r = i / cols, c = i % cols;
            CGFloat cx = startX + (CGFloat)c * step;
            CGFloat offset = self.bounds.size.height * 0.5 + 10.0 + hw + (CGFloat)(up ? (rows - 1 - r) : r) * step;
            CGFloat cy = up ? (self.center.y - offset) : (self.center.y + offset);
            [out addObject:[NSValue valueWithCGPoint:CGPointMake(MIN(MAX(cx, L + hw), W - R - hw), MIN(MAX(cy, T + hw), H - B - hw))]];
        }
    } else if ([ml isEqualToString:@"arc"]) {
        CGFloat rad = self.menuRadius > 0 ? self.menuRadius : MAX(self.bounds.size.width * 0.5 + hw + 18.0, 96.0);
        rad = MIN(rad, MIN(W, H) * 0.42);
        CGFloat startRad = (self.menuSweepAngle != 0 ? self.menuStartAngle : -180.0) * M_PI / 180.0;
        CGFloat sweepRad = (self.menuSweepAngle != 0 ? self.menuSweepAngle : 180.0) * M_PI / 180.0;
        for (NSUInteger i = 0; i < n; i++) {
            CGFloat t = (n > 1) ? ((CGFloat)i / (CGFloat)(n - 1)) : 0.5;
            CGFloat ang = startRad + t * sweepRad;
            CGFloat cx = MIN(MAX(self.center.x + cos(ang) * rad, L + hw), W - R - hw);
            CGFloat cy = MIN(MAX(self.center.y + sin(ang) * rad, T + hw), H - B - hw);
            [out addObject:[NSValue valueWithCGPoint:CGPointMake(cx, cy)]];
        }
    } else {
        // Ring (default)
        CGFloat rad = self.menuRadius > 0 ? self.menuRadius : MAX(self.bounds.size.width * 0.5 + hw + 14.0, ((CGFloat)n * (cs + 6.0)) / (2.0 * M_PI));
        rad = MIN(rad, MIN(W, H) * 0.38);
        CGFloat startRad = (self.menuStartAngle != 0 ? self.menuStartAngle : -90.0) * M_PI / 180.0;
        for (NSUInteger i = 0; i < n; i++) {
            CGFloat ang = startRad + (2.0 * M_PI * (CGFloat)i) / (CGFloat)n;
            CGFloat cx = MIN(MAX(self.center.x + cos(ang) * rad, L + hw), W - R - hw);
            CGFloat cy = MIN(MAX(self.center.y + sin(ang) * rad, T + hw), H - B - hw);
            [out addObject:[NSValue valueWithCGPoint:CGPointMake(cx, cy)]];
        }
    }
    return out;
}
- (void)layoutMenuInView:(UIView *)host {
    if (self.pieWheel && host) {
        UIEdgeInsets in = host.safeAreaInsets;
        CGFloat W = host.bounds.size.width, H = host.bounds.size.height;
        CGFloat hw = self.pieWheel.bounds.size.width * 0.5;
        CGFloat L = MAX(in.left, 8), R = MAX(in.right, 8), T = MAX(in.top, 8), B = MAX(in.bottom, 8);
        self.pieWheel.center = CGPointMake(MIN(MAX(self.center.x, L + hw), W - R - hw), MIN(MAX(self.center.y, T + hw), H - B - hw));
        return;
    }
    NSArray<NSValue *> *pts = [self targetCentersInView:host];
    for (NSUInteger i = 0; i < self.menuChildren.count && i < pts.count; i++) {
        self.menuChildren[i].center = pts[i].CGPointValue;
    }
}
- (void)setMenuOpen:(BOOL)open animated:(BOOL)animated {
    if (_menuOpen == open) return;
    _menuOpen = open;
    [self refreshAppearance];
    UIView *host = self.superview;
    if (self.menuChildren.count == 0 || !host) return;
    if ([self.menuLayout isEqualToString:@"pie"]) {
        if (!self.pieWheel) {
            CGFloat orad = self.menuRadius > 0 ? self.menuRadius : MIN(124.0, MIN(host.bounds.size.width, host.bounds.size.height) * 0.34);
            CGFloat irad = self.menuInnerRadius > 0 ? self.menuInnerRadius : MAX(self.bounds.size.width * 0.5 + 6.0, 34.0);
            if (irad >= orad - 20.0) irad = orad * 0.35;
            CGFloat start = self.menuStartAngle != 0 ? self.menuStartAngle : -90.0;
            CGFloat sweep = self.menuSweepAngle != 0 ? self.menuSweepAngle : 360.0;
            ZOPieWheel *pw = [[ZOPieWheel alloc] initWithSlices:self.menuChildren innerRadius:irad outerRadius:orad startAngle:start sweepAngle:sweep style:self.resolvedStyle];
            pw.owner = self; pw.hidden = YES;
            [host addSubview:pw]; self.pieWheel = pw;
        }
        [self layoutMenuInView:host];
        if (open) {
            self.pieWheel.hidden = NO; self.pieWheel.alpha = 0;
            self.pieWheel.transform = CGAffineTransformMakeScale(0.65, 0.65);
            [host bringSubviewToFront:self.pieWheel];
            [host bringSubviewToFront:self];
            void (^apply)(void) = ^{ self.pieWheel.alpha = self.baseAlpha > 0 ? self.baseAlpha : self.alpha; self.pieWheel.transform = CGAffineTransformIdentity; };
            if (animated) [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:apply completion:nil];
            else apply();
        } else {
            self.pieWheel.highlightedIndex = -1;
            void (^collapse)(void) = ^{ self.pieWheel.alpha = 0; self.pieWheel.transform = CGAffineTransformMakeScale(0.65, 0.65); };
            void (^done)(BOOL) = ^(BOOL f) { if (!self.menuOpen) { self.pieWheel.hidden = YES; self.pieWheel.transform = CGAffineTransformIdentity; } };
            if (animated) [UIView animateWithDuration:0.12 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:collapse completion:done];
            else { collapse(); done(YES); }
        }
        return;
    }
    if (open) {
        NSArray<NSValue *> *pts = [self targetCentersInView:host];
        for (NSUInteger i = 0; i < self.menuChildren.count && i < pts.count; i++) {
            ZOButton *c = self.menuChildren[i];
            c.hidden = NO; c.center = self.center; c.alpha = 0;
            c.transform = CGAffineTransformMakeScale(0.5, 0.5);
            [host bringSubviewToFront:c];
        }
        [host bringSubviewToFront:self];
        void (^apply)(void) = ^{
            for (NSUInteger i = 0; i < self.menuChildren.count && i < pts.count; i++) {
                ZOButton *c = self.menuChildren[i];
                c.center = pts[i].CGPointValue;
                c.alpha = c.baseAlpha > 0 ? c.baseAlpha : self.alpha;
                c.transform = CGAffineTransformIdentity;
            }
        };
        if (animated) [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:apply completion:nil];
        else apply();
    } else {
        void (^collapse)(void) = ^{
            for (ZOButton *c in self.menuChildren) {
                c.center = self.center; c.alpha = 0;
                c.transform = CGAffineTransformMakeScale(0.5, 0.5);
            }
        };
        void (^done)(BOOL) = ^(BOOL finished) {
            if (self.menuOpen) return;
            for (ZOButton *c in self.menuChildren) { c.hidden = YES; c.transform = CGAffineTransformIdentity; }
        };
        if (animated) [UIView animateWithDuration:0.12 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:collapse completion:done];
        else { collapse(); done(YES); }
    }
}
- (void)fireScroll {
    Ev e = {.type = EV_SCROLL, .x = 0, .y = (self.code >= 0 ? 1.0 : -1.0)};
    push_event(e);
}
- (void)emitActionDown:(BOOL)d {
    if (self.chordCodes.count > 0) {
        if (d) { for (NSNumber *n in self.chordCodes) push_key(n.intValue, GLFW_PRESS); }
        else { for (NSNumber *n in [self.chordCodes reverseObjectEnumerator]) push_key(n.intValue, GLFW_RELEASE); }
        return;
    }
    if (self.kind == 0) push_key(self.code, d ? GLFW_PRESS : GLFW_RELEASE);
    else if (self.kind == 1) push_mouse(self.code, d ? GLFW_PRESS : GLFW_RELEASE);
    else if (self.kind == 5) vpad_button(self.code, d);
    else if (self.kind == 6) vpad_axis(4 + (self.code ? 1 : 0), d ? 1.0f : -1.0f);
    else if (self.kind == 8 && d) [self fireScroll];
}
- (void)fireActionDict:(NSDictionary *)act {
    if (![act isKindOfClass:NSDictionary.class]) return;
    NSArray *codes = [act[@"codes"] isKindOfClass:NSArray.class] ? act[@"codes"] : nil;
    if (codes.count > 0) {
        for (id n in codes) if ([n respondsToSelector:@selector(intValue)]) push_key([n intValue], GLFW_PRESS);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.09 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            for (id n in [codes reverseObjectEnumerator]) if ([n respondsToSelector:@selector(intValue)]) push_key([n intValue], GLFW_RELEASE);
        });
        return;
    }
    NSString *ks = [act[@"kind"] isKindOfClass:NSString.class] ? act[@"kind"] : @"key";
    int c = [act[@"code"] intValue];
    if ([ks isEqualToString:@"scroll"]) { Ev e = {.type = EV_SCROLL, .x = 0, .y = (c >= 0 ? 1.0 : -1.0)}; push_event(e); return; }
    int k = [ks isEqualToString:@"mouse"] ? 1 : [ks isEqualToString:@"padbtn"] ? 5 : [ks isEqualToString:@"padtrig"] ? 6 : 0;
    if (k == 0) push_key(c, GLFW_PRESS);
    else if (k == 1) push_mouse(c, GLFW_PRESS);
    else if (k == 5) vpad_button(c, YES);
    else if (k == 6) vpad_axis(4 + (c ? 1 : 0), 1.0f);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.09 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (k == 0) push_key(c, GLFW_RELEASE);
        else if (k == 1) push_mouse(c, GLFW_RELEASE);
        else if (k == 5) vpad_button(c, NO);
        else if (k == 6) vpad_axis(4 + (c ? 1 : 0), -1.0f);
    });
}
- (void)setDown:(BOOL)d {
    if (_down == d) return; _down = d;
    [self refreshAppearance];
    GLFWiOSView *gv = (GLFWiOSView *)self.superview;
    if (self.kind == 7) {
        if (d && ![self.menuTrigger isEqualToString:@"hold"]) [self setMenuOpen:!self.menuOpen animated:YES];
        return;
    }
    if (self.kind == 2) { if (d) [gv toggleKeyboard]; return; }
    if (self.kind == 3) { if (d) [gv toggleControls]; return; }
    if (self.kind == 4) { if (d) [gv toggleMode]; return; }
    if (self.kind == 8 || self.repeatMs > 0) {
        [self.repeatTimer invalidate]; self.repeatTimer = nil;
        if (d) {
            [self emitActionDown:YES];
            NSTimeInterval interval = (self.repeatMs > 0 ? self.repeatMs : 120) / 1000.0;
            __weak ZOButton *wb = self;
            self.repeatTimer = [NSTimer scheduledTimerWithTimeInterval:interval repeats:YES block:^(NSTimer *t) {
                if (!wb || !wb.down) { [t invalidate]; return; }
                if (wb.kind == 8) [wb fireScroll];
                else { [wb emitActionDown:NO]; [wb emitActionDown:YES]; }
            }];
        } else if (self.kind != 8) {
            [self emitActionDown:NO];
        }
        return;
    }
    [self emitActionDown:d];
}
- (void)updateHoldHover:(UITouch *)t {
    UIView *host = self.superview;
    if (!host) return;
    if (self.pieWheel) {
        NSInteger idx = [self.pieWheel sliceIndexAtPoint:[t locationInView:self.pieWheel]];
        self.holdHoverIndex = idx;
        self.pieWheel.highlightedIndex = idx;
        return;
    }
    CGPoint p = [t locationInView:host];
    NSInteger best = -1; CGFloat bestD = 1e9;
    for (NSUInteger i = 0; i < self.menuChildren.count; i++) {
        ZOButton *c = self.menuChildren[i];
        CGFloat d = hypot(p.x - c.center.x, p.y - c.center.y);
        if (d <= c.bounds.size.width * 0.72 && d < bestD) { bestD = d; best = (NSInteger)i; }
    }
    self.holdHoverIndex = best;
    for (NSUInteger i = 0; i < self.menuChildren.count; i++) {
        ZOButton *c = self.menuChildren[i];
        BOOL hi = ((NSInteger)i == best);
        if (c.shapeFillLayer) c.shapeFillLayer.fillColor = (hi ? c.activeFill : c.normalFill).CGColor;
        else c.backgroundColor = hi ? c.activeFill : c.normalFill;
    }
}
- (void)touchesBegan:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e {
    if (self.kind == 7 && [self.menuTrigger isEqualToString:@"hold"]) {
        self.down = YES;
        self.holdHoverIndex = -1;
        [self setMenuOpen:YES animated:YES];
        return;
    }
    if (self.toggleMode && self.kind != 7) {
        self.toggledOn = !self.toggledOn;
        [self emitActionDown:self.toggledOn];
        [self refreshAppearance];
        return;
    }
    self.swipeConsumed = NO;
    self.touchStartPt = [t.anyObject locationInView:self];
    self.down = YES;
}
- (void)touchesMoved:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e {
    if (self.kind == 7 && [self.menuTrigger isEqualToString:@"hold"]) {
        [self updateHoldHover:t.anyObject];
        return;
    }
    if (!self.swipeConsumed && (self.swipeUp || self.swipeDown || self.swipeLeft || self.swipeRight)) {
        CGPoint p = [t.anyObject locationInView:self];
        CGFloat dx = p.x - self.touchStartPt.x, dy = p.y - self.touchStartPt.y;
        if (hypot(dx, dy) >= 18.0) {
            NSDictionary *act = (fabs(dx) > fabs(dy)) ? (dx > 0 ? self.swipeRight : self.swipeLeft) : (dy > 0 ? self.swipeDown : self.swipeUp);
            if (act) {
                self.swipeConsumed = YES;
                self.down = NO;
                [self fireActionDict:act];
            }
        }
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e {
    if (self.kind == 7 && [self.menuTrigger isEqualToString:@"hold"]) {
        NSInteger idx = self.holdHoverIndex;
        if (self.pieWheel) {
            [self.pieWheel fireSliceAtIndex:idx];
            self.pieWheel.highlightedIndex = -1;
        } else if (idx >= 0 && idx < (NSInteger)self.menuChildren.count) {
            ZOButton *c = self.menuChildren[idx];
            if (c.shapeFillLayer) c.shapeFillLayer.fillColor = c.normalFill.CGColor;
            else c.backgroundColor = c.normalFill;
            if (c.toggleMode) { c.toggledOn = !c.toggledOn; [c emitActionDown:c.toggledOn]; [c refreshAppearance]; }
            else {
                [c emitActionDown:YES];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.09 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [c emitActionDown:NO]; });
            }
        }
        self.holdHoverIndex = -1;
        self.down = NO;
        [self setMenuOpen:NO animated:YES];
        return;
    }
    if (self.toggleMode && self.kind != 7) return;
    self.down = NO;
    if (self.parentMenu && self.parentMenu.menuAutoClose) [self.parentMenu setMenuOpen:NO animated:YES];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)e {
    if (self.kind == 7 && [self.menuTrigger isEqualToString:@"hold"]) {
        self.holdHoverIndex = -1;
        if (self.pieWheel) self.pieWheel.highlightedIndex = -1;
        for (ZOButton *c in self.menuChildren) {
            if (c.shapeFillLayer) c.shapeFillLayer.fillColor = c.normalFill.CGColor;
            else c.backgroundColor = c.normalFill;
        }
        self.down = NO;
        [self setMenuOpen:NO animated:YES];
        return;
    }
    if (self.toggleMode && self.kind != 7) return;
    self.down = NO;
}
@end

@interface ZOJoystick : UIView
@property (nonatomic) BOOL up, left, down, right;
@property (nonatomic, strong) CAShapeLayer *thumb;
@property (nonatomic) CGPoint norm;
@end
@implementation ZOJoystick
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = [UIColor colorWithWhite:0.1 alpha:0.35];
        self.layer.cornerRadius = f.size.width / 2; self.layer.borderWidth = 2; self.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.5].CGColor;
        CGFloat t = f.size.width * 0.38;
        self.thumb = [CAShapeLayer layer];
        self.thumb.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(-t / 2, -t / 2, t, t)].CGPath;
        self.thumb.fillColor = [UIColor colorWithWhite:1 alpha:0.55].CGColor;
        self.thumb.position = CGPointMake(f.size.width / 2, f.size.height / 2);
        [self.layer addSublayer:self.thumb];
    }
    return self;
}
- (void)update:(UITouch *)t {
    CGFloat r = self.bounds.size.width / 2; CGPoint c = CGPointMake(r, r), p = [t locationInView:self];
    CGFloat dx = p.x - c.x, dy = p.y - c.y, len = hypot(dx, dy);
    if (len > r) { dx *= r / len; dy *= r / len; len = r; }
    [CATransaction begin]; [CATransaction setDisableActions:YES]; self.thumb.position = CGPointMake(c.x + dx, c.y + dy); [CATransaction commit];
    CGFloat thr = r * 0.30;
    [self set:dy < -thr key:87 flag:&_up]; [self set:dx < -thr key:65 flag:&_left];
    [self set:dy > thr key:83 flag:&_down]; [self set:dx > thr key:68 flag:&_right];
}
- (void)set:(BOOL)v key:(int)key flag:(BOOL *)f { if (*f != v) { *f = v; push_key(key, v ? GLFW_PRESS : GLFW_RELEASE); } }
- (void)reset {
    [self set:NO key:87 flag:&_up]; [self set:NO key:65 flag:&_left]; [self set:NO key:83 flag:&_down]; [self set:NO key:68 flag:&_right];
    CGFloat r = self.bounds.size.width / 2;
    [CATransaction begin]; [CATransaction setDisableActions:YES]; self.thumb.position = CGPointMake(r, r); [CATransaction commit];
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self update:ts.anyObject]; }
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self update:ts.anyObject]; }
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self reset]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self reset]; }
@end

// Virtual gamepad stick: moves a GLFW joystick stick (code 0 = left axes 0/1, 1 = right axes 2/3) instead of pressing keys.
@interface ZOVStick : ZOJoystick
@property (nonatomic) int axisBase;
@end
@implementation ZOVStick
- (void)update:(UITouch *)t {
    CGFloat r = self.bounds.size.width / 2; CGPoint c = CGPointMake(r, r), p = [t locationInView:self];
    CGFloat dx = p.x - c.x, dy = p.y - c.y, len = hypot(dx, dy);
    if (len > r) { dx *= r / len; dy *= r / len; }
    [CATransaction begin]; [CATransaction setDisableActions:YES]; self.thumb.position = CGPointMake(c.x + dx, c.y + dy); [CATransaction commit];
    vpad_axis(self.axisBase, dx / r); vpad_axis(self.axisBase + 1, dy / r);        // GLFW: +Y is down, as on screen
}
- (void)reset {
    vpad_axis(self.axisBase, 0); vpad_axis(self.axisBase + 1, 0);
    CGFloat r = self.bounds.size.width / 2;
    [CATransaction begin]; [CATransaction setDisableActions:YES]; self.thumb.position = CGPointMake(r, r); [CATransaction commit];
}
@end

// Aiming stick: while it is pushed past a small dead zone it holds the right mouse button (the game's aim stance) and puts the cursor around the
// player, in the pushed direction, so the character turns and aims that way. Pair it with ATK for firing. Letting go releases the aim.
@interface ZOAimStick : UIView
@property (nonatomic, strong) CAShapeLayer *thumb;
@property (nonatomic) CGPoint norm;
@property (nonatomic) BOOL aiming;
@property (nonatomic, strong) NSTimer *autoTimer;      // "Aim Stick Attack: Auto": attacks over and over while the stick is pushed
@end
@implementation ZOAimStick
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        self.multipleTouchEnabled = YES;
        self.backgroundColor = [UIColor colorWithRed:0.35 green:0.08 blue:0.06 alpha:0.30];
        self.layer.cornerRadius = f.size.width / 2; self.layer.borderWidth = 2; self.layer.borderColor = [UIColor colorWithRed:1 green:0.55 blue:0.5 alpha:0.55].CGColor;
        CGFloat t = f.size.width * 0.38;
        self.thumb = [CAShapeLayer layer];
        self.thumb.path = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(-t / 2, -t / 2, t, t)].CGPath;
        self.thumb.fillColor = [UIColor colorWithRed:1 green:0.6 blue:0.55 alpha:0.6].CGColor;
        self.thumb.position = CGPointMake(f.size.width / 2, f.size.height / 2);
        [self.layer addSublayer:self.thumb];
    }
    return self;
}
- (void)update:(UITouch *)t {
    CGFloat r = self.bounds.size.width / 2; CGPoint p = [t locationInView:self];
    CGFloat dx = p.x - r, dy = p.y - r, len = hypot(dx, dy);
    if (len > r) { dx *= r / len; dy *= r / len; len = r; }
    [CATransaction begin]; [CATransaction setDisableActions:YES]; self.thumb.position = CGPointMake(r + dx, r + dy); [CATransaction commit];
    GLFWiOSView *gv = (GLFWiOSView *)self.superview;
    if (len > r * 0.25) {
        if (!self.aiming) {
            self.aiming = YES; aim_hold(YES);
            if ([NSUserDefaults.standardUserDefaults integerForKey:@"zom.aimAttackMode"] == 2) { __weak ZOAimStick *w = self; self.autoTimer = auto_attack_start(^BOOL{ return w.aiming; }); }
        }
        CGFloat reach = MIN(gv.bounds.size.width, gv.bounds.size.height) * 0.42;       // how far from the player the cursor goes at full push
        CGPoint c = CGPointMake(gv.bounds.size.width / 2, gv.bounds.size.height / 2);   // the game keeps the player at the centre of the screen
        [gv moveCursorTo:CGPointMake(c.x + dx / r * reach, c.y + dy / r * reach)];
    } else if (self.aiming) [self stopAiming];
}
// Letting go releases the aim. With "Aim Stick Attack: On Release" the stance is kept for a moment and one attack is fired first (the cursor stays where
// the stick put it, so the swing goes that way). "Auto" attacks all the while the stick is pushed instead (see update:).
- (void)stopAiming {
    self.aiming = NO;
    [self.autoTimer invalidate]; self.autoTimer = nil;
    if ([NSUserDefaults.standardUserDefaults integerForKey:@"zom.aimAttackMode"] != 1) { aim_hold(NO); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        click_left(0.10);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.16 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ aim_hold(NO); });
    });
}
- (void)reset {
    if (self.aiming) [self stopAiming];
    CGFloat r = self.bounds.size.width / 2;
    [CATransaction begin]; [CATransaction setDisableActions:YES]; self.thumb.position = CGPointMake(r, r); [CATransaction commit];
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self update:ts.anyObject]; }
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self update:ts.anyObject]; }
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self reset]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { [self reset]; }
@end

// Receives soft-keyboard text and turns it into GLFW key/char events. Unhandled hardware key presses pass up the responder chain to the game view.
@interface ZOKeyInput : UIView <UIKeyInput>
@end
@implementation ZOKeyInput
- (BOOL)canBecomeFirstResponder { return YES; }
- (BOOL)hasText { return YES; }
- (void)insertText:(NSString *)text {
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar ch = [text characterAtIndex:i];
        if (ch == '\n') { push_key(257, GLFW_PRESS); push_key(257, GLFW_RELEASE); continue; }
        Ev c = {.type = EV_CHAR, .a = ch}; push_event(c);
    }
}
- (void)deleteBackward { push_key(259, GLFW_PRESS); push_key(259, GLFW_RELEASE); }
- (UIKeyboardType)keyboardType { return UIKeyboardTypeASCIICapable; }
- (UITextAutocorrectionType)autocorrectionType { return UITextAutocorrectionTypeNo; }
- (UITextAutocapitalizationType)autocapitalizationType { return UITextAutocapitalizationTypeNone; }
@end

// ProMotion hint. A bare CAMetalLayer gives the system no reason to leave the 60 Hz mode, so frames pace at 59.99 even with
// CADisableMinimumFrameDurationOnPhone set. A display link that asks for up to 120 Hz keeps the panel in its fast mode; it does no work itself.
@interface ZOFrameRateHint : NSObject
- (void)tick:(CADisplayLink *)link;
@end
@implementation ZOFrameRateHint
- (void)tick:(CADisplayLink *)link {}
@end
static void frame_rate_hint_start(void) {
    static CADisplayLink *link; static ZOFrameRateHint *target;
    if (link) return;
    NSInteger rr = [NSUserDefaults.standardUserDefaults integerForKey:@"zom.refreshRate"];     // 0: 60 Hz (default), 1: up to 120 Hz
    if (rr != 1) {
        // Without a ProMotion display link, the system stays in 60 Hz mode even with CADisableMinimumFrameDurationOnPhone set.
        glfwi_log("frame rate hint: 60 Hz (ProMotion hint off)");
        return;
    }
    target = [ZOFrameRateHint new];
    link = [CADisplayLink displayLinkWithTarget:target selector:@selector(tick:)];
    link.preferredFrameRateRange = CAFrameRateRangeMake(60, 120, 120);
    [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    glfwi_log("frame rate hint: requesting up to 120 Hz (max display %ld Hz)", (long)UIScreen.mainScreen.maximumFramesPerSecond);
}

@implementation GLFWiOSView
+ (Class)layerClass { return [CAMetalLayer class]; }
- (BOOL)canBecomeFirstResponder { return YES; }

// ---- pointer emulation on the empty area. Trackpad mode: a drawn virtual cursor moved by relative drags;
// tap = left click, long press = hold button (drag & drop), two-finger tap = right click. Direct mode: cursor jumps to the finger.
- (void)moveCursorTo:(CGPoint)p {
    p.x = MAX(0, MIN(self.bounds.size.width - 1, p.x)); p.y = MAX(0, MIN(self.bounds.size.height - 1, p.y));
    self.cursorPt = p;
    [CATransaction begin]; [CATransaction setDisableActions:YES]; self.cursorLayer.position = p; [CATransaction commit];
    push_cursor(p.x * g_ptrScale, p.y * g_ptrScale);
}
- (void)clickAfter:(double)delay hold:(double)hold button:(int)b {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        push_mouse(b, GLFW_PRESS);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hold * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ push_mouse(b, GLFW_RELEASE); });
    });
}
- (void)touchesBegan:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (!self.touchStarts) self.touchStarts = [NSMapTable weakToStrongObjectsMapTable];
    for (UITouch *f in ts) [self.touchStarts setObject:@(f.timestamp) forKey:f];
    if (self.pointerTouch) return;
    UITouch *t = ts.anyObject;
    if (t.type == UITouchTypeIndirectPointer) return;      // physical mouse/trackpad clicks arrive through GCMouse instead
    self.pointerTouch = t; self.moved = NO; self.holding = NO;
    CGPoint p = [t locationInView:self];
    self.lastPt = p; self.startPt = p; self.startTime = CACurrentMediaTime();
    if (!self.trackpad) { [self moveCursorTo:p]; }
    if (input_log_enabled()) glfwi_log("touch began at %.0f,%.0f (cursor %.0f,%.0f, mode %s)", p.x, p.y, self.cursorPt.x, self.cursorPt.y, self.trackpad ? "pad" : "direct");
    __weak GLFWiOSView *ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 450 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{   // long press -> hold left button
        GLFWiOSView *s = ws; if (!s || s.pointerTouch != t || s.moved || s.holding) return;
        s.holding = YES; [s moveCursorTo:s.startPt]; push_mouse(0, GLFW_PRESS);
    });
}
// Cursor speed for the on-screen pad (trackpad) mode: the launcher's "Mouse Sensitivity" (zom.mouseSens, 1.0 = one point of cursor per point of finger).
static CGFloat touch_sensitivity(void) {
    static CGFloat v; static dispatch_once_t once;
    dispatch_once(&once, ^{
        double d = [NSUserDefaults.standardUserDefaults doubleForKey:@"zom.mouseSens"];
        v = d > 0 ? MAX(0.2, MIN(4.0, d)) : 1.0;
        glfwi_log("touch mouse sensitivity %.2f", v);
    });
    return v;
}
- (void)touchesMoved:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e {
    if (!self.pointerTouch || ![ts containsObject:self.pointerTouch]) return;
    CGPoint p = [self.pointerTouch locationInView:self];
    if (hypot(p.x - self.startPt.x, p.y - self.startPt.y) > 10) self.moved = YES;
    if (self.trackpad) { CGFloat k = touch_sensitivity(); [self moveCursorTo:CGPointMake(self.cursorPt.x + (p.x - self.lastPt.x) * k, self.cursorPt.y + (p.y - self.lastPt.y) * k)]; }
    else [self moveCursorTo:p];
    self.lastPt = p;
}
- (void)finishPointer:(UITouch *)t cancelled:(BOOL)cancelled {
    if (t != self.pointerTouch) return;
    self.pointerTouch = nil;
    if (self.holding) { self.holding = NO; push_mouse(0, GLFW_RELEASE); return; }
    BOOL tap = !cancelled && !self.moved && (CACurrentMediaTime() - self.startTime) < 0.40;
    if (input_log_enabled()) glfwi_log("touch end tap=%d moved=%d", tap, self.moved);
    if (tap) {
        // hybrid: a tap clicks where the finger is (the pointer warps there first so the game sees hover, then the press)
        [self moveCursorTo:self.startPt];
        [self clickAfter:0.09 hold:0.14 button:0];
    }
}
- (void)touchesEnded:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { for (UITouch *f in ts) [self.touchStarts removeObjectForKey:f]; [self finishPointer:ts.anyObject cancelled:NO]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)ts withEvent:(UIEvent *)e { for (UITouch *f in ts) [self.touchStarts removeObjectForKey:f]; [self finishPointer:ts.anyObject cancelled:YES]; }
- (void)twoFingerTap:(UITapGestureRecognizer *)g { if (g.state == UIGestureRecognizerStateRecognized) [self clickAfter:0.0 hold:0.14 button:1]; }
- (void)toggleMode {
    self.trackpad = !self.trackpad;
    self.modeButton.label.text = self.trackpad ? @"PAD" : @"TCH";
    [self updateCursorVisibility];
}
- (void)mouseDelta:(CGPoint)d { [self moveCursorTo:CGPointMake(self.cursorPt.x + d.x, self.cursorPt.y + d.y)]; }
- (void)setMouseConnected:(BOOL)on {
    self.mouseActive = on;
    [self updateCursorVisibility];      // the drawn cursor stays visible while a mouse is attached, whatever the touch mode
    [NSNotificationCenter.defaultCenter postNotificationName:@"ZomIOSMouseConnected" object:@(on)];   // the host view controller captures the system pointer
}

// ---- two-finger scroll (mouse wheel)
- (void)scrolled:(UIPanGestureRecognizer *)g {
    CGPoint v = [g translationInView:self]; [g setTranslation:CGPointZero inView:self];
    Ev e = {.type = EV_SCROLL, .x = 0, .y = -v.y / 12.0}; push_event(e);
}

// ---- soft keyboard: a separate hidden UIKeyInput view takes focus only while KB is on, so the game view (which stays first responder
// for hardware keys) never has an input view and iOS reserves no keyboard area.
- (void)toggleKeyboard {
    self.keyboardShown = !self.keyboardShown;
    if (!self.kbInput) { self.kbInput = [[ZOKeyInput alloc] initWithFrame:CGRectMake(0, 0, 1, 1)]; self.kbInput.alpha = 0.01; self.kbInput.userInteractionEnabled = NO; [self addSubview:self.kbInput]; }
    if (self.keyboardShown) [self.kbInput becomeFirstResponder];
    else { [self.kbInput resignFirstResponder]; [self becomeFirstResponder]; }
}
- (void)toggleControls {
    self.controlsHidden = !self.controlsHidden;
    self.hideButton.label.text = self.controlsHidden ? @"SHOW" : @"HIDE";
    [self updateControlVisibility];
}
// On-screen controls disappear while a physical controller, or a keyboard and mouse together, are connected and return when unplugged (or the user hid them).
// The drawn pointer is invisible while a controller is connected; touch still moves and clicks it, you just don't see it.
- (void)updateCursorVisibility {
    self.cursorLayer.hidden = self.padConnected || (!self.trackpad && !self.mouseActive);
}
- (void)updateControlVisibility {
    [self updateCursorVisibility];
    BOOL away = self.padConnected || kbm_connected();       // a controller, or a physical keyboard together with a mouse
    for (UIView *v in self.controls) {
        v.hidden = self.controlsHidden || away;
        if (v.hidden && [v isKindOfClass:ZOButton.class] && ((ZOButton *)v).kind == 7) [(ZOButton *)v setMenuOpen:NO animated:NO];
    }
    self.hideButton.hidden = away; self.modeButton.hidden = away;
}
- (void)setPadConnected:(BOOL)on { if (_padConnected == on) return; _padConnected = on; [self updateControlVisibility]; glfwi_log("controller %s: on-screen controls %s", on ? "connected" : "disconnected", on ? "hidden" : "shown"); }

// ---- hardware keyboard
- (void)press:(NSSet<UIPress *> *)presses action:(int)action {
    for (UIPress *p in presses) {
        UIKey *k = p.key; if (!k) continue;
        int key = glfw_key_from_hid(k.keyCode);
        if (key >= 0) push_key(key, action);
        if (action != GLFW_RELEASE && k.characters.length == 1) {
            unichar ch = [k.characters characterAtIndex:0];
            if (ch >= 32 && ch != 127 && !(ch >= 0xF700 && ch <= 0xF8FF)) { Ev c = {.type = EV_CHAR, .a = ch}; push_event(c); }
        }
    }
}
- (void)pressesBegan:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { [self press:p action:GLFW_PRESS]; }
- (void)pressesEnded:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { [self press:p action:GLFW_RELEASE]; }
- (void)pressesCancelled:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { [self press:p action:GLFW_RELEASE]; }

static void zo_apply_stick_style(UIView *v, CAShapeLayer *thumb, NSDictionary *st, BOOL isAim) {
    if (![st isKindOfClass:NSDictionary.class]) return;
    UIColor *fc = zo_color_hex(st[@"fill"], nil);
    UIColor *bc = zo_color_hex(st[@"border"], nil);
    UIColor *tc = zo_color_hex(st[@"textColor"], nil);
    if (fc && !isAim) v.backgroundColor = fc;
    if (bc && !isAim) v.layer.borderColor = bc.CGColor;
    if ([st[@"borderWidth"] respondsToSelector:@selector(doubleValue)]) v.layer.borderWidth = MAX(0, MIN(8, [st[@"borderWidth"] doubleValue]));
    if (tc && !isAim) thumb.fillColor = [tc colorWithAlphaComponent:0.55].CGColor;
}

static void zo_apply_behavior(ZOButton *b, NSDictionary *beh) {
    if (![beh isKindOfClass:NSDictionary.class]) return;
    if ([beh[@"toggle"] respondsToSelector:@selector(boolValue)]) b.toggleMode = [beh[@"toggle"] boolValue];
    if ([beh[@"repeatMs"] respondsToSelector:@selector(integerValue)]) b.repeatMs = MAX(30, MIN(2000, [beh[@"repeatMs"] integerValue]));
    if ([beh[@"codes"] isKindOfClass:NSArray.class]) {
        NSMutableArray<NSNumber *> *arr = [NSMutableArray array];
        for (id n in (NSArray *)beh[@"codes"]) if ([n respondsToSelector:@selector(intValue)]) [arr addObject:@([n intValue])];
        if (arr.count > 0) b.chordCodes = arr;
    }
    if ([beh[@"swipeUp"] isKindOfClass:NSDictionary.class]) b.swipeUp = beh[@"swipeUp"];
    if ([beh[@"swipeDown"] isKindOfClass:NSDictionary.class]) b.swipeDown = beh[@"swipeDown"];
    if ([beh[@"swipeLeft"] isKindOfClass:NSDictionary.class]) b.swipeLeft = beh[@"swipeLeft"];
    if ([beh[@"swipeRight"] isKindOfClass:NSDictionary.class]) b.swipeRight = beh[@"swipeRight"];
}

// ---- layout of the overlay
// Builds the controls from the layout saved by the launcher's touch editor (UserDefaults "zom.touchLayout", JSON). NO = none saved.
- (BOOL)installSavedLayout {
    BOOL vpad = [NSUserDefaults.standardUserDefaults boolForKey:@"zom.virtualPad"];       // virtual gamepad: its own layout
    NSString *json = [NSUserDefaults.standardUserDefaults stringForKey:vpad ? @"zom.padLayout" : @"zom.touchLayout"];
    NSDictionary *lay = json.length ? [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] : nil;
    NSArray *items = [lay isKindOfClass:NSDictionary.class] ? lay[@"items"] : nil;
    if (![items isKindOfClass:NSArray.class] || items.count == 0) return NO;
    CGFloat alpha = [lay[@"opacity"] respondsToSelector:@selector(doubleValue)] ? MAX(0.2, MIN(1.0, [lay[@"opacity"] doubleValue])) : 1.0;
    NSDictionary *theme = [lay[@"theme"] isKindOfClass:NSDictionary.class] ? lay[@"theme"] : nil;
    int tag = 30;
    for (NSDictionary *it in items) {
        if (![it isKindOfClass:NSDictionary.class]) continue;
        NSString *kind = it[@"kind"]; if (![kind isKindOfClass:NSString.class]) continue;
        CGFloat size = [it[@"size"] doubleValue]; if (size < 24) size = 62;
        CGPoint norm = CGPointMake([it[@"x"] doubleValue], [it[@"y"] doubleValue]);
        if (norm.x == 0 && norm.y == 0) norm = CGPointMake(0.5, 0.5);
        NSString *label = [it[@"label"] isKindOfClass:NSString.class] ? it[@"label"] : @"";
        int code = [it[@"code"] intValue];
        NSDictionary *st = zo_merge_style(theme, it[@"style"]);
        if ([kind isEqualToString:@"aimstick"]) {
            ZOAimStick *a = [[ZOAimStick alloc] initWithFrame:CGRectMake(0, 0, size, size)]; a.tag = tag++; a.norm = norm; a.alpha = alpha;
            zo_apply_stick_style(a, a.thumb, st, YES);
            [self addSubview:a]; [self.controls addObject:a]; continue;
        }
        if ([kind isEqualToString:@"padstick"]) {
            ZOVStick *j = [[ZOVStick alloc] initWithFrame:CGRectMake(0, 0, size, size)]; j.tag = tag++; j.norm = norm; j.alpha = alpha; j.axisBase = code ? 2 : 0;
            zo_apply_stick_style(j, j.thumb, st, NO);
            [self addSubview:j]; [self.controls addObject:j]; continue;
        }
        if ([kind isEqualToString:@"stick"]) {
            ZOJoystick *j = [[ZOJoystick alloc] initWithFrame:CGRectMake(0, 0, size, size)]; j.tag = tag++; j.norm = norm; j.alpha = alpha;
            zo_apply_stick_style(j, j.thumb, st, NO);
            [self addSubview:j]; [self.controls addObject:j]; continue;
        }
        int k = [kind isEqualToString:@"key"] ? 0 : [kind isEqualToString:@"mouse"] ? 1 : [kind isEqualToString:@"keyboard"] ? 2 : [kind isEqualToString:@"hide"] ? 3 : [kind isEqualToString:@"mode"] ? 4 : [kind isEqualToString:@"padbtn"] ? 5 : [kind isEqualToString:@"padtrig"] ? 6 : [kind isEqualToString:@"radial"] ? 7 : [kind isEqualToString:@"scroll"] ? 8 : -1;
        if (k < 0) continue;
        ZOButton *b = [ZOButton buttonWithTitle:label kind:k code:code size:size style:st]; b.norm = norm; b.alpha = alpha; b.baseAlpha = alpha; b.tag = tag++;
        zo_apply_behavior(b, it[@"behavior"]);
        [self addSubview:b];
        if (k == 7) {
            NSDictionary *mc = [it[@"menu"] isKindOfClass:NSDictionary.class] ? it[@"menu"] : nil;
            if ([mc[@"layout"] isKindOfClass:NSString.class]) b.menuLayout = [mc[@"layout"] lowercaseString];
            if ([mc[@"trigger"] isKindOfClass:NSString.class]) b.menuTrigger = [mc[@"trigger"] lowercaseString];
            if ([mc[@"radius"] respondsToSelector:@selector(doubleValue)]) b.menuRadius = MAX(40, MIN(220, [mc[@"radius"] doubleValue]));
            if ([mc[@"innerRadius"] respondsToSelector:@selector(doubleValue)]) b.menuInnerRadius = MAX(12, MIN(140, [mc[@"innerRadius"] doubleValue]));
            if ([mc[@"startAngle"] respondsToSelector:@selector(doubleValue)]) b.menuStartAngle = [mc[@"startAngle"] doubleValue];
            if ([mc[@"sweepAngle"] respondsToSelector:@selector(doubleValue)]) b.menuSweepAngle = [mc[@"sweepAngle"] doubleValue];
            if ([mc[@"columns"] respondsToSelector:@selector(integerValue)]) b.menuColumns = MAX(1, MIN(6, [mc[@"columns"] integerValue]));
            if ([mc[@"gap"] respondsToSelector:@selector(doubleValue)]) b.menuGap = MAX(0, MIN(40, [mc[@"gap"] doubleValue]));
            if ([mc[@"autoClose"] respondsToSelector:@selector(boolValue)]) b.menuAutoClose = [mc[@"autoClose"] boolValue];
            NSArray *kids = [it[@"children"] isKindOfClass:NSArray.class] ? it[@"children"] : nil;
            b.menuChildren = [NSMutableArray array];
            for (NSDictionary *ch in kids) {
                if (![ch isKindOfClass:NSDictionary.class]) continue;
                NSString *ck = ch[@"kind"]; if (![ck isKindOfClass:NSString.class]) continue;
                int childKind = [ck isEqualToString:@"key"] ? 0 : [ck isEqualToString:@"mouse"] ? 1 : [ck isEqualToString:@"padbtn"] ? 5 : [ck isEqualToString:@"padtrig"] ? 6 : [ck isEqualToString:@"scroll"] ? 8 : -1;
                if (childKind < 0) continue;
                CGFloat cs = [ch[@"size"] doubleValue]; if (cs < 24) cs = 48;
                NSString *cl = [ch[@"label"] isKindOfClass:NSString.class] ? ch[@"label"] : @"";
                int cc = [ch[@"code"] intValue];
                NSDictionary *cst = zo_merge_style(theme, ch[@"style"]);
                ZOButton *cb = [ZOButton buttonWithTitle:cl kind:childKind code:cc size:cs style:cst];
                zo_apply_behavior(cb, ch[@"behavior"]);
                cb.parentMenu = b;
                cb.hidden = YES; cb.alpha = alpha; cb.baseAlpha = alpha; cb.tag = 0;
                [self addSubview:cb];
                [b.menuChildren addObject:cb];
            }
        }
        if (k == 3) { self.hideButton = b; b.tag = 19; }
        else if (k == 4) { self.modeButton = b; b.tag = 20; }
        else [self.controls addObject:b];
    }
    if (!self.hideButton) { self.hideButton = [ZOButton buttonWithTitle:@"HIDE" kind:3 code:0 size:44]; self.hideButton.tag = 19; [self addSubview:self.hideButton]; }   // never lose these two
    if (!self.modeButton) { self.modeButton = [ZOButton buttonWithTitle:@"PAD" kind:4 code:0 size:44]; self.modeButton.tag = 20; [self addSubview:self.modeButton]; }
    glfwi_log("touch layout: %lu saved controls", (unsigned long)items.count);
    return YES;
}
// The two-finger scroll (mouse wheel) and two-finger tap (right click) only count fingers on empty screen. A finger on the joystick or on an action
// button must not count, or holding the stick with one thumb and a button with the other reads as a zoom gesture.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    for (UIView *v = touch.view; v && v != self; v = v.superview)
        if ([v isKindOfClass:ZOButton.class] || [v isKindOfClass:ZOPieWheel.class] || [v isKindOfClass:ZOJoystick.class] || [v isKindOfClass:ZOAimStick.class]) return NO;
    return YES;
}
// The two-finger scroll (the game's zoom) only starts when two fingers on empty screen landed together, so a finger that is already moving the
// cursor plus a second one that touches down later (or rests) does not zoom. "Two-Finger Zoom" in Controls turns it off completely.
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if (g != self.scrollPan) return YES;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud objectForKey:@"zom.twoFingerZoom"] && ![ud boolForKey:@"zom.twoFingerZoom"]) return NO;
    NSArray<NSNumber *> *t = self.touchStarts.objectEnumerator.allObjects;
    return t.count == 2 && fabs(t[0].doubleValue - t[1].doubleValue) < 0.3;
}
- (void)installControls {
    self.multipleTouchEnabled = YES;
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(scrolled:)];
    pan.minimumNumberOfTouches = 2; pan.maximumNumberOfTouches = 2; pan.cancelsTouchesInView = YES;
    pan.delegate = self; self.scrollPan = pan;
    [self addGestureRecognizer:pan];
    UITapGestureRecognizer *two = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(twoFingerTap:)];
    two.delegate = self;
    two.numberOfTouchesRequired = 2; [self addGestureRecognizer:two];
    self.trackpad = YES;
    self.cursorLayer = [CAShapeLayer layer];
    { UIBezierPath *a = [UIBezierPath bezierPath]; [a moveToPoint:CGPointMake(0, 0)]; [a addLineToPoint:CGPointMake(0, 20)]; [a addLineToPoint:CGPointMake(5, 15.5)];
      [a addLineToPoint:CGPointMake(8.5, 23)]; [a addLineToPoint:CGPointMake(11.5, 21.7)]; [a addLineToPoint:CGPointMake(8.2, 14.3)]; [a addLineToPoint:CGPointMake(14.5, 14.3)]; [a closePath];
      self.cursorLayer.path = a.CGPath; self.cursorLayer.fillColor = UIColor.whiteColor.CGColor; self.cursorLayer.strokeColor = UIColor.blackColor.CGColor; self.cursorLayer.lineWidth = 1.5;
      self.cursorLayer.anchorPoint = CGPointZero; self.cursorLayer.zPosition = 1000; self.cursorLayer.bounds = CGRectMake(0, 0, 16, 24); }
    [self.layer addSublayer:self.cursorLayer];
    [self moveCursorTo:CGPointMake(self.bounds.size.width / 2, self.bounds.size.height / 2)];
    self.controls = [NSMutableArray array];
    pads_init(); vpad_refresh();
    if ([self installSavedLayout]) { _padConnected = pad_any_connected(); [self updateControlVisibility]; [self setNeedsLayout]; return; }
    ZOJoystick *js = [[ZOJoystick alloc] initWithFrame:CGRectMake(0, 0, 130, 130)]; js.tag = 1; [self addSubview:js]; [self.controls addObject:js];
    struct { const char *t; int kind, code; int tag; } defs[] = {
        {"ATK", 1, 0, 10}, {"AIM", 1, 1, 11}, {"E", 0, 69, 12}, {"RUN", 0, 340, 13}, {"SPC", 0, 32, 14},
        {"CTRL", 0, 341, 15}, {"TAB", 0, 258, 16}, {"ESC", 0, 256, 17}, {"KB", 2, 0, 18},
    };
    for (size_t i = 0; i < sizeof defs / sizeof defs[0]; i++) {
        BOOL small = defs[i].tag >= 16;
        ZOButton *b = [ZOButton buttonWithTitle:[NSString stringWithUTF8String:defs[i].t] kind:defs[i].kind code:defs[i].code size:small ? 44 : 62];
        b.tag = defs[i].tag; [self addSubview:b]; [self.controls addObject:b];
    }
    self.hideButton = [ZOButton buttonWithTitle:@"HIDE" kind:3 code:0 size:44]; self.hideButton.tag = 19; [self addSubview:self.hideButton];
    self.modeButton = [ZOButton buttonWithTitle:@"PAD" kind:4 code:0 size:44]; self.modeButton.tag = 20; [self addSubview:self.modeButton];
    _padConnected = pad_any_connected(); [self updateControlVisibility];
    [self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    UIEdgeInsets in = self.safeAreaInsets; CGFloat W = self.bounds.size.width, H = self.bounds.size.height;
    CGFloat L = MAX(in.left, 20), R = MAX(in.right, 20), B = MAX(in.bottom, 14), T = MAX(in.top, 10);
    for (UIView *v in self.subviews) {
        CGPoint np = CGPointZero;
        if ([v isKindOfClass:ZOButton.class]) np = ((ZOButton *)v).norm; else if ([v isKindOfClass:ZOJoystick.class]) np = ((ZOJoystick *)v).norm; else if ([v isKindOfClass:ZOAimStick.class]) np = ((ZOAimStick *)v).norm;
        if (np.x != 0 || np.y != 0) {      // saved layout
            CGFloat hw = v.bounds.size.width / 2, hh = v.bounds.size.height / 2;
            v.center = CGPointMake(MIN(MAX(np.x * W, hw), W - hw), MIN(MAX(np.y * H, hh), H - hh));
            if ([v isKindOfClass:ZOButton.class] && ((ZOButton *)v).kind == 7 && ((ZOButton *)v).menuOpen) [(ZOButton *)v layoutMenuInView:self];
            continue;
        }
        switch (v.tag) {
            case 1:  v.center = CGPointMake(L + 70, H - B - 70); break;                       // joystick
            case 10: v.center = CGPointMake(W - R - 40, H - B - 44); break;                    // ATK
            case 11: v.center = CGPointMake(W - R - 112, H - B - 36); break;                   // AIM
            case 12: v.center = CGPointMake(W - R - 40, H - B - 116); break;                   // E
            case 13: v.center = CGPointMake(W - R - 112, H - B - 108); break;                  // RUN
            case 14: v.center = CGPointMake(W - R - 184, H - B - 44); break;                   // SPC
            case 15: v.center = CGPointMake(W - R - 184, H - B - 116); break;                  // CTRL
            case 16: v.center = CGPointMake(W - R - 28 - 3 * 52, T + 26); break;              // TAB
            case 17: v.center = CGPointMake(W - R - 28 - 2 * 52, T + 26); break;              // ESC
            case 18: v.center = CGPointMake(W - R - 28 - 1 * 52, T + 26); break;              // KB
            case 19: v.center = CGPointMake(W - R - 28, T + 26); break;                        // HIDE
            case 20: v.center = CGPointMake(W - R - 28 - 4 * 52, T + 26); break;              // PAD/TCH
        }
    }
}
@end

static UIWindow *find_key_window(void) {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) if (w.isKeyWindow) return w;
        UIWindow *f = ((UIWindowScene *)s).windows.firstObject; if (f) return f;
    }
    return nil;
}

static void run_on_main(dispatch_block_t b) {
    if ([NSThread isMainThread]) b(); else dispatch_sync(dispatch_get_main_queue(), b);
}

static float render_scale(void) {
    const char *e = getenv("ZOMIOS_SCALE");
    float s = e ? (float)atof(e) : 2.0f;
    return s > 0.25f && s <= 4.0f ? s : 2.0f;
}

// ---------------------------------------------------------------- init / terminate ---
GLFW_API int glfwInit(void) {
    if (g_initialized) return 1;
    // gl4es's load-time constructor probes the GPU with its own temporary EGL context on the shared display and then
    // tears the display down. Load it now, before we create our display/context, so that probe cannot destroy ours.
    load_egl();
    if (!g_zink) gl4es_handle();
    mach_timebase_info(&g_tb); g_t0 = mach_absolute_time();
    pads_init();
    mouse_init();
    g_initialized = 1;
    return 1;
}
GLFW_API void glfwTerminate(void) { g_initialized = 0; }
GLFW_API void glfwInitHint(int hint, int value) {}
GLFW_API void glfwInitAllocator(const GLFWallocator *a) {}
GLFW_API void glfwGetVersion(int *major, int *minor, int *rev) { if (major) *major = 3; if (minor) *minor = 4; if (rev) *rev = 0; }
GLFW_API const char *glfwGetVersionString(void) { return "3.4.0 iOS (zomios)"; }
GLFW_API int glfwGetError(const char **desc) { int e = g_lastError; if (desc) *desc = g_lastErrorDesc; g_lastError = 0; return e; }
GLFW_API errorfun glfwSetErrorCallback(errorfun cb) { errorfun o = g_errorCb; g_errorCb = cb; return o; }
GLFW_API int glfwGetPlatform(void) { return GLFW_PLATFORM_COCOA; }
GLFW_API int glfwPlatformSupported(int platform) { return platform == GLFW_PLATFORM_COCOA; }

// ---------------------------------------------------------------- monitors ---
// Developer option: pretend the screen has another aspect ratio (ZOMIOS_ASPECT = width / height, e.g. 1.3333 for an iPad Pro 13"), so the game's
// UI can be checked for that shape on any device. Zero when off.
static float sim_aspect(void) {
    const char *e = getenv("ZOMIOS_ASPECT"); float a = e ? (float)atof(e) : 0;
    return (a >= 1.0f && a <= 3.0f) ? a : 0;
}
static GLFWvidmode g_vidmode;
static void fill_vidmode(void) {
    __block CGSize sz = CGSizeMake(956, 440);
    run_on_main(^{
        CGRect bd = UIScreen.mainScreen.bounds;
        sz = CGSizeMake(MAX(bd.size.width, bd.size.height), MIN(bd.size.width, bd.size.height));
    });
    const char *hs = getenv("ZOMIOS_HEIGHT"); float targetH = hs ? (float)atof(hs) : 720.0f;
    if (targetH < 360 || targetH > 2160) targetH = 720;
    float f = targetH / (float)sz.height;
    float sa = sim_aspect(); int vw = (int)lroundf(sa > 0 ? targetH * sa : sz.width * f);
    g_vidmode = (GLFWvidmode){vw, (int)lroundf(targetH), 8, 8, 8, 60};   // same logical size as the window
}
GLFW_API GLFWmonitor **glfwGetMonitors(int *count) { static GLFWmonitor *m[1] = {(GLFWmonitor *)0x1}; if (count) *count = 1; return m; }
GLFW_API GLFWmonitor *glfwGetPrimaryMonitor(void) { return (GLFWmonitor *)0x1; }
GLFW_API void glfwGetMonitorPos(GLFWmonitor *m, int *x, int *y) { if (x) *x = 0; if (y) *y = 0; }
GLFW_API void glfwGetMonitorWorkarea(GLFWmonitor *m, int *x, int *y, int *w, int *h) {
    fill_vidmode(); if (x) *x = 0; if (y) *y = 0; if (w) *w = g_vidmode.width; if (h) *h = g_vidmode.height;
}
GLFW_API void glfwGetMonitorPhysicalSize(GLFWmonitor *m, int *w, int *h) { if (w) *w = 140; if (h) *h = 65; }
GLFW_API void glfwGetMonitorContentScale(GLFWmonitor *m, float *x, float *y) { if (x) *x = 1.0f; if (y) *y = 1.0f; }
GLFW_API const char *glfwGetMonitorName(GLFWmonitor *m) { return "iOS Display"; }
GLFW_API void glfwSetMonitorUserPointer(GLFWmonitor *m, void *p) {}
GLFW_API void *glfwGetMonitorUserPointer(GLFWmonitor *m) { return NULL; }
GLFW_API void *glfwSetMonitorCallback(void *cb) { return NULL; }
GLFW_API const GLFWvidmode *glfwGetVideoModes(GLFWmonitor *m, int *count) { fill_vidmode(); if (count) *count = 1; return &g_vidmode; }
GLFW_API const GLFWvidmode *glfwGetVideoMode(GLFWmonitor *m) { fill_vidmode(); return &g_vidmode; }
GLFW_API void glfwSetGamma(GLFWmonitor *m, float g) {}
GLFW_API const GLFWgammaramp *glfwGetGammaRamp(GLFWmonitor *m) { return NULL; }
GLFW_API void glfwSetGammaRamp(GLFWmonitor *m, const GLFWgammaramp *r) {}

// ---------------------------------------------------------------- windows ---
GLFW_API void glfwDefaultWindowHints(void) { g_hintCount = 0; }
GLFW_API void glfwWindowHint(int hint, int value) {
    for (int i = 0; i < g_hintCount; i++) if (g_hints[i][0] == hint) { g_hints[i][1] = value; return; }
    if (g_hintCount < 64) { g_hints[g_hintCount][0] = hint; g_hints[g_hintCount][1] = value; g_hintCount++; }
}
GLFW_API void glfwWindowHintString(int hint, const char *value) {}

static int hint_value(int hint, int def) {
    for (int i = 0; i < g_hintCount; i++) if (g_hints[i][0] == hint) return g_hints[i][1];
    return def;
}

GLFW_API GLFWwindow *glfwCreateWindow(int width, int height, const char *title, GLFWmonitor *monitor, GLFWwindow *share) {
    if (!g_initialized) { set_error(0x10001, "GLFW not initialized"); return NULL; }
    if (g_window) { set_error(0x10008, "only one window is supported on iOS"); return NULL; }
    if (!load_egl()) { set_error(0x10008, "MetalANGLE unavailable"); return NULL; }

    GLFWwindow *w = calloc(1, sizeof *w);
    w->title = strdup(title ? title : "");
    w->scale = render_scale();
    w->inputMode[0] = 0x34001;

    __block int ok = 1;
    run_on_main(^{
        UIWindow *uw = find_key_window();
        if (!uw) { ok = 0; return; }
        CGRect b = uw.bounds;
        GLFWiOSView *v = [[GLFWiOSView alloc] initWithFrame:b];
        v.win = w; v.backgroundColor = UIColor.blackColor;
        v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        CAMetalLayer *ml = (CAMetalLayer *)v.layer;
        // The game runs at a logical resolution (default height 720) instead of the raw point size: its UI is laid out for
        // roughly 720p or more, and a smaller screen pushes dialogs off-screen. The layer is scaled to the display by the compositor.
        const char *hs = getenv("ZOMIOS_HEIGHT"); float targetH = hs ? (float)atof(hs) : 720.0f;
        if (targetH < 360 || targetH > 2160) targetH = 720;
        g_ptrScale = targetH / (float)b.size.height;
        int lw = (int)lroundf(b.size.width * g_ptrScale), lh = (int)lroundf(targetH);
        float sa = sim_aspect();
        if (sa > 0) {
            // Simulated aspect: the view gets the logical size as its bounds (so touches, controls and the drawable are all in game pixels,
            // scale 1) and is then stretched over the screen with a transform.
            lw = (int)lroundf(targetH * sa); g_ptrScale = 1.0f;
            v.autoresizingMask = UIViewAutoresizingNone;
            v.bounds = CGRectMake(0, 0, lw, lh); v.center = CGPointMake(b.size.width / 2, b.size.height / 2);
            v.transform = CGAffineTransformMakeScale(b.size.width / lw, b.size.height / lh);
            glfwi_log("simulated aspect %.3f: logical %dx%d stretched over %.0fx%.0f pt", sa, lw, lh, b.size.width, b.size.height);
        }
        w->scale = 1.0f;
        // MetalANGLE sizes the drawable as bounds * contentsScale, so make the scale equal the logical/point ratio; otherwise the
        // drawable is the full native size and the game's logical-size image lands in its bottom-left corner.
        v.contentScaleFactor = g_ptrScale;
        ml.contentsScale = g_ptrScale;
        ml.drawableSize = CGSizeMake(lw, lh);
        ml.pixelFormat = MTLPixelFormatBGRA8Unorm;
        if (g_zink) { ml.device = MTLCreateSystemDefaultDevice(); ml.framebufferOnly = NO; }
        frame_rate_hint_start();
        ml.opaque = YES;
        UIView *root = uw.rootViewController.view ?: uw;
        [root addSubview:v];
        [v installControls]; if (GCMouse.mice.count > 0) [v setMouseConnected:YES];
        [v becomeFirstResponder];
        w->view = (void *)CFBridgingRetain(v);
        w->layer = (__bridge void *)ml;
        w->width = lw; w->height = lh;
        w->fbWidth = lw; w->fbHeight = lh;
        UIApplication.sharedApplication.idleTimerDisabled = YES;
    });
    if (!ok) { set_error(0x10008, "no UIWindow available"); free(w); return NULL; }

    if (!g_dpy && g_zink) {
        g_dpy = egl.GetDisplay(NULL);
        EGLint maj, min;
        if (!egl.Initialize(g_dpy, &maj, &min)) { set_error(0x10008, "eglInitialize failed (Zink)"); return NULL; }
        egl.BindAPI(0x30A2 /* EGL_OPENGL_API */);
        EGLint cfgAttr[] = {0x3033, 1 /* PBUFFER */, 0x3040, 8 /* OPENGL_BIT */, 0x3024, 8, 0x3023, 8, 0x3022, 8, 0x3021, 8, 0x3025, 24, 0x3026, 8, 0x3038};
        EGLint n = 0;
        if (!egl.ChooseConfig(g_dpy, cfgAttr, &g_cfg, 1, &n) || n < 1) {
            glfwi_log("Zink: no pbuffer config with depth 24 / stencil 8, retrying without");
            EGLint a2[] = {0x3033, 1, 0x3040, 8, 0x3038};
            if (!egl.ChooseConfig(g_dpy, a2, &g_cfg, 1, &n) || n < 1) { set_error(0x10008, "eglChooseConfig failed (Zink)"); return NULL; }
        }
        EGLint ctxAttr[] = {0x3098, 4, 0x30FB, 5, 0x30FD, 2 /* COMPATIBILITY */, 0x3038};
        g_ctx = egl.CreateContext(g_dpy, g_cfg, EGL_NO_CONTEXT, ctxAttr);
        if (!g_ctx) { glfwi_log("Zink: 4.5 compatibility context refused (0x%x), trying a default context", egl.GetError()); EGLint c2[] = {0x3038}; g_ctx = egl.CreateContext(g_dpy, g_cfg, EGL_NO_CONTEXT, c2); }
        if (!g_ctx) { set_error(0x10008, "eglCreateContext failed (Zink)"); return NULL; }
    }
    if (!g_dpy) {
        g_dpy = egl.GetDisplay(NULL);
        EGLint maj, min;
        if (!egl.Initialize(g_dpy, &maj, &min)) { set_error(0x10008, "eglInitialize failed"); return NULL; }
        egl.BindAPI(EGL_OPENGL_ES_API);
        EGLint cfgAttr[] = {EGL_RENDERABLE_TYPE, EGL_OPENGL_ES3_BIT, EGL_SURFACE_TYPE, EGL_WINDOW_BIT,
                            EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
                            EGL_DEPTH_SIZE, 24, EGL_STENCIL_SIZE, 8, EGL_NONE};
        EGLint n = 0;
        if (!egl.ChooseConfig(g_dpy, cfgAttr, &g_cfg, 1, &n) || n < 1) {
            cfgAttr[1] = EGL_OPENGL_ES2_BIT; cfgAttr[13] = 16;
            if (!egl.ChooseConfig(g_dpy, cfgAttr, &g_cfg, 1, &n) || n < 1) { set_error(0x10008, "eglChooseConfig failed"); return NULL; }
        }
        EGLint ctxAttr[] = {EGL_CONTEXT_CLIENT_VERSION, 3, EGL_NONE};
        g_ctx = egl.CreateContext(g_dpy, g_cfg, EGL_NO_CONTEXT, ctxAttr);
        if (!g_ctx) { ctxAttr[1] = 2; g_ctx = egl.CreateContext(g_dpy, g_cfg, EGL_NO_CONTEXT, ctxAttr); }
        if (!g_ctx) { set_error(0x10008, "eglCreateContext failed"); return NULL; }
    }
    if (g_zink) {
        EGLint pa[] = {0x3057, w->fbWidth, 0x3056, w->fbHeight, 0x3038};
        w->surface = egl.CreatePbufferSurface(g_dpy, g_cfg, pa);
        if (!w->surface) { glfwi_log("eglCreatePbufferSurface failed: 0x%x", egl.GetError()); set_error(0x10008, "eglCreatePbufferSurface failed"); return NULL; }
        g_window = w; glfwi_log("window created (Zink pbuffer %dx%d)", w->fbWidth, w->fbHeight); return w;
    }
    w->surface = egl.CreateWindowSurface(g_dpy, g_cfg, w->layer, NULL);
    if (!w->surface) { glfwi_log("eglCreateWindowSurface failed: 0x%x", egl.GetError()); set_error(0x10008, "eglCreateWindowSurface failed"); return NULL; }

    g_window = w;
    glfwi_log("window created: logical %dx%d (pointer scale %.3f)", w->width, w->height, g_ptrScale);
    return w;
}
GLFW_API void glfwDestroyWindow(GLFWwindow *w) { if (w == g_window) g_window = NULL; if (w == g_current) g_current = NULL; }
GLFW_API int glfwWindowShouldClose(GLFWwindow *w) { return w ? w->shouldClose : 1; }
GLFW_API void glfwSetWindowShouldClose(GLFWwindow *w, int v) { if (w) w->shouldClose = v; }
GLFW_API const char *glfwGetWindowTitle(GLFWwindow *w) { return w ? w->title : ""; }
GLFW_API void glfwSetWindowTitle(GLFWwindow *w, const char *t) { if (w) { free(w->title); w->title = strdup(t ? t : ""); } }
GLFW_API void glfwSetWindowIcon(GLFWwindow *w, int count, const GLFWimage *images) {}
GLFW_API void glfwGetWindowPos(GLFWwindow *w, int *x, int *y) { if (x) *x = 0; if (y) *y = 0; }
GLFW_API void glfwSetWindowPos(GLFWwindow *w, int x, int y) {}
GLFW_API void glfwGetWindowSize(GLFWwindow *w, int *x, int *y) { if (x) *x = w->width; if (y) *y = w->height; }
GLFW_API void glfwSetWindowSizeLimits(GLFWwindow *w, int a, int b, int c, int d) {}
GLFW_API void glfwSetWindowAspectRatio(GLFWwindow *w, int n, int d) {}
GLFW_API void glfwSetWindowSize(GLFWwindow *w, int x, int y) {}
GLFW_API void glfwGetFramebufferSize(GLFWwindow *w, int *x, int *y) { if (x) *x = w->fbWidth; if (y) *y = w->fbHeight; }
GLFW_API void glfwGetWindowFrameSize(GLFWwindow *w, int *l, int *t, int *r, int *b) { if (l) *l = 0; if (t) *t = 0; if (r) *r = 0; if (b) *b = 0; }
GLFW_API void glfwGetWindowContentScale(GLFWwindow *w, float *x, float *y) { if (x) *x = w->scale; if (y) *y = w->scale; }
GLFW_API float glfwGetWindowOpacity(GLFWwindow *w) { return 1.0f; }
GLFW_API void glfwSetWindowOpacity(GLFWwindow *w, float o) {}
GLFW_API void glfwIconifyWindow(GLFWwindow *w) {}
GLFW_API void glfwRestoreWindow(GLFWwindow *w) {}
GLFW_API void glfwMaximizeWindow(GLFWwindow *w) {}
GLFW_API void glfwShowWindow(GLFWwindow *w) {}
GLFW_API void glfwHideWindow(GLFWwindow *w) {}
GLFW_API void glfwFocusWindow(GLFWwindow *w) {}
GLFW_API void glfwRequestWindowAttention(GLFWwindow *w) {}
GLFW_API GLFWmonitor *glfwGetWindowMonitor(GLFWwindow *w) { return (GLFWmonitor *)0x1; }
GLFW_API void glfwSetWindowMonitor(GLFWwindow *w, GLFWmonitor *m, int x, int y, int ww, int h, int r) {}
GLFW_API int glfwGetWindowAttrib(GLFWwindow *w, int attrib) {
    switch (attrib) {
        case GLFW_FOCUSED: case GLFW_VISIBLE: case GLFW_HOVERED: case GLFW_FOCUS_ON_SHOW: return 1;
        case GLFW_ICONIFIED: case GLFW_RESIZABLE: case GLFW_DECORATED: case GLFW_FLOATING: case GLFW_MAXIMIZED:
        case GLFW_OPENGL_FORWARD_COMPAT: return 0;
        case GLFW_AUTO_ICONIFY: return 1;
        case GLFW_CLIENT_API: return GLFW_OPENGL_API;
        case GLFW_CONTEXT_VERSION_MAJOR: return hint_value(attrib, 2);
        case GLFW_CONTEXT_VERSION_MINOR: return hint_value(attrib, 1);
        case GLFW_CONTEXT_REVISION: return 0;
        case GLFW_OPENGL_PROFILE: return GLFW_OPENGL_ANY_PROFILE;
    }
    return 0;
}
GLFW_API void glfwSetWindowAttrib(GLFWwindow *w, int a, int v) {}
GLFW_API void glfwSetWindowUserPointer(GLFWwindow *w, void *p) { if (w) w->userPtr = p; }
GLFW_API void *glfwGetWindowUserPointer(GLFWwindow *w) { return w ? w->userPtr : NULL; }

#define SETCB(name, type, field) GLFW_API type name(GLFWwindow *w, type cb) { if (!w) return NULL; type o = w->field; w->field = cb; return o; }
SETCB(glfwSetWindowPosCallback, posfun, posCb)
SETCB(glfwSetWindowSizeCallback, sizefun, sizeCb)
SETCB(glfwSetWindowCloseCallback, closefun, closeCb)
SETCB(glfwSetWindowFocusCallback, focusfun, focusCb)
SETCB(glfwSetFramebufferSizeCallback, sizefun, fbCb)
SETCB(glfwSetKeyCallback, keyfun, keyCb)
SETCB(glfwSetCharCallback, charfun, charCb)
SETCB(glfwSetMouseButtonCallback, mbfun, mbCb)
SETCB(glfwSetCursorPosCallback, cursorposfun, cursorCb)
SETCB(glfwSetScrollCallback, scrollfun, scrollCb)
#define NOPCB(name) GLFW_API void *name(GLFWwindow *w, void *cb) { return NULL; }
NOPCB(glfwSetWindowIconifyCallback) NOPCB(glfwSetWindowMaximizeCallback) NOPCB(glfwSetWindowRefreshCallback)
NOPCB(glfwSetWindowContentScaleCallback) NOPCB(glfwSetCharModsCallback) NOPCB(glfwSetDropCallback)
NOPCB(glfwSetCursorEnterCallback) NOPCB(glfwSetPreeditCallback) NOPCB(glfwSetIMEStatusCallback)
NOPCB(glfwSetPreeditCandidateCallback)

// ---------------------------------------------------------------- events ---
GLFW_API void glfwPollEvents(void) {
    for (;;) {
        Ev e; int have = 0;
        pthread_mutex_lock(&g_evMutex);
        if (g_evHead != g_evTail) { e = g_ev[g_evHead]; g_evHead = (g_evHead + 1) % 4096; have = 1; }
        pthread_mutex_unlock(&g_evMutex);
        if (!have) break;
        if (e.type == EV_JOY) { if (g_joyCb) g_joyCb(e.a, e.b); continue; }
        GLFWwindow *w = g_window; if (!w) continue;
        switch (e.type) {
            case EV_KEY:
                if (e.a >= 0 && e.a < 512) w->keys[e.a] = e.c != GLFW_RELEASE;
                if (w->keyCb) w->keyCb(w, e.a, e.b, e.c, e.d); break;
            case EV_CHAR: if (w->charCb) w->charCb(w, (unsigned)e.a); break;
            case EV_MOUSEBTN:
                if (e.a >= 0 && e.a < 8) w->mouse[e.a] = e.b == GLFW_PRESS;
                if (w->mbCb) w->mbCb(w, e.a, e.b, e.c); break;
            case EV_CURSOR:
                w->cursorX = e.x; w->cursorY = e.y;
                if (w->cursorCb) w->cursorCb(w, e.x, e.y); break;
            case EV_SCROLL: if (w->scrollCb) w->scrollCb(w, e.x, e.y); break;
            default: break;
        }
    }
}
GLFW_API void glfwWaitEvents(void) { usleep(2000); glfwPollEvents(); }
GLFW_API void glfwWaitEventsTimeout(double t) { usleep((useconds_t)(MIN(t, 0.01) * 1e6)); glfwPollEvents(); }
GLFW_API void glfwPostEmptyEvent(void) {}

// ---------------------------------------------------------------- input ---
GLFW_API int glfwGetInputMode(GLFWwindow *w, int mode) { return (w && mode >= 0x33001 && mode <= 0x33008) ? w->inputMode[mode - 0x33001] : 0; }
GLFW_API void glfwSetInputMode(GLFWwindow *w, int mode, int value) { if (w && mode >= 0x33001 && mode <= 0x33008) w->inputMode[mode - 0x33001] = value; }
GLFW_API int glfwRawMouseMotionSupported(void) { return 0; }
GLFW_API const char *glfwGetKeyName(int key, int scancode) { return NULL; }
GLFW_API int glfwGetKeyScancode(int key) { return key; }
GLFW_API int glfwGetKey(GLFWwindow *w, int key) { return (w && key >= 0 && key < 512) ? w->keys[key] : 0; }
GLFW_API int glfwGetMouseButton(GLFWwindow *w, int b) { return (w && b >= 0 && b < 8) ? w->mouse[b] : 0; }
GLFW_API void glfwGetCursorPos(GLFWwindow *w, double *x, double *y) { if (x) *x = w ? w->cursorX : 0; if (y) *y = w ? w->cursorY : 0; }
GLFW_API void glfwSetCursorPos(GLFWwindow *w, double x, double y) { if (w) { w->cursorX = x; w->cursorY = y; } }
GLFW_API GLFWcursor *glfwCreateCursor(const GLFWimage *i, int x, int y) { return (GLFWcursor *)0x1; }
GLFW_API GLFWcursor *glfwCreateStandardCursor(int shape) { return (GLFWcursor *)0x1; }
GLFW_API void glfwDestroyCursor(GLFWcursor *c) {}
GLFW_API void glfwSetCursor(GLFWwindow *w, GLFWcursor *c) {}
GLFW_API void glfwSetClipboardString(GLFWwindow *w, const char *s) {
    NSString *str = s ? [NSString stringWithUTF8String:s] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{ UIPasteboard.generalPasteboard.string = str; });
}
GLFW_API const char *glfwGetClipboardString(GLFWwindow *w) {
    static char *buf; __block NSString *s = nil;
    run_on_main(^{ s = UIPasteboard.generalPasteboard.string; });
    free(buf); buf = strdup(s ? s.UTF8String : ""); return buf;
}
GLFW_API void glfwGetPreeditCursorRectangle(GLFWwindow *w, int *x, int *y, int *ww, int *h) { if (x) *x = 0; if (y) *y = 0; if (ww) *ww = 0; if (h) *h = 0; }
GLFW_API void glfwSetPreeditCursorRectangle(GLFWwindow *w, int x, int y, int ww, int h) {}
GLFW_API void glfwResetPreeditText(GLFWwindow *w) {}
GLFW_API unsigned int glfwGetPreeditCandidate(GLFWwindow *w, int i, int *a, int *b) { return 0; }

// ---------------------------------------------------------------- physical mouse (GameController framework) ---
// GCMouse reports relative motion, buttons and scroll. The system pointer is captured by the host view controller, so the view's
// own cursor (the same one touch "pad" mode draws) follows the deltas and the buttons become GLFW mouse buttons 0/1/2/3+.
static GLFWiOSView *mouse_view(void) { GLFWwindow *w = g_window; return w ? (__bridge GLFWiOSView *)w->view : nil; }
static BOOL kbm_connected(void) { return [GCKeyboard coalescedKeyboard] != nil && GCMouse.mice.count > 0; }
static void kbm_refresh(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ GLFWiOSView *v = mouse_view(); [v updateControlVisibility]; glfwi_log("keyboard+mouse %s: on-screen controls %s", kbm_connected() ? "connected" : "not both connected", kbm_connected() ? "hidden" : "shown (unless a controller is)"); });
}
static float g_mouseSens = 1.0f;
static void mouse_connected(GCMouse *m) {
    GCMouseInput *in = m.mouseInput; if (!in) return;
    glfwi_log("mouse connected: \"%s\"", (m.vendorName ?: @"(unnamed)").UTF8String);
    in.mouseMovedHandler = ^(GCMouseInput *i, float dx, float dy) {
        float sx = dx * g_mouseSens, sy = -dy * g_mouseSens;       // GameController reports +y as up
        dispatch_async(dispatch_get_main_queue(), ^{ [mouse_view() mouseDelta:CGPointMake(sx, sy)]; });
    };
    void (^bind)(GCControllerButtonInput *, int) = ^(GCControllerButtonInput *b, int code) {
        if (!b) return;
        b.pressedChangedHandler = ^(GCControllerButtonInput *bb, float v, BOOL pressed) { push_mouse(code, pressed ? GLFW_PRESS : GLFW_RELEASE); };
    };
    bind(in.leftButton, 0); bind(in.rightButton, 1); bind(in.middleButton, 2);
    NSArray<GCControllerButtonInput *> *aux = in.auxiliaryButtons;
    for (NSUInteger i = 0; i < aux.count && i < 5; i++) bind(aux[i], 3 + (int)i);
    in.scroll.valueChangedHandler = ^(GCControllerDirectionPad *pad, float x, float y) {
        if (y == 0 && x == 0) return;
        Ev e = {.type = EV_SCROLL, .x = x, .y = y}; push_event(e);
    };
    dispatch_async(dispatch_get_main_queue(), ^{ [mouse_view() setMouseConnected:YES]; });
}
static void mouse_disconnected(GCMouse *m) {
    glfwi_log("mouse disconnected");
    dispatch_async(dispatch_get_main_queue(), ^{ if (GCMouse.mice.count == 0) [mouse_view() setMouseConnected:NO]; });
}
static void mouse_init(void) {
    static int done; if (done) return; done = 1;
    const char *e = getenv("ZOMIOS_MOUSE_SENS"); if (e && atof(e) > 0) g_mouseSens = (float)atof(e);
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter addObserverForName:GCMouseDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { mouse_connected(n.object); kbm_refresh(); }];
        [NSNotificationCenter.defaultCenter addObserverForName:GCMouseDidDisconnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { mouse_disconnected(n.object); kbm_refresh(); }];
        [NSNotificationCenter.defaultCenter addObserverForName:GCKeyboardDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { kbm_refresh(); }];
        [NSNotificationCenter.defaultCenter addObserverForName:GCKeyboardDidDisconnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { kbm_refresh(); }];
        for (GCMouse *m in GCMouse.mice) mouse_connected(m);
    });
}

// ---- DualSense / DualShock 4 touchpad as a mouse: finger slide moves the cursor, tap or press = left click, press with two fingers = right click.
// The pad reports absolute -1..1 positions and (0,0) when no finger is down, so motion is the difference between consecutive samples.
static float g_padSens = 500.0f;                  // view points per full pad width unit
static int g_padDown, g_padClicked; static float g_padLastX, g_padLastY, g_padStartX, g_padStartY, g_padTravel; static CFTimeInterval g_padStartT; static int g_padSecond;
static void touchpad_click(int button, double hold) {
    push_mouse(button, GLFW_PRESS);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(hold * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ push_mouse(button, GLFW_RELEASE); });
}
static void touchpad_bind(GCController *c) {
    GCControllerDirectionPad *prim = nil, *sec = nil; GCControllerButtonInput *btn = nil;
    GCExtendedGamepad *g = c.extendedGamepad;
    if ([g isKindOfClass:GCDualSenseGamepad.class]) { GCDualSenseGamepad *d = (GCDualSenseGamepad *)g; prim = d.touchpadPrimary; sec = d.touchpadSecondary; btn = d.touchpadButton; }
    else if ([g isKindOfClass:GCDualShockGamepad.class]) { GCDualShockGamepad *d = (GCDualShockGamepad *)g; prim = d.touchpadPrimary; sec = d.touchpadSecondary; btn = d.touchpadButton; }
    if (!prim) return;
    const char *e = getenv("ZOMIOS_TOUCHPAD_SENS"); if (e && atof(e) > 0) g_padSens = (float)atof(e);
    glfwi_log("touchpad mouse enabled for \"%s\"", (c.vendorName ?: @"(unnamed)").UTF8String);
    prim.valueChangedHandler = ^(GCControllerDirectionPad *pad, float x, float y) {
        BOOL touching = x != 0 || y != 0;
        if (!touching) {
            if (g_padDown) {
                g_padDown = 0;
                if (!g_padClicked && CACurrentMediaTime() - g_padStartT < 0.25 && g_padTravel < 0.08) touchpad_click(0, 0.06);    // tap
            }
            return;
        }
        if (!g_padDown) { g_padDown = 1; g_padClicked = 0; g_padLastX = g_padStartX = x; g_padLastY = g_padStartY = y; g_padStartT = CACurrentMediaTime(); g_padTravel = 0; dispatch_async(dispatch_get_main_queue(), ^{ [mouse_view() setMouseConnected:YES]; }); return; }
        float dx = (x - g_padLastX) * g_padSens, dy = -(y - g_padLastY) * g_padSens;
        g_padTravel += fabsf(x - g_padLastX) + fabsf(y - g_padLastY); g_padLastX = x; g_padLastY = y;
        dispatch_async(dispatch_get_main_queue(), ^{ [mouse_view() mouseDelta:CGPointMake(dx, dy)]; });
    };
    if (sec) sec.valueChangedHandler = ^(GCControllerDirectionPad *pad, float x, float y) { g_padSecond = x != 0 || y != 0; };
    if (btn) btn.pressedChangedHandler = ^(GCControllerButtonInput *b, float v, BOOL pressed) { if (pressed) g_padClicked = 1; push_mouse(g_padSecond ? 1 : 0, pressed ? GLFW_PRESS : GLFW_RELEASE); };
}

// ---------------------------------------------------------------- joysticks / gamepads (GameController framework) ---
// Any extended gamepad (Xbox, PlayStation, MFi...) is exposed both as a standard GLFW gamepad and as a raw joystick with
// 6 axes (LX, LY, RX, RY, LT, RT), 15 buttons and one hat (the d-pad), using GLFW's standard gamepad ordering.
#define GLFW_JOYSTICK_LAST 15
static NSMutableArray *g_pads;                 // slot -> GCController or NSNull
static pthread_mutex_t g_padMutex = PTHREAD_MUTEX_INITIALIZER;
static int g_padsReady;

static id const kVirtualPad = @"zom.virtualpad";          // sentinel in g_pads for the on-screen gamepad (a literal, so one object)
#define IS_VPAD(c) ((id)(c) == kVirtualPad)
static int pad_slot_of(GCController *c) { for (NSUInteger i = 0; i < g_pads.count; i++) if (g_pads[i] == c) return (int)i; return -1; }
static BOOL pad_any_connected(void) {
    BOOL any = NO;
    pthread_mutex_lock(&g_padMutex);
    for (NSUInteger i = 0; i < g_pads.count; i++) if (g_pads[i] != (id)NSNull.null && !IS_VPAD(g_pads[i])) { any = YES; break; }      // real controllers only
    pthread_mutex_unlock(&g_padMutex);
    return any;
}
// The on-screen gamepad shows up as a joystick while the setting is on and no real controller is connected, and goes away when one is plugged in.
static void vpad_set_present(BOOL want) {
    int slot = -1; BOOL changed = NO;
    pthread_mutex_lock(&g_padMutex);
    if (!g_pads) { pthread_mutex_unlock(&g_padMutex); return; }
    for (NSUInteger i = 0; i < g_pads.count; i++) if (IS_VPAD(g_pads[i])) slot = (int)i;
    if (want && slot < 0) { for (NSUInteger i = 0; i <= GLFW_JOYSTICK_LAST; i++) if (g_pads[i] == (id)NSNull.null) { g_pads[i] = kVirtualPad; slot = (int)i; changed = YES; break; } }
    else if (!want && slot >= 0) { g_pads[slot] = NSNull.null; changed = YES; }
    pthread_mutex_unlock(&g_padMutex);
    if (!changed) return;
    glfwi_log("virtual gamepad %s: slot %d", want ? "connected" : "disconnected", slot);
    Ev e = {.type = EV_JOY, .a = slot, .b = want ? 0x00040001 : 0x00040002}; push_event(e);
}
static void vpad_refresh(void) { vpad_set_present([NSUserDefaults.standardUserDefaults boolForKey:@"zom.virtualPad"] && !pad_any_connected()); }
static void pad_connected(GCController *c) {
    vpad_set_present(NO);
    pthread_mutex_lock(&g_padMutex);
    int slot = pad_slot_of(c);
    if (slot < 0) { for (NSUInteger i = 0; i <= GLFW_JOYSTICK_LAST; i++) if (g_pads[i] == (id)NSNull.null) { g_pads[i] = c; slot = (int)i; break; } }
    pthread_mutex_unlock(&g_padMutex);
    if (slot < 0) return;
    touchpad_bind(c);
    dispatch_async(dispatch_get_main_queue(), ^{ [mouse_view() setPadConnected:pad_any_connected()]; });
    glfwi_log("controller connected: slot %d \"%s\" extendedGamepad=%d", slot, (c.vendorName ?: @"(unnamed)").UTF8String, c.extendedGamepad != nil);
    Ev e = {.type = EV_JOY, .a = slot, .b = 0x00040001 /* GLFW_CONNECTED */}; push_event(e);
}
static void pad_disconnected(GCController *c) {
    pthread_mutex_lock(&g_padMutex);
    int slot = pad_slot_of(c); if (slot >= 0) g_pads[slot] = NSNull.null;
    pthread_mutex_unlock(&g_padMutex);
    if (slot < 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{ [mouse_view() setPadConnected:pad_any_connected()]; });
    glfwi_log("controller disconnected: slot %d", slot);
    Ev e = {.type = EV_JOY, .a = slot, .b = 0x00040002 /* GLFW_DISCONNECTED */}; push_event(e);
    vpad_refresh();
}
static void pads_init(void) {
    if (g_padsReady) return; g_padsReady = 1;
    g_pads = [NSMutableArray array]; for (int i = 0; i <= GLFW_JOYSTICK_LAST; i++) [g_pads addObject:NSNull.null];
    for (GCController *c in GCController.controllers) pad_connected(c);
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidConnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { pad_connected(n.object); }];
        [NSNotificationCenter.defaultCenter addObserverForName:GCControllerDidDisconnectNotification object:nil queue:nil usingBlock:^(NSNotification *n) { pad_disconnected(n.object); }];
        for (GCController *c in GCController.controllers) pad_connected(c);        // picks up anything that appeared meanwhile
    });
    vpad_refresh();
}
static GCController *pad_for(int jid) {
    if (jid < 0 || jid > GLFW_JOYSTICK_LAST || !g_pads) return nil;
    pthread_mutex_lock(&g_padMutex); id c = g_pads[jid]; pthread_mutex_unlock(&g_padMutex);
    return c == (id)NSNull.null ? nil : c;
}
static void pad_read(GCController *c, unsigned char buttons[15], float axes[6]) {
    memset(buttons, 0, 15); for (int i = 0; i < 6; i++) axes[i] = 0;
    axes[4] = axes[5] = -1.0f;                                                    // triggers rest at -1 in GLFW
    if (IS_VPAD(c)) { memcpy(buttons, g_vpadBtn, 15); memcpy(axes, g_vpadAx, sizeof g_vpadAx); return; }
    GCExtendedGamepad *g = c.extendedGamepad; if (!g) return;
    buttons[0] = g.buttonA.pressed; buttons[1] = g.buttonB.pressed; buttons[2] = g.buttonX.pressed; buttons[3] = g.buttonY.pressed;
    buttons[4] = g.leftShoulder.pressed; buttons[5] = g.rightShoulder.pressed;
    buttons[6] = g.buttonOptions ? g.buttonOptions.pressed : 0;                   // BACK
    buttons[7] = g.buttonMenu.pressed;                                            // START
    buttons[8] = g.buttonHome ? g.buttonHome.pressed : 0;                         // GUIDE
    buttons[9] = g.leftThumbstickButton ? g.leftThumbstickButton.pressed : 0; buttons[10] = g.rightThumbstickButton ? g.rightThumbstickButton.pressed : 0;
    buttons[11] = g.dpad.up.pressed; buttons[12] = g.dpad.right.pressed; buttons[13] = g.dpad.down.pressed; buttons[14] = g.dpad.left.pressed;
    axes[0] = g.leftThumbstick.xAxis.value; axes[1] = -g.leftThumbstick.yAxis.value;   // GLFW: +Y is down
    axes[2] = g.rightThumbstick.xAxis.value; axes[3] = -g.rightThumbstick.yAxis.value;
    axes[4] = g.leftTrigger.value * 2.0f - 1.0f; axes[5] = g.rightTrigger.value * 2.0f - 1.0f;
}
static unsigned char g_padButtons[GLFW_JOYSTICK_LAST + 1][15]; static float g_padAxes[GLFW_JOYSTICK_LAST + 1][6]; static unsigned char g_padHat[GLFW_JOYSTICK_LAST + 1][1];
static char g_padGuid[GLFW_JOYSTICK_LAST + 1][33]; static char g_padName[GLFW_JOYSTICK_LAST + 1][128];

GLFW_API int glfwJoystickPresent(int j) { return pad_for(j) != nil; }
GLFW_API const float *glfwGetJoystickAxes(int j, int *c) {
    GCController *p = pad_for(j); if (!p) { if (c) *c = 0; return NULL; }
    unsigned char b[15]; pad_read(p, b, g_padAxes[j]); if (c) *c = 6; return g_padAxes[j];
}
GLFW_API const unsigned char *glfwGetJoystickButtons(int j, int *c) {
    GCController *p = pad_for(j); if (!p) { if (c) *c = 0; return NULL; }
    float a[6]; pad_read(p, g_padButtons[j], a); if (c) *c = 15; return g_padButtons[j];
}
GLFW_API const unsigned char *glfwGetJoystickHats(int j, int *c) {
    GCController *p = pad_for(j); if (!p) { if (c) *c = 0; return NULL; }
    unsigned char b[15]; float a[6]; pad_read(p, b, a);
    g_padHat[j][0] = (b[11] ? 1 : 0) | (b[12] ? 2 : 0) | (b[13] ? 4 : 0) | (b[14] ? 8 : 0);   // UP RIGHT DOWN LEFT
    if (c) *c = 1; return g_padHat[j];
}
GLFW_API const char *glfwGetJoystickName(int j) {
    GCController *p = pad_for(j); if (!p) return NULL;
    strlcpy(g_padName[j], (IS_VPAD(p) ? @"Virtual Gamepad" : (p.vendorName ?: @"Game Controller")).UTF8String, sizeof g_padName[j]); return g_padName[j];
}
GLFW_API const char *glfwGetJoystickGUID(int j) {
    GCController *p = pad_for(j); if (!p) return NULL;
    NSUInteger h = [(IS_VPAD(p) ? @"Virtual Gamepad" : (p.vendorName ?: @"Game Controller")) hash];
    snprintf(g_padGuid[j], sizeof g_padGuid[j], "030000%02x%08lx0000%04x0000000000", 0x5e, (unsigned long)h & 0xffffffffUL, (unsigned)(j & 0xffff));
    g_padGuid[j][32] = 0; return g_padGuid[j];
}
GLFW_API void glfwSetJoystickUserPointer(int j, void *p) {}
GLFW_API void *glfwGetJoystickUserPointer(int j) { return NULL; }
GLFW_API int glfwJoystickIsGamepad(int j) { GCController *p = pad_for(j); return p && (IS_VPAD(p) || p.extendedGamepad != nil); }
GLFW_API int glfwUpdateGamepadMappings(const char *s) { return 1; }
GLFW_API const char *glfwGetGamepadName(int j) { return glfwJoystickIsGamepad(j) ? glfwGetJoystickName(j) : NULL; }
GLFW_API int glfwGetGamepadState(int j, GLFWgamepadstate *st) {
    GCController *p = pad_for(j); if (!p || (!IS_VPAD(p) && !p.extendedGamepad)) return 0;
    pad_read(p, st->buttons, st->axes);
    if (input_log_enabled()) { static int n; static unsigned char last[15]; if (memcmp(last, st->buttons, 15) != 0 && n++ < 40) { memcpy(last, st->buttons, 15); glfwi_log("gamepad %d buttons changed: A%d B%d X%d Y%d LB%d RB%d start%d | LX=%.2f LY=%.2f", j, st->buttons[0], st->buttons[1], st->buttons[2], st->buttons[3], st->buttons[4], st->buttons[5], st->buttons[7], st->axes[0], st->axes[1]); } }
    return 1;
}
GLFW_API joystickfun glfwSetJoystickCallback(joystickfun cb) { pads_init(); joystickfun o = g_joyCb; g_joyCb = cb; return o; }

// ---------------------------------------------------------------- time ---
GLFW_API double glfwGetTime(void) { return (double)(mach_absolute_time() - g_t0) * g_tb.numer / g_tb.denom / 1e9; }
GLFW_API void glfwSetTime(double t) { g_t0 = mach_absolute_time() - (uint64_t)(t * 1e9 * g_tb.denom / g_tb.numer); }
GLFW_API uint64_t glfwGetTimerValue(void) { return mach_absolute_time(); }
GLFW_API uint64_t glfwGetTimerFrequency(void) { return (uint64_t)(1e9 * g_tb.denom / g_tb.numer); }

static void prime_gl4es(void);
static void log_gl4es_images(const char *when) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *n = _dyld_get_image_name(i);
        if (n && (strstr(n, "gl4es") || strstr(n, "libglfw"))) glfwi_log("[%s] image %u: %p %s", when, i, _dyld_get_image_header(i), n);
    }
}
// ---------------------------------------------------------------- context ---
static pthread_t g_owner; static int g_hasOwner;
static void thread_label(char *out, size_t n) { char nm[64] = ""; pthread_getname_np(pthread_self(), nm, sizeof nm); snprintf(out, n, "%p/%s", (void *)pthread_self(), nm); }


// ---------------------------------------------------------------- Zink backend ---
// Called after the first successful eglMakeCurrent: bind libGLzink's trampolines to Mesa's functions and log what we got.
static void zink_after_current(void) {
    static int done; if (done) return; done = 1;
    char path[1100]; snprintf(path, sizeof path, "%s/libGLzink.dylib", g_zinkDir);
    void *h = dlopen(path, RTLD_NOW | RTLD_NOLOAD); if (!h) h = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
    int (*resolve)(void *(*)(const char *)) = h ? dlsym(h, "zinkgl_resolve") : NULL;
    if (resolve) glfwi_log("libGLzink: %d GL entry points bound to Mesa", resolve(egl.GetProcAddress)); else glfwi_log("libGLzink not found: %s", dlerror());
    const unsigned char *(*gs)(unsigned) = egl.GetProcAddress("glGetString");
    { void (*gi)(unsigned, int *) = egl.GetProcAddress("glGetIntegerv");
      if (gi) { int v[8] = {0}; gi(0x8872, &v[0]); gi(0x8B4D, &v[1]); gi(0x8B4C, &v[2]); gi(0x8B4A, &v[3]); gi(0x90DD, &v[4]); gi(0x8C2B, &v[5]); gi(0x8DFD, &v[6]);
        glfwi_log("limits: fragment texture units %d, combined %d, vertex %d, vertex uniform components %d, max SSBO bindings(%d) buffer texture size %d, uniform vectors %d", v[0], v[1], v[2], v[3], v[4], v[5], v[6]); } }
    if (g_zinkLog) {
        void (*gi)(unsigned, int *) = egl.GetProcAddress("glGetIntegerv"); const unsigned char *(*gsi)(unsigned, unsigned) = egl.GetProcAddress("glGetStringi");
        static const struct { unsigned e; const char *n; } L[] = {{0x0D33, "MAX_TEXTURE_SIZE"}, {0x8073, "MAX_3D_TEXTURE_SIZE"}, {0x88FF, "MAX_ARRAY_TEXTURE_LAYERS"}, {0x8D57, "MAX_SAMPLES"}, {0x8824, "MAX_DRAW_BUFFERS"},
            {0x8CDF, "MAX_COLOR_ATTACHMENTS"}, {0x8A2B, "MAX_VERTEX_UNIFORM_BLOCKS"}, {0x8A2D, "MAX_FRAGMENT_UNIFORM_BLOCKS"}, {0x8A30, "MAX_UNIFORM_BLOCK_SIZE"}, {0x90DE, "MAX_SHADER_STORAGE_BLOCK_SIZE"},
            {0x8869, "MAX_VERTEX_ATTRIBS"}, {0x90EB, "MAX_COMPUTE_WORK_GROUP_INVOCATIONS"}, {0x8E7D, "MAX_PATCH_VERTICES"}, {0x8F39, "MAX_VERTEX_ATTRIB_BINDINGS"}, {0x8C29, "MAX_GEOMETRY_TEXTURE_IMAGE_UNITS"}};
        if (gi) for (unsigned i = 0; i < sizeof L / sizeof L[0]; i++) { int v = -1; gi(L[i].e, &v); glfwi_log("zink limit %s = %d", L[i].n, v); }
        if (gi && gsi) { int n = 0; gi(0x821D, &n); glfwi_log("zink: %d GL extensions", n); }
    }
    if (gs) glfwi_log("GL_VENDOR=%s GL_RENDERER=%s GL_VERSION=%s GLSL=%s", gs(0x1F00), gs(0x1F01), gs(0x1F02), gs(0x8B8C));
}

typedef void (*glfn)(void);
static double now_s(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return t.tv_sec + t.tv_nsec / 1e9; }
static void zink_present(GLFWwindow *w) {
    @autoreleasepool {
        static id<MTLCommandQueue> q; static id<MTLBuffer> bufs[3]; static dispatch_semaphore_t sem; static int bw, bh, idx; static unsigned flipFbo, flipRb; static int logged;
        static unsigned pbos[3]; static void *fences[3]; static int pboSlot, usePbo;
        static void (*glGetIntegerv)(unsigned, int *); static void (*glBindFramebuffer)(unsigned, unsigned); static void (*glGenFramebuffers)(int, unsigned *); static void (*glGenRenderbuffers)(int, unsigned *);
        static void (*glBindRenderbuffer)(unsigned, unsigned); static void (*glRenderbufferStorage)(unsigned, unsigned, int, int); static void (*glFramebufferRenderbuffer)(unsigned, unsigned, unsigned, unsigned);
        static void (*glBlitFramebuffer)(int, int, int, int, int, int, int, int, unsigned, unsigned); static void (*glReadPixels)(int, int, int, int, unsigned, unsigned, void *);
        static void (*glBindBuffer)(unsigned, unsigned); static void (*glGenBuffers)(int, unsigned *); static void (*glBufferData)(unsigned, ptrdiff_t, const void *, unsigned);
        static void *(*glMapBufferRange)(unsigned, ptrdiff_t, ptrdiff_t, unsigned); static unsigned char (*glUnmapBuffer)(unsigned);
        static void *(*glFenceSync)(unsigned, unsigned); static unsigned (*glClientWaitSync)(void *, unsigned, uint64_t); static void (*glDeleteSync)(void *); static void (*glFlush)(void);
        static unsigned char (*glIsEnabled)(unsigned); static void (*glDisable)(unsigned); static void (*glEnable)(unsigned);
        CAMetalLayer *ml = (__bridge CAMetalLayer *)w->layer;
        int W = w->fbWidth, H = w->fbHeight;
        if (!glBlitFramebuffer) {
            *(void **)&glGetIntegerv = egl.GetProcAddress("glGetIntegerv"); *(void **)&glBindFramebuffer = egl.GetProcAddress("glBindFramebuffer");
            *(void **)&glGenFramebuffers = egl.GetProcAddress("glGenFramebuffers"); *(void **)&glGenRenderbuffers = egl.GetProcAddress("glGenRenderbuffers");
            *(void **)&glBindRenderbuffer = egl.GetProcAddress("glBindRenderbuffer"); *(void **)&glRenderbufferStorage = egl.GetProcAddress("glRenderbufferStorage");
            *(void **)&glFramebufferRenderbuffer = egl.GetProcAddress("glFramebufferRenderbuffer"); *(void **)&glBlitFramebuffer = egl.GetProcAddress("glBlitFramebuffer");
            *(void **)&glReadPixels = egl.GetProcAddress("glReadPixels"); *(void **)&glBindBuffer = egl.GetProcAddress("glBindBuffer");
            *(void **)&glGenBuffers = egl.GetProcAddress("glGenBuffers"); *(void **)&glBufferData = egl.GetProcAddress("glBufferData");
            *(void **)&glMapBufferRange = egl.GetProcAddress("glMapBufferRange"); *(void **)&glUnmapBuffer = egl.GetProcAddress("glUnmapBuffer");
            *(void **)&glFenceSync = egl.GetProcAddress("glFenceSync"); *(void **)&glClientWaitSync = egl.GetProcAddress("glClientWaitSync");
            *(void **)&glDeleteSync = egl.GetProcAddress("glDeleteSync"); *(void **)&glFlush = egl.GetProcAddress("glFlush");
            *(void **)&glIsEnabled = egl.GetProcAddress("glIsEnabled"); *(void **)&glDisable = egl.GetProcAddress("glDisable"); *(void **)&glEnable = egl.GetProcAddress("glEnable");
            if (!glBlitFramebuffer || !glReadPixels) { glfwi_log("zink_present: GL entry points missing"); return; }
            usePbo = glGenBuffers && glBufferData && glMapBufferRange && glUnmapBuffer && glFenceSync && glClientWaitSync && glDeleteSync && glFlush;
            q = [ml.device newCommandQueue]; sem = dispatch_semaphore_create(3);
        }
        if (bw != W || bh != H) {
            NSUInteger bytes = (NSUInteger)W * H * 4;
            for (int i = 0; i < 3; i++) bufs[i] = [ml.device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
            bw = W; bh = H;
            int rb0 = 0, fb0 = 0, pbo0 = 0; glGetIntegerv(0x8CA7, &rb0); glGetIntegerv(0x8CA6, &fb0); glGetIntegerv(0x88ED, &pbo0);
            if (!flipFbo) { glGenFramebuffers(1, &flipFbo); glGenRenderbuffers(1, &flipRb); }
            glBindRenderbuffer(0x8D41, flipRb); glRenderbufferStorage(0x8D41, 0x8058 /* RGBA8 */, W, H);
            glBindFramebuffer(0x8D40, flipFbo); glFramebufferRenderbuffer(0x8D40, 0x8CE0, 0x8D41, flipRb);
            if (usePbo) {
                if (!pbos[0]) glGenBuffers(3, pbos);
                for (int i = 0; i < 3; i++) {
                    if (fences[i]) { glDeleteSync(fences[i]); fences[i] = NULL; }
                    glBindBuffer(0x88EB, pbos[i]); glBufferData(0x88EB, (ptrdiff_t)bytes, NULL, 0x88E1 /* GL_STREAM_READ */);
                }
                glBindBuffer(0x88EB, pbo0);
            }
            glBindRenderbuffer(0x8D41, rb0); glBindFramebuffer(0x8D40, fb0);
            glfwi_log("zink_present: %dx%d, 3 shared buffers + flip target (%s)", W, H, usePbo ? "async PBO" : "sync readback");
        }
        static double tSum[4]; static int tN; static double tLast; double ta = now_s();
        // keep the game's GL state intact: framebuffer, pack buffer and scissor are restored below
        int rfb = 0, dfb = 0, pbo = 0; glGetIntegerv(0x8CAA, &rfb); glGetIntegerv(0x8CA6, &dfb); glGetIntegerv(0x88ED, &pbo);
        unsigned char scissor = glIsEnabled(0x0C11); if (scissor) glDisable(0x0C11);
        glBindFramebuffer(0x8CA8, 0); glBindFramebuffer(0x8CA9, flipFbo);
        glBlitFramebuffer(0, 0, W, H, 0, H, W, 0, 0x4000, 0x2600);          // GL's origin is bottom-left; flip while copying
        glBindFramebuffer(0x8CA8, flipFbo);
        double tb = now_s(), tc = tb, td = tb;
        id<MTLBuffer> presentBuf = nil;
        if (usePbo) {
            // Queue async DMA for the current frame, then present the previous frame (overlapping CPU of frame N with GPU of frame N-1).
            glBindBuffer(0x88EB, pbos[pboSlot]);
            glReadPixels(0, 0, W, H, 0x80E1 /* BGRA */, 0x1401, NULL);
            if (fences[pboSlot]) { glDeleteSync(fences[pboSlot]); fences[pboSlot] = NULL; }
            fences[pboSlot] = glFenceSync(0x9117 /* GL_SYNC_GPU_COMMANDS_COMPLETE */, 0);
            glFlush();
            int prev = (pboSlot + 2) % 3;
            pboSlot = (pboSlot + 1) % 3;
            if (fences[prev]) {
                glClientWaitSync(fences[prev], 0x00000001 /* GL_SYNC_FLUSH_COMMANDS_BIT */, 1000000000ULL);
                glDeleteSync(fences[prev]); fences[prev] = NULL;
                tc = now_s();
                glBindBuffer(0x88EB, pbos[prev]);
                void *mapped = glMapBufferRange(0x88EB, 0, (ptrdiff_t)W * H * 4, 0x0001 /* GL_MAP_READ_BIT */);
                if (mapped) {
                    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
                    presentBuf = bufs[idx]; idx = (idx + 1) % 3;
                    memcpy(presentBuf.contents, mapped, (size_t)W * H * 4);
                    glUnmapBuffer(0x88EB);
                }
                td = now_s();
            }
        } else {
            if (pbo) glBindBuffer(0x88EB, 0);
            dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER); tc = now_s();
            presentBuf = bufs[idx]; idx = (idx + 1) % 3;
            glReadPixels(0, 0, W, H, 0x80E1 /* BGRA */, 0x1401, presentBuf.contents);
            td = now_s();
        }
        glBindFramebuffer(0x8CA8, rfb); glBindFramebuffer(0x8CA9, dfb);
        glBindBuffer(0x88EB, pbo);
        if (scissor) glEnable(0x0C11);
        if (!presentBuf) return;
        id<CAMetalDrawable> dr = [ml nextDrawable];
        if (!dr) { dispatch_semaphore_signal(sem); return; }
        id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
        [be copyFromBuffer:presentBuf sourceOffset:0 sourceBytesPerRow:(NSUInteger)W * 4 sourceBytesPerImage:(NSUInteger)W * H * 4 sourceSize:MTLSizeMake(W, H, 1)
                 toTexture:dr.texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        static int refreshRate = -1;
        if (refreshRate < 0) refreshRate = (int)[NSUserDefaults.standardUserDefaults integerForKey:@"zom.refreshRate"];
        [be endEncoding];
        if (refreshRate == 0) [cb presentDrawable:dr afterMinimumDuration:1.0 / 60.0];
        else [cb presentDrawable:dr];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> c) { dispatch_semaphore_signal(sem); }];
        [cb commit];
        { double te = now_s(); tSum[0] += tb - ta; tSum[1] += tc - tb; tSum[2] += td - tc; tSum[3] += te - td; tN++;
          if (te - tLast > 5.0) { if (g_zinkLog && tLast > 0 && tN) glfwi_log("zink_present: %d frames in %.1f s (%.1f fps): blit queue %.1f ms, %s %.1f ms, %s %.1f ms, drawable+copy %.1f ms per frame", tN, te - tLast, tN / (te - tLast), tSum[0] * 1e3 / tN, usePbo ? "prev fence" : "wait for a free buffer", tSum[1] * 1e3 / tN, usePbo ? "map+memcpy" : "readback (GPU sync)", tSum[2] * 1e3 / tN, tSum[3] * 1e3 / tN); tLast = te; tN = 0; memset(tSum, 0, sizeof tSum); } }
        if (!logged) { logged = 1; glfwi_log("zink_present: first frame presented"); }
    }
}

GLFW_API void glfwMakeContextCurrent(GLFWwindow *w) {
    char me[96]; thread_label(me, sizeof me);
    if (!w) {
        if (egl.MakeCurrent) egl.MakeCurrent(g_dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        if (g_hasOwner && pthread_equal(g_owner, pthread_self())) g_hasOwner = 0;
        if (g_current) glfwi_log("context released by %s", me);
        g_current = NULL;
        return;
    }
    // GLFW contexts live on one thread at a time; the game hands it over (release on A, make current on B), possibly racing.
    int ok = 0; EGLint err = 0;
    for (int i = 0; i < 300; i++) {
        EGLContext curC = egl.GetCurrentContext(); EGLSurface curS = egl.GetCurrentSurface(0x3059); EGLDisplay curD = egl.GetCurrentDisplay();
        if (egl.MakeCurrent(g_dpy, w->surface, w->surface, g_ctx)) { ok = 1; break; }
        err = egl.GetError();
        if (i == 0) {
            EGLint maj = 0, min = 0; EGLBoolean reinit = egl.Initialize(g_dpy, &maj, &min);
            glfwi_log("eglMakeCurrent failed on %s: 0x%x | cur ctx=%p surf=%p dpy=%p | ours ctx=%p surf=%p dpy=%p | eglInitialize->%u (err 0x%x)",
                      me, err, curC, curS, curD, g_ctx, w->surface, g_dpy, reinit, egl.GetError());
        }
        usleep(10000);
    }
    if (!ok) { glfwi_log("eglMakeCurrent GAVE UP on %s: 0x%x", me, err); return; }
    g_owner = pthread_self(); g_hasOwner = 1;
    glfwi_log("context made current on %s", me);
    g_current = w;
    if (g_zink) zink_after_current(); else prime_gl4es();
}
GLFW_API GLFWwindow *glfwGetCurrentContext(void) { return g_current; }
static void maybe_screenshot(GLFWwindow *w) {
    static double interval = -1, last = 0; static int count, frames;
    if (interval < 0) { const char *e = getenv("ZOMIOS_AUTOSHOT"); interval = e ? atof(e) : 0; }
    if (interval <= 0 || !w) return;
    if (++frames < 60) return;
    double now = (double)(mach_absolute_time()) * g_tb.numer / g_tb.denom / 1e9;
    if (last == 0) last = now;
    if (now - last < interval) return;
    last = now;
    void *h = gl4es_handle(); if (!h) return;
    void (*readPixels)(int, int, int, int, unsigned, unsigned, void *) = dlsym(h, "glReadPixels");
    void (*bindFB)(unsigned, unsigned) = dlsym(h, "glBindFramebuffer");
    if (!readPixels) return;
    int W = w->fbWidth, H = w->fbHeight;
    unsigned char *px = malloc((size_t)W * H * 4), *flip = malloc((size_t)W * H * 4);
    if (!px || !flip) { free(px); free(flip); return; }
    (void)bindFB;
    readPixels(0, 0, W, H, 0x1908 /* RGBA */, 0x1401 /* UNSIGNED_BYTE */, px);
    for (int y = 0; y < H; y++) memcpy(flip + (size_t)y * W * 4, px + (size_t)(H - 1 - y) * W * 4, (size_t)W * 4);
    for (size_t i = 3; i < (size_t)W * H * 4; i += 4) flip[i] = 255;
    NSString *dir = [NSString stringWithFormat:@"%s/shots", getenv("HOME") ?: "/tmp"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingFormat:@"/shot_%03d.png", ++count];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(flip, W, H, 8, (size_t)W * 4, cs, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, NULL);
    if (dst && img) { CGImageDestinationAddImage(dst, img, NULL); CGImageDestinationFinalize(dst); glfwi_log("screenshot %s (%dx%d)", path.UTF8String, W, H); }
    // also what is actually on the display: snapshot the UIKit window (game layer + pointer + controls)
    NSString *glass = [dir stringByAppendingFormat:@"/glass_%03d.png", count];
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *uw = find_key_window(); if (!uw) return;
        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:uw.bounds.size];
        UIImage *im = [r imageWithActions:^(UIGraphicsImageRendererContext *c) { [uw drawViewHierarchyInRect:uw.bounds afterScreenUpdates:NO]; }];
        [UIImagePNGRepresentation(im) writeToFile:glass atomically:YES];
        UIView *gv = nil; for (UIView *sv in uw.rootViewController.view.subviews) if ([sv isKindOfClass:NSClassFromString(@"GLFWiOSView")]) gv = sv;
        CAMetalLayer *ml = (CAMetalLayer *)gv.layer;
        glfwi_log("glass %s window=%.0fx%.0f view frame=%@ layer bounds=%@ drawable=%.0fx%.0f contentsGravity=%@ contentsScale=%.1f", glass.UTF8String, uw.bounds.size.width, uw.bounds.size.height, NSStringFromCGRect(gv.frame), NSStringFromCGRect(ml.bounds), ml.drawableSize.width, ml.drawableSize.height, ml.contentsGravity, ml.contentsScale);
    });
    if (dst) CFRelease(dst); if (img) CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs); free(px); free(flip);
}
// The render thread is a plain Java thread with no autorelease pool, so the Objective-C objects MetalANGLE and the system frameworks autorelease
// while drawing are never freed. With ZOMIOS_FRAMEPOOL=1 each frame is wrapped in a pool that is drained at the buffer swap.
extern void *objc_autoreleasePoolPush(void); extern void objc_autoreleasePoolPop(void *);
GLFW_API void glfwSwapBuffers(GLFWwindow *w) {
    static int n; static __thread void *pool; static int usePool = -1;
    if (n++ == 0) { log_gl4es_images("first swap"); const char *e = getenv("ZOMIOS_FRAMEPOOL"); usePool = e && atoi(e) > 0; glfwi_log("per-frame autorelease pool %s", usePool ? "on" : "off"); }
    if (g_zink) { if (w) zink_present(w); }
    else { maybe_screenshot(w); if (w) egl.SwapBuffers(g_dpy, w->surface); }
    if (usePool > 0) { if (pool) objc_autoreleasePoolPop(pool); pool = objc_autoreleasePoolPush(); }
}
GLFW_API void glfwSwapInterval(int i) { if (egl.SwapInterval) egl.SwapInterval(g_dpy, i); }
GLFW_API int glfwExtensionSupported(const char *e) { return 0; }

// gl4es is loaded by LWJGL from the same directory as this library; find it without relying on @rpath matching.
static void *gl4es_handle(void) {
    if (g_gl4es) return g_gl4es;
    Dl_info info;
    if (dladdr((void *)&glfwInit, &info) && info.dli_fname) {
        char path[1024]; strlcpy(path, info.dli_fname, sizeof path);
        char *slash = strrchr(path, '/');
        if (slash) { strlcpy(slash + 1, "libgl4es_114.dylib", sizeof path - (slash + 1 - path)); g_gl4es = dlopen(path, RTLD_NOW | RTLD_NOLOAD); if (!g_gl4es) g_gl4es = dlopen(path, RTLD_NOW | RTLD_GLOBAL); }
    }
    if (!g_gl4es) glfwi_log("gl4es not found next to libglfw");
    return g_gl4es;
}

GLFW_API void *glfwGetProcAddress(const char *name) {
    if (g_zink) return egl.GetProcAddress ? egl.GetProcAddress(name) : NULL;
    void *h = gl4es_handle();
    void *p = h ? dlsym(h, name) : NULL;
    const char *src = "gl4es";
    if (!p && egl.GetProcAddress) { p = egl.GetProcAddress(name); src = "egl"; }
    static int n;
    if (n < 12 || strcmp(name, "glGetString") == 0 || strcmp(name, "glGetError") == 0)
        { n++; glfwi_log("glfwGetProcAddress(%s) = %p [%s]", name, p, p ? src : "none"); }
    return p;
}

// After the first eglMakeCurrent, run gl4es's lazy init (first glGetString) and clear any stale GLES errors,
// otherwise LWJGL's GL.createCapabilities sees a non-zero glGetError and reports "no OpenGL context current".
static void prime_gl4es(void) {
    static int done;
    if (done) return; done = 1;
    void *h = gl4es_handle(); if (!h) return;
    const unsigned char *(*getString)(unsigned) = dlsym(h, "glGetString");
    unsigned (*getError)(void) = dlsym(h, "glGetError");
    if (!getString || !getError) { glfwi_log("gl4es missing glGetString/glGetError"); return; }
    // Replay LWJGL's GL.createCapabilities probe so we can see which step reports an error.
    void (*getIntegerv)(unsigned, int *) = dlsym(h, "glGetIntegerv");
    unsigned e0 = getError();
    int major = -1, minor = -1;
    if (getIntegerv) { getIntegerv(0x821B, &major); }
    unsigned e1 = getError();
    if (getIntegerv && e1 == 0) { getIntegerv(0x821C, &minor); }
    const unsigned char *v = getString(0x1F02);
    unsigned e2 = getError();
    glfwi_log("probe: err0=0x%x major=%d(err1=0x%x) minor=%d version=%s err2=0x%x", e0, major, e1, minor, v ? (const char *)v : "(null)", e2);
    const unsigned char *vend = getString(0x1F00), *rend = getString(0x1F01);
    log_gl4es_images("prime");
    glfwi_log("handle=%p GetString=%p GetError=%p", h, getString, getError);
    glfwi_log("GL_VENDOR=%s GL_RENDERER=%s", vend ? (const char *)vend : "(null)", rend ? (const char *)rend : "(null)");
    for (int i = 0; i < 16; i++) { unsigned e = getError(); if (!e) break; glfwi_log("cleared GL error 0x%x", e); }
}
