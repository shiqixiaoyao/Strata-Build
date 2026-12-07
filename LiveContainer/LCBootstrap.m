#import "FoundationPrivate.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import "UIKitPrivate.h"
#import "utils.h"

#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <stdarg.h>

#include <dlfcn.h>
#include <execinfo.h>
#include <signal.h>
#include <sys/mman.h>
#include <stdlib.h>
#include "../litehook/src/litehook.h"
#import "Tweaks/Tweaks.h"
#include <mach-o/ldsyms.h>
#include <mach-o/loader.h>
#include <mach-o/fat.h>
#include <libkern/OSByteOrder.h>

extern char **environ;
static int (*appMain)(int, char**, char**);
NSUserDefaults *lcUserDefaults;
NSUserDefaults *lcSharedDefaults;
NSString *lcAppGroupPath;
NSString* lcAppUrlScheme;
NSBundle* lcMainBundle;
NSDictionary* guestAppInfo;
NSDictionary* guestContainerInfo;
NSString* lcGuestAppId;
NSString* lcLaunchURL;
bool isLiveProcess = false;
bool isSharedBundle = false;
bool isSideStore = false;
bool sideStoreExist = false;

@implementation NSUserDefaults(LiveContainer)
+ (instancetype)lcUserDefaults {
    return lcUserDefaults;
}
+ (instancetype)lcSharedDefaults {
    if(!lcSharedDefaults) {
        lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    }
    return lcSharedDefaults;
}
+ (NSString *)lcAppGroupPath {
    return lcAppGroupPath;
}
+ (NSString *)lcAppUrlScheme {
    return lcAppUrlScheme;
}
+ (NSBundle *)lcMainBundle {
    return lcMainBundle;
}
+ (NSDictionary *)guestAppInfo {
    return guestAppInfo;
}

+ (NSDictionary *)guestContainerInfo {
    return guestContainerInfo;
}

+ (bool)isLiveProcess {
    return isLiveProcess;
}
+ (bool)isSharedApp {
    return isSharedBundle;
}
+ (bool)isSideStore {
    return isSideStore;
}
+ (bool)sideStoreExist {
    return sideStoreExist;
}

+ (NSString*)lcGuestAppId {
    return lcGuestAppId;
}
+ (NSString*)lcLaunchURL {
    return lcLaunchURL;
}
@end

static BOOL checkJITEnabled() {
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return YES;
#else
    if([lcUserDefaults boolForKey:@"LCIgnoreJITOnLaunch"]) {
        return NO;
    }
    // check if jailbroken
    if (access("/usr/lib/systemhook.dylib", R_OK) == 0) {
        return YES;
    }
    
    // check csflags
    int flags;
    csops(getpid(), 0, &flags, sizeof(flags));
    return (flags & CS_DEBUGGED) != 0;
#endif
}

static uint64_t rnd64(uint64_t v, uint64_t r) {
    r--;
    return (v + r) & ~r;
}

void overwriteMainCFBundle(void) {
    // Overwrite CFBundleGetMainBundle
    uint32_t *pc = (uint32_t *)CFBundleGetMainBundle;
    void **mainBundleAddr = 0;
    
#if !TARGET_OS_SIMULATOR
    if(@available(iOS 27.0, *)) {
        // at least in iOS 27.0 db1, the logic is inversed and the __mainBundle is right after the first tbz instruction
        while (true) {
            bool isTbz = ((*pc) & 0x7F000000) == 0x36000000;
            if (isTbz) {
                // adrp <- pc-1
                // tbz <- pc
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)(pc+1), (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
    } else {
#endif
        while (true) {
            uint64_t addr = aarch64_get_tbnz_jump_address(*pc, (uint64_t)pc);
            if (addr) {
                // adrp <- pc-1
                // tbnz <- pc
                // ...
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)addr, (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
#if !TARGET_OS_SIMULATOR
    }
#endif
    assert(mainBundleAddr != NULL);
    *mainBundleAddr = (__bridge void *)NSBundle.mainBundle._cfBundle;
}

void overwriteMainNSBundle(NSBundle *newBundle) {
    // Overwrite NSBundle.mainBundle
    // iOS 16: x19 is _MergedGlobals
    // iOS 17: x19 is _MergedGlobals+4

    NSString *oldPath = NSBundle.mainBundle.executablePath;
    uint32_t *mainBundleImpl = (uint32_t *)method_getImplementation(class_getClassMethod(NSBundle.class, @selector(mainBundle)));
    for (int i = 0; i < 20; i++) {
        void **_MergedGlobals = (void **)aarch64_emulate_adrp_add(mainBundleImpl[i], mainBundleImpl[i+1], (uint64_t)&mainBundleImpl[i]);
        if (!_MergedGlobals) continue;

        // In iOS 17, adrp+add gives _MergedGlobals+4, so it uses ldur instruction instead of ldr
        if ((mainBundleImpl[i+4] & 0xFF000000) == 0xF8000000) {
            uint64_t ptr = (uint64_t)_MergedGlobals - 4;
            _MergedGlobals = (void **)ptr;
        }

        for (int mgIdx = 0; mgIdx < 20; mgIdx++) {
            if (_MergedGlobals[mgIdx] == (__bridge void *)NSBundle.mainBundle) {
                _MergedGlobals[mgIdx] = (__bridge void *)newBundle;
                break;
            }
        }
    }

    assert(![NSBundle.mainBundle.executablePath isEqualToString:oldPath]);
}

typedef struct {
    void *gap_0x0[2];                  // 0x00, 0x08
    char *mainExecutablePath_old;      // 0x10
    void *gap_0x18;                    // 0x18
    char *mainExecutablePath_18_4;     // 0x20
    size_t mainExecutablePathLen_27_0; // 0x28
} DyldConfig;
typedef struct {
    void *gap_0x0;
    DyldConfig *dyldConfig;
} DyldAPI;

int hook__NSGetExecutablePath_overwriteExecPath(DyldAPI* dyldApiInstancePtr, char* newPath, uint32_t* bufsize) {
    assert(dyldApiInstancePtr != 0);
    DyldConfig* dyldConfig = dyldApiInstancePtr->dyldConfig;
    assert(dyldConfig != 0);
    
    char** mainExecutablePathPtr = 0;
    // mainExecutablePath is at 0x10 for iOS 15~18.3.2, 0x20 for iOS 18.4+
    if(dyldConfig->mainExecutablePath_old != 0 && dyldConfig->mainExecutablePath_old[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_old);
    } else if (dyldConfig->mainExecutablePath_18_4 != 0 && dyldConfig->mainExecutablePath_18_4[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_18_4);
    } else {
        assert(mainExecutablePathPtr != 0);
    }

    kern_return_t ret = builtin_vm_protect(mach_task_self(), (mach_vm_address_t)dyldConfig, sizeof(dyldConfig), false, PROT_READ | PROT_WRITE);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    *mainExecutablePathPtr = newPath;
    
    // in iOS 27, the length is also cached, it's at +0x28
    if(@available(iOS 27.0, *)) {
        dyldConfig->mainExecutablePathLen_27_0 = strlen(newPath);
    }
    
    if(ret != KERN_SUCCESS) {
        os_thread_self_restrict_tpro_to_ro();
    }

    return 0;
}

void overwriteExecPath(const char *newExecPath) {
    // dyld4 stores executable path in a different place (iOS 15.0 +)
    // https://github.com/apple-oss-distributions/dyld/blob/ce1cc2088ef390df1c48a1648075bbd51c5bbc6a/dyld/DyldAPIs.cpp#L802
    int (*orig__NSGetExecutablePath)(void* dyldPtr, char* buf, uint32_t* bufsize);
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, hook__NSGetExecutablePath_overwriteExecPath);
    _NSGetExecutablePath((char*)newExecPath, NULL);
    // put the original function back
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, orig__NSGetExecutablePath);
}

static void *getAppEntryPoint(void *handle) {
    uint32_t entryoff = 0;
    const struct mach_header_64 *header = (struct mach_header_64 *)getGuestAppHeader();
    uint8_t *imageHeaderPtr = (uint8_t*)header + sizeof(struct mach_header_64);
    struct load_command *command = (struct load_command *)imageHeaderPtr;
    for(int i = 0; i < header->ncmds; ++i) {
        if(command->cmd == LC_MAIN) {
            struct entry_point_command ucmd = *(struct entry_point_command *)imageHeaderPtr;
            entryoff = ucmd.entryoff;
            break;
        }
        imageHeaderPtr += command->cmdsize;
        command = (struct load_command *)imageHeaderPtr;
    }
    assert(entryoff > 0);
    return (void *)header + entryoff;
}

NSString *LCRunGuestExtension(NSDictionary *request, int argc, char *argv[], char *envp[], char *apple[]) {
    lcMainBundle = NSBundle.mainBundle;
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    [LCSharedUtils certificatePassword];
    isLiveProcess = true;
    lcAppUrlScheme = @"liveprocess";
    lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName:LCSharedUtils.appGroupID];
    lcAppGroupPath = [request[@"appGroupPath"] length] ? request[@"appGroupPath"] : nil;
    guestAppInfo = request[@"guestAppInfo"];
    guestContainerInfo = request[@"guestContainerInfo"];

    static NSMutableArray<NSURL *> *accessedURLs;
    accessedURLs = [NSMutableArray array];
    for (NSData *bookmark in request[@"bookmarks"]) {
        NSError *error = nil;
        BOOL stale = NO;
        NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:&error];
        if (!url || ![url startAccessingSecurityScopedResource]) {
            return error.localizedDescription ?: @"Unable to access the guest extension or its container";
        }
        [accessedURLs addObject:url];
    }
    NSString *bundlePath = request[@"bundlePath"];
    NSString *homePath = request[@"containerPath"];
    NSString *lcHomePath = request[@"lcHomePath"];

    NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];

    lcGuestAppId = bundle.bundleIdentifier;
    NSString *originalHome = NSHomeDirectory();
    setenv("LP_HOME_PATH", originalHome.fileSystemRepresentation, 1);
    setenv("LC_HOME_PATH", lcHomePath.fileSystemRepresentation, 1);
    setenv("HOME", homePath.fileSystemRepresentation, 1);
    setenv("CFFIXED_USER_HOME", homePath.fileSystemRepresentation, 1);
    setenv("TMPDIR", [[homePath stringByAppendingPathComponent:@"tmp"] stringByAppendingString:@"/"].fileSystemRepresentation, 1);
    overwriteMainNSBundle(bundle);
    overwriteMainCFBundle();
    const char *executablePath = strdup(bundle.executablePath.fileSystemRepresentation);
    *_CFGetProcessPath() = executablePath;
    overwriteExecPath(executablePath);
    NUDGuestHooksInit();
    NSFMGuestExtensionHooksInit(request[@"parentContainerPath"]);
    NSURLSCGuestHooksInit();
    GuestExtensionHooksInit();

    if (!LCSharedUtils.certificatePassword && !isSideStore) {
#if !TARGET_OS_SIMULATOR
        if(@available(iOS 26.0 ,*))  {
            return @"JITLess mode is required since iOS 26. Please set it up in settings. \nPlease go to LiveContainer settings -> tap \"Import Certificate\" (SideStore and AltStore can both hand it over)";
        }
#endif
        if (checkJITEnabled()) init_bypassDyldLibValidation();
    }
    DyldHooksInit(false, true, 0);
    appMainImageIndex = _dyld_image_count();
    __block void *handle = NULL;
    void (^load)(void) = ^{
        handle = dlopen_nolock(bundle.executablePath.fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL | RTLD_FIRST);
    };
    NSDictionary *patchInfo = [NSDictionary dictionaryWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"LCAppExtension.plist"]];
    if (@available(iOS 27.0, *)) {
        if ([patchInfo[@"segCountMismatch"] boolValue]) bypass_seg_count_check(load);
        else load();
    } else {
        load();
    }
    if (!handle) {
        const char *error = dlerror();
        return error ? @(error) : @"Unable to load the guest extension";
    }
    appExecutableHandle = handle;
    
    appMain = getAppEntryPoint(handle);
    if (!appMain) {
        return @"Could not find the main entry point";
    }
    appMain(argc, argv, envp);
    
    return nil;
}

// 内置插件默认开，只有用户显式关掉才算关（和 SwiftUI 设置页的语义一致）。
static BOOL StrataBuiltInPluginEnabled(NSString *key) {
    NSNumber *stored = [lcUserDefaults objectForKey:key];
    return stored == nil || [stored boolValue];
}

#pragma mark - 内置插件诊断

// 装机后不连 Mac 也能看到结果：每次启动重写 Documents/LCBuiltInPlugins.log，
// 设置 → 内置插件 里直接显示这份内容。
static NSString *StrataPluginLogPath(void) {
    NSString *doc = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject.path;
    return [doc stringByAppendingPathComponent:@"LCBuiltInPlugins.log"];
}

static void StrataPluginLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *path = StrataPluginLogPath();
    NSString *line = [message stringByAppendingString:@"\n"];
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (handle) {
        @try {
            [handle seekToEndOfFile];
            [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [handle closeFile];
        } @catch (__unused NSException *exception) {
        }
    } else {
        [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

static id StrataClassValue(Class cls, NSString *selectorName) {
    SEL sel = NSSelectorFromString(selectorName);
    if (!cls || ![cls respondsToSelector:sel]) return nil;
    return ((id(*)(id, SEL))objc_msgSend)(cls, sel);
}

static BOOL StrataClassBool(Class cls, NSString *selectorName) {
    SEL sel = NSSelectorFromString(selectorName);
    if (!cls || ![cls respondsToSelector:sel]) return NO;
    return ((BOOL(*)(id, SEL))objc_msgSend)(cls, sel);
}

#pragma mark - Strata: SideStore storyboard 文案

// SideStore 的主界面（tab 栏、设置页各行标题、欢迎页、关于页）是 storyboard 驱动的，
// 文案在编译时就进了 nib，完全不经过 Localizable.strings —— 那份 2443 条的 v19 表
// 只覆盖 NSLocalizedString 那一半，所以这些位置一直是英文，和版本无关。
//
// UIKit 加载 storyboard 时会走 -[NSBundle localizedStringForKey:value:table:]，
// 其中 value 就是 nib 里的英文原文。这里只按原文查表返回中文：不改 nib 字节，
// 不交换 UIKit 的界面方法，也不碰任何控制流，命中不了就原样交还给系统。
static NSDictionary<NSString *, NSString *> *StrataStoryboardZhMap(void) {
    static NSDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            // tab 栏
            @"Settings": @"设置",
            @"News": @"资讯",
            @"Browse": @"浏览",
            @"My Apps": @"我的 App",
            @"Sources": @"源",
            @"Search": @"搜索",
            @"Library": @"资源库",
            // 浏览与源
            @"All Apps": @"全部 App",
            @"All News": @"全部资讯",
            @"Add Source": @"添加源",
            @"No Updates Available": @"暂无可用更新",
            @"View App IDs": @"查看 App ID",
            @"App IDs": @"App ID",
            @"App IDs Description": @"App ID 说明",
            // 设置页
            @"Certificate Management": @"证书管理",
            @"Profiles Management": @"描述文件管理",
            @"Pairing File Management": @"配对文件管理",
            @"Developer Portal Services": @"开发者门户服务",
            @"Anisette Servers": @"Anisette 服务器",
            @"Connection Config": @"连接配置",
            @"Network Discovery (mDNS)": @"网络发现（mDNS）",
            @"Backup & Restore": @"备份与恢复",
            @"Storage Explorer": @"存储浏览",
            @"Clear Data Cache": @"清除数据缓存",
            @"Change App Icon": @"更改 App 图标",
            @"Background Refresh": @"后台刷新",
            @"Disable Idle Timeout": @"禁用空闲超时",
            @"Disable App Limit": @"解除 App 数量限制",
            @"Allow Siri To Refresh Apps": @"允许 Siri 刷新 App",
            @"Enable Beta Updates": @"启用测试版更新",
            @"Beta Updates Track": @"测试版更新通道",
            @"User Customizations": @"用户自定义",
            @"Prompt AppExtns Customization": @"App 扩展自定义提示",
            @"Experimental Features": @"实验性功能",
            @"Developer Options": @"开发者选项",
            @"Asset Designer": @"素材设计器",
            @"Send Feedback": @"发送反馈",
            @"Support the team": @"支持团队",
            @"Support us": @"支持我们",
            @"Follow SideStore for updates": @"关注 SideStore 获取更新",
            @"Health Check": @"运行状况检查",
            @"How it works": @"工作原理",
            @"View Error Log": @"查看错误日志",
            @"View Refresh Attempts": @"查看刷新尝试记录",
            @"Refresh Attempts": @"刷新尝试次数",
            @"Error Log": @"错误日志",
            @"Error Code": @"错误代码",
            @"Error Description": @"错误说明",
            @"Software Licenses": @"开源许可",
            // 登录与引导
            @"Welcome to SideStore.": @"欢迎使用 SideStore。",
            @"Sign in with your Apple ID to get started.": @"使用 Apple ID 登录以开始。",
            @"Sign in with Apple ID": @"使用 Apple ID 登录",
            @"Sign in": @"登录",
            @"Why do we need this?": @"为什么需要这个？",
            @"Select a Team": @"选择团队",
            @"APPLE ID": @"APPLE ID",
            // 首次启动引导
            @"Launch SideStore": @"启动 SideStore",
            @"Leave SideStore running in the background on your idevice.": @"让 SideStore 在设备后台保持运行。",
            @"Connect to Wi-Fi and VPN": @"连接 Wi-Fi 和 VPN",
            @"Enable LocalDevVPN and use Sidestore on the go.": @"启用 LocalDevVPN，随时随地使用 SideStore。",
            @"Download Apps": @"下载 App",
            @"Browse and download apps directly from SideStore.": @"直接从 SideStore 浏览并下载 App。",
            @"Apps Refresh Automatically": @"App 自动刷新",
            @"Apps are refreshed in the background while you are on SideStore VPN!": @"连接 SideStore VPN 时，App 会在后台自动刷新。",
            @"Got it": @"知道了",
            // 重签与提示
            @"Resign SideStore": @"重签 SideStore",
            @"Resign Now": @"立即重签",
            @"Resign Later": @"稍后重签",
            @"Could not connect to SideStore.": @"无法连接到 SideStore。",
            @"What's New": @"新功能",
            // 关于页 / 致谢
            @"Developers": @"开发者",
            @"UI Designer": @"界面设计",
            @"Asset Designer": @"素材设计",
            @"Licenses": @"开源许可",
            @"Acknowledgements": @"致谢",
            @"Credits": @"致谢",
            @"About": @"关于",
            // 通用按钮
            @"Done": @"完成",
            @"Cancel": @"取消",
            @"OK": @"好",
            @"Continue": @"继续",
            @"Resend": @"重新发送",
            @"Sign In": @"登录",
            @"Log Out": @"退出登录",
            @"Sign Out": @"退出登录",
            @"Delete": @"删除",
            @"Refresh All": @"全部刷新",
            @"Refresh": @"刷新",
            @"Install": @"安装",
            @"Open": @"打开",
            @"Update": @"更新",
            @"Updates": @"更新",
        };
    });
    return map;
}

static IMP StrataOriginalLocalizedStringIMP;

static NSString *StrataLocalizedStringForKey(NSBundle *self, SEL _cmd, NSString *key, NSString *value, NSString *table) {
    NSDictionary<NSString *, NSString *> *map = StrataStoryboardZhMap();
    NSString *hit = value.length ? map[value] : nil;
    if (!hit && key.length) hit = map[key];
    if (hit) return hit;
    return ((NSString *(*)(id, SEL, NSString *, NSString *, NSString *))StrataOriginalLocalizedStringIMP)(self, _cmd, key, value, table);
}

// 查表：允许尾部省略号有/无两种写法（nib 里是 "Clear Data Cache…"，
// 表里写的是 "Clear Data Cache"），命中后按原文把省略号补回去。
static NSString *StrataZhLookup(NSString *raw) {
    if (raw.length == 0) return nil;
    NSDictionary<NSString *, NSString *> *map = StrataStoryboardZhMap();
    NSString *hit = map[raw];
    if (hit) return hit;
    NSString *text = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    hit = map[text];
    if (hit) return hit;
    BOOL ellipsis = NO;
    if ([text hasSuffix:@"…"]) {
        ellipsis = YES;
        text = [text substringToIndex:text.length - 1];
    } else if ([text hasSuffix:@"..."]) {
        ellipsis = YES;
        text = [text substringToIndex:text.length - 3];
    }
    if (!ellipsis) return nil;
    text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    hit = map[text];
    return hit ? [hit stringByAppendingString:@"…"] : nil;
}

#pragma mark - Strata: SideStore 界面文案兜底

// 实测：SideStore 的 storyboard 没有做本地化（storyboardc 直接放在 bundle 根，
// 没有 Base.lproj），UIKit 加载这样的 nib 时根本不会去查字符串表，
// 所以在 NSBundle 上做手脚对它是无效的——3.10.1 装机后整屏仍是英文就是这个原因。
//
// 因此在界面真正显示出来之后，按视图树把已知英文原文换成中文：
// 只在启动内置 SideStore 时开启，只认表里确切存在的句子，表里没有的一律不动。
static BOOL StrataSideStoreZhOn = NO;
static IMP StrataOriginalViewDidAppearIMP;

static void StrataLocalizeTextsInView(UIView *view, int depth);

static void StrataLocalizeTabBarItems(UITabBar *bar) {
    for (UITabBarItem *item in bar.items) {
        NSString *zh = StrataZhLookup(item.title);
        if (zh) item.title = zh;
    }
    [bar setNeedsLayout];
}

static void StrataLocalizeTextsInView(UIView *view, int depth) {
    if (!view || depth > 48) return;
    for (UIView *sub in [view.subviews copy]) {
        StrataLocalizeTextsInView(sub, depth + 1);
    }
    if ([view isKindOfClass:UILabel.class]) {
        UILabel *label = (UILabel *)view;
        NSString *zh = StrataZhLookup(label.text);
        if (zh) label.text = zh;
    } else if ([view isKindOfClass:UIButton.class]) {
        UIButton *button = (UIButton *)view;
        for (NSNumber *state in @[@(UIControlStateNormal), @(UIControlStateHighlighted),
                                  @(UIControlStateSelected), @(UIControlStateDisabled)]) {
            NSString *zh = StrataZhLookup([button titleForState:state.unsignedIntegerValue]);
            if (zh) [button setTitle:zh forState:state.unsignedIntegerValue];
        }
    } else if ([view isKindOfClass:UITextField.class]) {
        UITextField *field = (UITextField *)view;
        NSString *zh = StrataZhLookup(field.placeholder);
        if (zh) field.placeholder = zh;
    } else if ([view isKindOfClass:UISegmentedControl.class]) {
        UISegmentedControl *seg = (UISegmentedControl *)view;
        for (NSUInteger i = 0; i < seg.numberOfSegments; i++) {
            NSString *zh = StrataZhLookup([seg titleForSegmentAtIndex:i]);
            if (zh) [seg setTitle:zh forSegmentAtIndex:i];
        }
    } else if ([view isKindOfClass:UISearchBar.class]) {
        UISearchBar *search = (UISearchBar *)view;
        NSString *zh = StrataZhLookup(search.placeholder);
        if (zh) search.placeholder = zh;
    } else if ([view isKindOfClass:UITableViewCell.class]) {
        UITableViewCell *cell = (UITableViewCell *)view;
        NSString *zh = StrataZhLookup(cell.textLabel.text);
        if (zh) cell.textLabel.text = zh;
    } else if ([view isKindOfClass:UINavigationBar.class]) {
        UINavigationBar *bar = (UINavigationBar *)view;
        for (UINavigationItem *item in bar.items) {
            NSString *zh = StrataZhLookup(item.title);
            if (zh) item.title = zh;
            zh = StrataZhLookup(item.prompt);
            if (zh) item.prompt = zh;
            zh = StrataZhLookup(item.backBarButtonItem.title);
            if (zh) item.backBarButtonItem.title = zh;
        }
        [bar setNeedsLayout];
    } else if ([view isKindOfClass:UITabBar.class]) {
        StrataLocalizeTabBarItems((UITabBar *)view);
    }
}

static void StrataLocalizeSideStoreUI(void) {
    if (!StrataSideStoreZhOn) return;
    for (UIWindow *window in UIApplication.sharedApplication.windows) {
        StrataLocalizeTextsInView(window, 0);
    }
}

static void StrataLocalizeControllerChrome(UIViewController *vc) {
    NSString *zh = StrataZhLookup(vc.title);
    if (zh) vc.title = zh;
    zh = StrataZhLookup(vc.navigationItem.title);
    if (zh) vc.navigationItem.title = zh;
    zh = StrataZhLookup(vc.tabBarItem.title);
    if (zh) vc.tabBarItem.title = zh;
    zh = StrataZhLookup(vc.navigationItem.backBarButtonItem.title);
    if (zh) vc.navigationItem.backBarButtonItem.title = zh;
}

static void StrataScheduleLocalizePasses(void) {
    for (NSNumber *delay in @[@0.0, @0.15, @0.5, @1.2]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            StrataLocalizeSideStoreUI();
        });
    }
}

static void StrataVCViewDidAppear(UIViewController *self, SEL _cmd) {
    ((void (*)(id, SEL))StrataOriginalViewDidAppearIMP)(self, _cmd);
    if (!StrataSideStoreZhOn) return;
    StrataLocalizeControllerChrome(self);
    StrataScheduleLocalizePasses();
}

static void StrataInstallStoryboardZh(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        StrataSideStoreZhOn = YES;

        Method method = class_getInstanceMethod(NSBundle.class, @selector(localizedStringForKey:value:table:));
        if (method) {
            StrataOriginalLocalizedStringIMP = method_getImplementation(method);
            method_setImplementation(method, (IMP)StrataLocalizedStringForKey);
        }

        Method appear = class_getInstanceMethod(UIViewController.class, @selector(viewDidAppear:));
        if (appear) {
            StrataOriginalViewDidAppearIMP = method_getImplementation(appear);
            method_setImplementation(appear, (IMP)StrataVCViewDidAppear);
        }

        StrataScheduleLocalizePasses();
        StrataPluginLog(@"sidestore zh installed, %lu entries, viewDidAppear hooked %d",
                        (unsigned long)StrataStoryboardZhMap().count, appear != NULL);
    });
}

// 启动 3 秒后回看一次：插件的宿主判定、注册的模块、以及屏幕上到底有没有它的窗口。
static void StrataReportBuiltInPluginState(void) {
    StrataPluginLog(@"---- t+3s ----");
    Class hostClass = NSClassFromString(@"LCOrbitHost");
    StrataPluginLog(@"LCOrbitHost %@", hostClass ? @"present" : @"MISSING");
    if (hostClass) {
        StrataPluginLog(@"  isHostUI = %d", StrataClassBool(hostClass, @"isHostUI"));
        StrataPluginLog(@"  guestInfo = %@", StrataClassValue(hostClass, @"guestInfo"));
        StrataPluginLog(@"  guestIdentifier = %@", StrataClassValue(hostClass, @"guestIdentifier"));
        StrataPluginLog(@"  activeScene = %@", StrataClassValue(hostClass, @"activeScene"));
    }
    StrataPluginLog(@"LCFloatingMenuModule %@", NSClassFromString(@"LCFloatingMenuModule") ? @"present" : @"MISSING");
    Class coreClass = NSClassFromString(@"LCOrbitCore");
    if (coreClass) {
        id core = StrataClassValue(coreClass, @"sharedCore");
        NSArray *identifiers = core ? ((id(*)(id, SEL))objc_msgSend)(core, NSSelectorFromString(@"registeredModuleIdentifiers")) : nil;
        StrataPluginLog(@"  modules = %@", identifiers ?: @"(none)");
        for (NSString *identifier in identifiers) {
            SEL sel = NSSelectorFromString(@"isModuleEnabled:");
            BOOL enabled = core && [core respondsToSelector:sel] &&
                ((BOOL(*)(id, SEL, id))objc_msgSend)(core, sel, identifier);
            StrataPluginLog(@"    %@ enabled=%d", identifier, enabled);
        }
    } else {
        StrataPluginLog(@"  LCOrbitCore MISSING");
    }
    UIApplication *application = UIApplication.sharedApplication;
    for (UIScene *scene in application.connectedScenes) {
        StrataPluginLog(@"scene %@ activationState=%ld", NSStringFromClass(scene.class), (long)scene.activationState);
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            StrataPluginLog(@"  window %@ hidden=%d level=%.1f frame=%@",
                            NSStringFromClass(window.class), window.hidden, window.windowLevel,
                            NSStringFromCGRect(window.frame));
        }
    }
    NSString *doc = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject.path;
    NSString *runtimeLog = [doc stringByAppendingPathComponent:@"LCOrbit/logs/runtime.json"];
    NSData *data = [NSData dataWithContentsOfFile:runtimeLog];
    if (data.length) {
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (text.length > 1600) text = [text substringFromIndex:text.length - 1600];
        StrataPluginLog(@"runtime.json tail:\n%@", text);
    } else {
        StrataPluginLog(@"runtime.json 不存在（插件还没写过日志）");
    }
}

// 内置宿主插件：只有 LCGridLayout 还是独立 dylib（微珠/Orbit 已经编进 TweakLoader）。
// 必须在 LiveContainerSwiftUI 框架加载之后执行，插件的宿主检测（NSClassFromString(@"LCUtils")）
// 才找得到类。失败只记日志，不影响启动。
static void StrataLoadBuiltInHostPlugins(void) {
    [@"" writeToFile:StrataPluginLogPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
    StrataPluginLog(@"==== LiveContainer %@ (%@) ====",
                    lcMainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?",
                    lcMainBundle.infoDictionary[@"CFBundleVersion"] ?: @"?");
    StrataPluginLog(@"mainBundle = %@", NSBundle.mainBundle.bundlePath);
    StrataPluginLog(@"lcMainBundle = %@", lcMainBundle.bundlePath);
    StrataPluginLog(@"LCLoadTweaksToSelf raw=%@ isSideStore=%d isLiveProcess=%d",
                    [lcUserDefaults objectForKey:@"LCLoadTweaksToSelf"], isSideStore, isLiveProcess);
    StrataPluginLog(@"guestAppInfo = %@", guestAppInfo ? @"set" : @"nil");

    // 微珠编在 TweakLoader 里，但只在访客（被注入的 App）进程启动。
    // 宿主这边永远不该看到 LCOrbitCore：看到了就说明 LCLoadTweaksToSelf 又被打开了。
    BOOL orbitLoaded = NSClassFromString(@"LCOrbitCore") != nil;
    StrataPluginLog(@"FloatingMenu switch=%@  Orbit in host=%@（预期 NO，微珠只在 App 内显示）",
                    StrataBuiltInPluginEnabled(@"LCBuiltInFloatingMenuEnabled") ? @"on" : @"off",
                    orbitLoaded ? @"YES" : @"NO");

    NSString *frameworks = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks"];
    NSString *file = [frameworks stringByAppendingPathComponent:@"LCGridLayout.dylib"];
    if ([lcUserDefaults objectForKey:@"LCBuiltInGridLayoutEnabled"] != nil &&
        ![lcUserDefaults boolForKey:@"LCBuiltInGridLayoutEnabled"]) {
        StrataPluginLog(@"LCGridLayout 被设置关闭");
    } else if (![NSFileManager.defaultManager fileExistsAtPath:file]) {
        StrataPluginLog(@"LCGridLayout 缺失：%@", file);
    } else {
        NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:file error:nil];
        void *handle = dlopen(file.UTF8String, RTLD_LAZY);
        if (handle) {
            StrataPluginLog(@"LCGridLayout dlopen OK（%llu bytes）", attributes.fileSize);
        } else {
            const char *error = dlerror();
            StrataPluginLog(@"LCGridLayout dlopen 失败：%@", error ? [NSString stringWithUTF8String:error] : @"unknown");
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ StrataReportBuiltInPluginState(); });
}

static NSString* invokeAppMain(NSString *selectedApp, NSString *selectedContainer, int argc, char *argv[]) {
    NSString *appError = nil;
    if([[lcUserDefaults objectForKey:@"LCWaitForDebugger"] boolValue]) {
        sleep(100);
    }
    // Built-in JIT: the helper process is still mounting the developer disk image and
    // attaching, which takes far longer than the 1s window below. The flag lives in the
    // app group because this code runs inside LiveProcess.appex, where the standard
    // defaults belong to the extension's own domain.
    BOOL builtInJITRequested = [lcSharedDefaults objectForKey:@"LCBuiltInJITWait"] != nil;
    if (builtInJITRequested) {
        NSDate *builtInJITDeadline = [NSDate dateWithTimeIntervalSinceNow:240];
        while (!checkJITEnabled() && [lcSharedDefaults objectForKey:@"LCBuiltInJITWait"] && [builtInJITDeadline timeIntervalSinceNow] > 0) {
            usleep(100 * 1000);
        }
        [lcSharedDefaults removeObjectForKey:@"LCBuiltInJITWait"];
        if (!checkJITEnabled()) {
            return @"Built-in JIT did not attach. Check the pairing file, LocalDevVPN and Wi-Fi, then try again.";
        }
    }
    if (!LCSharedUtils.certificatePassword && !isSideStore) {
#if !TARGET_OS_SIMULATOR
        if(@available(iOS 26.0 ,*))  {
            // iOS 26 removed script-less JIT, but a guest running in its own process can
            // still hold a real debugger session from the built-in helper, so the JITLess
            // requirement only applies when nothing is going to attach.
            if (!builtInJITRequested && !checkJITEnabled()) {
                return @"JITLess mode is required since iOS 26. Please set it up in settings. \nPlease go to LiveContainer settings -> tap \"Import Certificate\" (SideStore and AltStore can both hand it over)";
            }
        }
#endif
        // First of all, let's check if we have JIT
        for (int i = 0; i < 10 && !checkJITEnabled(); i++) {
            usleep(1000*100);
        }
        if (!checkJITEnabled()) {
            appError = @"JIT was not enabled. If you want to use LiveContainer without JIT, setup JITLess mode in settings.";
            return appError;
        }
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
    
    NSURL *appGroupFolder = nil;
    
    NSString *bundlePath = 0;
    if(!isSideStore) {
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", docPath, selectedApp];
    } else if (isLiveProcess) {
        bundlePath = [[NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    } else {
        bundlePath = [[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    }
    

    guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];

    // not found locally, let's look for the app in shared folder
    if(!guestAppInfo) {
        NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
        appGroupFolder = [appGroupPath URLByAppendingPathComponent:@"LiveContainer"];
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selectedApp];
        guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];
        isSharedBundle = true;
    }
    
    if(!guestAppInfo) {
        return @"App bundle not found! Unable to read LCAppInfo.plist.";
    }
    
    if([guestAppInfo[@"doUseLCBundleId"] boolValue] ) {
        NSMutableDictionary* infoPlist = [NSMutableDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath]];
        CFErrorRef error = NULL;
        void* taskSelf = SecTaskCreateFromSelf(NULL);
        CFTypeRef value = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("application-identifier"), &error);
        CFRelease(taskSelf);
        if (value) {
            NSString *entStr = (__bridge NSString *)value;
            CFRelease(value);
            NSRange dotRange = [entStr rangeOfString:@"."];
            if (dotRange.location != NSNotFound) {
                NSString *expectedBundleId = [entStr substringFromIndex:dotRange.location + 1];
                if(![infoPlist[@"CFBundleIdentifier"] isEqualToString:expectedBundleId]) {
                    infoPlist[@"CFBundleIdentifier"] = expectedBundleId;
                    [infoPlist writeBinToFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath] atomically:YES];
                }
            }
        }
    }
    
    NSBundle *appBundle = [[NSBundle alloc] initWithPathForMainBundle:bundlePath];
    
    if(!appBundle) {
        return @"App not found";
    }
    
    // find container in Info.plist
    NSString* dataUUID = selectedContainer;
    if(!dataUUID) {
        dataUUID = guestAppInfo[@"LCDataUUID"];
    }

    if(dataUUID == nil) {
        return @"Container not found!";
    }
    
    if(isLiveProcess && !isSideStore) {
        lcAppUrlScheme = [lcUserDefaults stringForKey:@"hostUrlScheme"];
        [lcUserDefaults removeObjectForKey:@"hostUrlScheme"];
    }
    
    NSError *error;

    // Setup tweak loader
    NSString *tweakFolder = nil;
    if (isSharedBundle) {
        tweakFolder = [appGroupFolder.path  stringByAppendingPathComponent:@"Tweaks"];
    } else {
        tweakFolder = [docPath stringByAppendingPathComponent:@"Tweaks"];
    }
    setenv("LC_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);

    // Update TweakLoader symlink
    NSString *tweakLoaderPath = [tweakFolder stringByAppendingPathComponent:@"TweakLoader.dylib"];
    if (![fm fileExistsAtPath:tweakLoaderPath]) {
        remove(tweakLoaderPath.UTF8String);
        NSString *bundlePath = NSBundle.mainBundle.bundlePath;
        if([bundlePath hasSuffix:@"PlugIns/LiveProcess.appex"]) {
            // traverse back to LiveContainer.app
            bundlePath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        }
        NSString *target = [bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"];
        symlink(target.UTF8String, tweakLoaderPath.UTF8String);
    }

    // If JIT is enabled, bypass library validation so we can load arbitrary binaries
    bool isJitEnabled = checkJITEnabled();
    if (isJitEnabled) {
        init_bypassDyldLibValidation();
    }

    // Locate dyld image name address
    const char **path = _CFGetProcessPath();
    const char *oldPath = *path;
    
    // Overwrite @executable_path
    const char *appExecPath = appBundle.executablePath.fileSystemRepresentation;
    *path = appExecPath;
    overwriteExecPath(appExecPath);
    
    // Overwrite NSUserDefaults
    if([guestAppInfo[@"doUseLCBundleId"] boolValue]) {
        lcGuestAppId = guestAppInfo[@"LCOrignalBundleIdentifier"];
    } else {
        lcGuestAppId = appBundle.bundleIdentifier;
        
    }

    // Overwrite home and tmp path
    NSString *newHomePath = nil;
    NSArray<NSDictionary*>* containers = guestAppInfo[@"LCContainers"];
    NSURL* bookmarkURL = nil;

    // see if the container contains a bookmark. if so, resolve it and report error upon failure.
    if(containers && [containers isKindOfClass:NSArray.class]) {
        for(NSDictionary* container in containers){
            if(![container isKindOfClass:NSDictionary.class]) {
                continue;
            }
            if([container[@"folderName"] isEqualToString:dataUUID]) {
                NSData* bookmarkData = container[@"bookmarkData"];
                if(bookmarkData && [bookmarkData isKindOfClass:NSData.class]) {
                    // we will be killed by watchdog before timedout, so we set this error beforehand.
                    [lcUserDefaults setObject:@"Bookmark resolution timed out. Is the data storage offline?" forKey:@"error"];
                    NSError* err = nil;
                    BOOL isStale = false;
                    bookmarkURL = [NSURL URLByResolvingBookmarkData:bookmarkData options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&err];
                    bool access = [bookmarkURL startAccessingSecurityScopedResource];
                    if(!bookmarkURL || !access) {
                        return [@"Bookmark resolution failed or unable to access the container. You might need to readd the data storage. %@" stringByAppendingString:err.localizedDescription];
                    }
                    [lcUserDefaults removeObjectForKey:@"error"];
                }
                break;
            }
        }
    }
    
    if(isSideStore) {
        if(isLiveProcess) {
            newHomePath = [lcUserDefaults stringForKey:@"specifiedSideStoreContainerPath"];;
            [lcUserDefaults removeObjectForKey:@"specifiedSideStoreContainerPath"];
        } else {
            newHomePath = [docPath stringByAppendingPathComponent:@"SideStore"];
        }
    } else if (bookmarkURL) {
        newHomePath = bookmarkURL.path;
    } else if(isSharedBundle) {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", appGroupFolder.path, dataUUID];
        
    } else {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", docPath, dataUUID];
    }
    
    
    NSString *newTmpPath = [newHomePath stringByAppendingPathComponent:@"tmp"];
    remove(newTmpPath.UTF8String);
    symlink(getenv("TMPDIR"), newTmpPath.UTF8String);
    
    if([guestAppInfo[@"doSymlinkInbox"] boolValue]) {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSString* inboxPath = [newHomePath stringByAppendingPathComponent:@"Inbox"];
        
        if (![fm fileExistsAtPath:inboxPath]) {
            [fm createDirectoryAtPath:inboxPath withIntermediateDirectories:YES attributes:nil error:&error];
        }
        if([fm fileExistsAtPath:inboxSymlinkPath]) {
            NSString* fileType = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error][NSFileType];
            if(fileType == NSFileTypeDirectory) {
                NSArray* contents = [fm contentsOfDirectoryAtPath:inboxSymlinkPath error:&error];
                for(NSString* content in contents) {
                    [fm moveItemAtPath:[inboxSymlinkPath stringByAppendingPathComponent:content] toPath:[inboxPath stringByAppendingPathComponent:content] error:&error];
                }
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }
        

        symlink(inboxPath.UTF8String, inboxSymlinkPath.UTF8String);
    } else {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSDictionary* targetAttribute = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error];
        if(targetAttribute) {
            if(targetAttribute[NSFileType] == NSFileTypeSymbolicLink) {
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }

    }
    
    setenv("CFFIXED_USER_HOME", newHomePath.UTF8String, 1);
    setenv("HOME", newHomePath.UTF8String, 1);
    // we don't change TMP's env in case some apps clear cache by directly deleting the tmp folder,
    // which if symlinked, the new tmp cannot be recreated (#1040, #1125) or the app may camplain about the tmp folder being a symlimk (#884)

    // Setup directories
    NSArray *dirList = @[@"Library/Caches", @"Library/Cookies", @"Documents", @"SystemData"];
    for (NSString *dir in dirList) {
        NSString *dirPath = [newHomePath stringByAppendingPathComponent:dir];
        [fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:nil];
    }
    
    NSString* containerInfoPath = [newHomePath stringByAppendingPathComponent:@"LCContainerInfo.plist"];
    guestContainerInfo = [NSDictionary dictionaryWithContentsOfFile:containerInfoPath];
    
    [LCSharedUtils setContainerUsingByLC:lcAppUrlScheme folderName:dataUUID auditToken:0];

    // Overwrite NSBundle
    overwriteMainNSBundle(appBundle);

    // Overwrite CFBundle
    overwriteMainCFBundle();

    // Overwrite executable info
    if(!appBundle.executablePath) {
        return @"App's executable path not found. Please try force re-signing or reinstalling this app.";
    }

    NSMutableArray<NSString *> *objcArgv = NSProcessInfo.processInfo.arguments.mutableCopy;
    objcArgv[0] = appBundle.executablePath;
    [NSProcessInfo.processInfo performSelector:@selector(setArguments:) withObject:objcArgv];
    NSProcessInfo.processInfo.processName = appBundle.infoDictionary[@"CFBundleExecutable"];
    *_CFGetProgname() = NSProcessInfo.processInfo.processName.UTF8String;
    Class swiftNSProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
    if(swiftNSProcessInfo) {
        // Swizzle the arguments method to return the ObjC arguments
        SEL selector = @selector(arguments);
        method_setImplementation(class_getInstanceMethod(swiftNSProcessInfo, selector), class_getMethodImplementation(NSProcessInfo.class, selector));
    }
    
    // hook NSUserDefault before running libraries' initializers
    NUDGuestHooksInit();
    if ([guestAppInfo[@"helperProcessesSupport"] boolValue]) {
        NSExtensionGuestHooksInit(appBundle.bundleURL, [NSURL fileURLWithPath:newHomePath isDirectory:YES]);
    }
    if(!isSideStore) {
        SecItemGuestHooksInit();
        NSFMGuestHooksInit();
        initDead10ccFix();
    }
    if(isLiveProcess) {
        NSURLSCGuestHooksInit();
    }
    // ignore setting handler from guest app
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, NSSetUncaughtExceptionHandler, hook_do_nothing, nil);
    
    BOOL hookDlopen = !isSideStore && !isSharedBundle && LCSharedUtils.certificatePassword && isLiveProcess;
    DyldHooksInit([guestAppInfo[@"hideLiveContainer"] boolValue], hookDlopen, [guestAppInfo[@"spoofSDKVersion"] unsignedIntValue]);
    
    if([guestContainerInfo[@"spoofIdentifierForVendor"] boolValue]) {
        NSString* idForVendorStr = guestContainerInfo[@"spoofedIdentifierForVendor"];
        if([idForVendorStr isKindOfClass:NSString.class]) {
            NSUUID* idForVendorUUID = [[NSUUID UUID] initWithUUIDString:idForVendorStr];
            if(idForVendorUUID) {
                IDFVHookInit(idForVendorUUID);
            }
        }
    }
    
    bool is32bit = [guestAppInfo[@"is32bit"] boolValue];
    if(is32bit) {
        [lcUserDefaults removeObjectForKey:@"LC32BitTranslationLayerLogFile"];
        if (!isJitEnabled) {
            return @"JIT is required to run 32-bit apps.";
        }
        
        NSString *selected32BitLayer = guestAppInfo[@"selected32BitEmulator"] ?: [lcSharedDefaults stringForKey:@"LCSelected32BitEmulator"];
        if(selected32BitLayer.length == 0) {
            appError = @"No 32-bit emulator selected";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        NSBundle *selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", docPath, selected32BitLayer]];
        if(!selected32bitLayerBundle) {
            selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selected32BitLayer]];
        }
        if(!selected32bitLayerBundle) {
            appError = @"The specified 32-bit emulator app is not found";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        // maybe need to save selected32bitLayerBundle to static variable?
        appExecPath = strdup(selected32bitLayerBundle.executablePath.UTF8String);
        overwriteExecPath(appExecPath);
    }
    if(![guestAppInfo[@"dontInjectTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
    }
    
    // Preload executable to bypass RT_NOLOAD
    appMainImageIndex = _dyld_image_count();
    __block void *appHandle = 0;
    void (^dlopenBlock)(void) = ^{
        appHandle = dlopen_nolock(appExecPath, RTLD_LAZY|RTLD_GLOBAL|RTLD_FIRST);
    };
    
    BOOL is27up = false;
    if(@available(iOS 27, *)) { is27up = true; }
    if(is27up && [guestAppInfo[@"segCountMismatch"] boolValue]) {
        bypass_seg_count_check(dlopenBlock);
    } else {
        dlopenBlock();
    }

    appExecutableHandle = appHandle;
    const char *dlerr = dlerror();
    
    if (!appHandle || (uint64_t)appHandle > 0xf00000000000) {
        if (dlerr) {
            appError = @(dlerr);
        } else {
            appError = @"dlopen: an unknown error occurred";
        }
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }
    
    if([guestAppInfo[@"dontInjectTweakLoader"] boolValue] && ![guestAppInfo[@"dontLoadTweakLoader"] boolValue]) {
        tweakLoaderLoaded = true;
        if([guestAppInfo[@"hideLiveContainer"] boolValue]) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
        } else {
            dlopen("@loader_path/../TweakLoader.dylib", RTLD_LAZY|RTLD_GLOBAL);
        }
    }
    
    if(isSideStore) {
        tweakLoaderLoaded = true;
        dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
    }
    
    if(sideStoreExist) {
        if (!isLiveProcess && (isSideStore || ![guestAppInfo[@"dontInjectTweakLoader"] boolValue])) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        } else if (isLiveProcess && isSideStore) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        }
    }
    
    // Fix dynamic properties of some apps
    [NSUserDefaults performSelector:@selector(initialize)];

    // Attempt to load the bundle. 32-bit bundle will always fail because of 32-bit main executable, so ignore it
    if (!is32bit && ![appBundle loadAndReturnError:&error]) {
        appError = error.localizedDescription;
        NSLog(@"[LCBootstrap] loading bundle failed: %@", error);
        *path = oldPath;
        return appError;
    }
    NSLog(@"[LCBootstrap] loaded bundle");

    // Find main()
    appMain = getAppEntryPoint(appHandle);
    if (!appMain) {
        appError = @"Could not find the main entry point";
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }

    // Go!
    NSLog(@"[LCBootstrap] jumping to main %p", appMain);
    int ret;
    if(!is32bit) {
        argv[0] = (char *)appExecPath;
        ret = appMain(argc, argv, environ);
    } else {
        char *argv32[] = {(char*)appExecPath, (char*)*path, NULL};
        ret = appMain(sizeof(argv32)/sizeof(*argv32) - 1, argv32, environ);
    }
    return [NSString stringWithFormat:@"App returned from its main function with code %d.", ret];
}

static void exceptionHandler(NSException *exception) {
    NSString *error = [NSString stringWithFormat:@"%@\nCall stack: %@", exception.reason, exception.callStackSymbols];
    if(isLiveProcess) {
        NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
        [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: error}]];
    } else {
        [lcUserDefaults setObject:error forKey:@"error"];
    }
}

#pragma mark - 损坏残留插件隔离

// 旧版把微珠 / 图标网格的 dylib 写到 Documents/Tweaks（宿主）与
// AppGroup/LiveContainer/Tweaks（访客共享）。下载中断时留下的文件有两种坏法：
//   a) 数据没下完 —— "segment '__LINKEDIT' ... extends beyond end of file"
//   b) 字符串表没下完 —— "LINKEDIT content 'symbol strings' extends beyond end of segment"
// dyld 两种都拒绝加载，TweakLoader 把所有失败项汇总成「Failed to load tweaks」弹窗，
// 每次启动都弹，挡住界面。
// 微珠对应的功能（悬浮菜单）在本版本已经整块移除，同名文件一定是旧版下载残留；
// 图标网格这边不同：用户会自己装 LCGridLayout 插件，所以只清理确实损坏的那份。
// 处理方式都是移出 Tweaks 目录、放到同级的 LCRemovedTweaks 里（加 .disabled 后缀）：
//   - 模块（Tweaks）页面回到上游原样，只列用户自己的插件；
//   - TweakLoader 是上游原样，扫不到这些文件，不会再弹「Failed to load tweaks」。
// 只移动不删除，想要找回可以去 LCRemovedTweaks 里取；完整性判定结果只写日志备查。

static BOOL LCFileRangeExceedsLength(NSUInteger length, uint64_t offset, uint64_t size) {
    if (size == 0) {
        return NO;
    }
    if (offset > (uint64_t)length) {
        return YES;
    }
    return (offset + size) > (uint64_t)length;
}

// 只判定「确定被截断」的情况；无法识别的格式一律返回 NO，绝不误伤正常文件。
static BOOL LCMachODataIsTruncated(NSData *data) {
    NSUInteger length = data.length;
    if (length < 28) {
        return NO;
    }
    const uint8_t *base = (const uint8_t *)data.bytes;
    uint32_t magic = *(const uint32_t *)base;
    uint32_t magicBE = OSSwapInt32(magic);

    if (magicBE == FAT_MAGIC || magicBE == FAT_MAGIC_64) {
        BOOL is64 = (magicBE == FAT_MAGIC_64);
        uint32_t nfat = OSSwapBigToHostInt32(*(const uint32_t *)(base + 4));
        if (nfat == 0 || nfat > 64) {
            return NO;
        }
        NSUInteger per = is64 ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
        if (LCFileRangeExceedsLength(length, 8, (uint64_t)nfat * per)) {
            return YES;
        }
        for (uint32_t i = 0; i < nfat; i++) {
            const uint8_t *entry = base + 8 + (NSUInteger)i * per;
            uint64_t offset = 0;
            uint64_t size = 0;
            if (is64) {
                struct fat_arch_64 arch;
                memcpy(&arch, entry, sizeof(arch));
                offset = OSSwapBigToHostInt64(arch.offset);
                size = OSSwapBigToHostInt64(arch.size);
            } else {
                struct fat_arch arch;
                memcpy(&arch, entry, sizeof(arch));
                offset = OSSwapBigToHostInt32(arch.offset);
                size = OSSwapBigToHostInt32(arch.size);
            }
            if (LCFileRangeExceedsLength(length, offset, size)) {
                return YES;
            }
        }
        return NO;
    }

    BOOL is64 = (magic == MH_MAGIC_64);
    BOOL is32 = (magic == MH_MAGIC);
    if (!is64 && !is32) {
        return NO;
    }
    uint32_t ncmds = *(const uint32_t *)(base + 16);
    uint32_t sizeofcmds = *(const uint32_t *)(base + 20);
    uint64_t headerSize = is64 ? sizeof(struct mach_header_64) : sizeof(struct mach_header);
    if (LCFileRangeExceedsLength(length, headerSize, sizeofcmds)) {
        return YES;
    }
    uint64_t cursor = headerSize;
    for (uint32_t i = 0; i < ncmds; i++) {
        if (cursor + 8 > (uint64_t)length) {
            return YES;
        }
        uint32_t cmd = *(const uint32_t *)(base + cursor);
        uint32_t cmdsize = *(const uint32_t *)(base + cursor + 4);
        if (cmdsize < 8 || cursor + cmdsize > (uint64_t)length) {
            return YES;
        }
        if (is64 && cmd == LC_SEGMENT_64 && cmdsize >= sizeof(struct segment_command_64)) {
            struct segment_command_64 seg;
            memcpy(&seg, base + cursor, sizeof(seg));
            if (LCFileRangeExceedsLength(length, seg.fileoff, seg.filesize)) {
                return YES;
            }
        } else if (is32 && cmd == LC_SEGMENT && cmdsize >= sizeof(struct segment_command)) {
            struct segment_command seg;
            memcpy(&seg, base + cursor, sizeof(seg));
            if (LCFileRangeExceedsLength(length, seg.fileoff, seg.filesize)) {
                return YES;
            }
        }
        cursor += cmdsize;
    }
    return NO;
}

// 微珠：功能已整块移除，同名文件一定是旧版残留，直接移走。
static BOOL LCIsFloatingMenuLeftoverName(NSString *name) {
    return [name.lowercaseString isEqualToString:@"lcfloatingmenu.dylib"];
}

// 图标网格：用户可能自己装了 LCGridLayout 插件（Kan9e 那版），健康文件必须保留；
// 只有确实是坏文件的才移走，判定放在调用处（LCMachODataIsTruncated）。
static BOOL LCIsGridLayoutTweakName(NSString *name) {
    NSString *lower = name.lowercaseString;
    return [lower hasPrefix:@"lcgridlayout"] && [lower hasSuffix:@".dylib"];
}

// 返回移出成功的数量。微珠残留无条件移走；图标网格只在文件损坏时移走。
static NSUInteger LCQuarantineBlockedTweakLeftovers(NSString *folder) {
    if (folder.length == 0) {
        return 0;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:folder isDirectory:&isDir] || !isDir) {
        return 0;
    }
    NSString *removedFolder = [[folder stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"LCRemovedTweaks"];
    NSUInteger moved = 0;
    for (NSString *name in [fm contentsOfDirectoryAtPath:folder error:nil]) {
        BOOL floatingMenu = LCIsFloatingMenuLeftoverName(name);
        BOOL gridLayout = LCIsGridLayoutTweakName(name);
        if (!floatingMenu && !gridLayout) {
            continue;
        }
        NSString *path = [folder stringByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:nil];
        BOOL truncated = data ? LCMachODataIsTruncated(data) : NO;
        NSUInteger size = data.length;
        data = nil; // 解除映射后再移动
        // 图标网格是用户自己装的插件，只清理确定损坏的文件，健康的原样保留。
        if (gridLayout && !truncated) {
            continue;
        }
        NSString *targetName = [name hasSuffix:@".disabled"] ? name : [name stringByAppendingString:@".disabled"];
        NSString *targetPath = [removedFolder stringByAppendingPathComponent:targetName];
        NSError *error = nil;
        if (![fm createDirectoryAtPath:removedFolder withIntermediateDirectories:YES attributes:nil error:&error]) {
            StrataPluginLog(@"quarantine failed %@: %@", name, error.localizedDescription);
            continue;
        }
        if ([fm fileExistsAtPath:targetPath]) {
            [fm removeItemAtPath:targetPath error:nil];
        }
        if ([fm moveItemAtPath:path toPath:targetPath error:&error]) {
            moved++;
            NSLog(@"[LC] moved removed built-in tweak %@ (%lu bytes, truncated=%d) out of %@", name, (unsigned long)size, truncated, folder.lastPathComponent);
            StrataPluginLog(@"removed leftover %@ (%lu bytes, 段越界=%d) -> %@", name, (unsigned long)size, truncated, targetPath);
        } else {
            StrataPluginLog(@"quarantine failed %@: %@", name, error.localizedDescription);
        }
    }
    return moved;
}

int LiveContainerMain(int argc, char *argv[]) {
    lcMainBundle = [NSBundle mainBundle];
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    
    lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    lcAppUrlScheme = NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"][0][@"CFBundleURLSchemes"][0];
    lcAppGroupPath = [[NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[NSClassFromString(@"LCSharedUtils") appGroupID]] path];
    isLiveProcess = [lcAppUrlScheme isEqualToString:@"liveprocess"];
    setenv("LC_HOME_PATH", getenv("HOME"), 0);

    NSString *selectedApp = [lcUserDefaults stringForKey:@"selected"];
    NSString *selectedContainer = [lcUserDefaults stringForKey:@"selectedContainer"];
    NSString *launchUrl = nil;
    do {
        if(selectedApp) {
            launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
            break;
        }
        // check launch task in shared defaults
        NSString* scheemFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionScheme"];
        if(![scheemFromLaunchExtension isEqualToString:lcAppUrlScheme]) break;
        NSString* selectedAppFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionBundleID"];
        if(!selectedAppFromLaunchExtension) break;
        NSDate* launchDate = [lcSharedDefaults objectForKey:@"LCLaunchExtensionLaunchDate"];
        NSTimeInterval secondsSinceDate = [launchDate timeIntervalSinceNow];
        if (secondsSinceDate >= 0 || secondsSinceDate < -3.0) break;
        
        selectedApp = selectedAppFromLaunchExtension;
        selectedContainer = [lcSharedDefaults stringForKey:@"LCLaunchExtensionContainerName"];
        launchUrl = [lcSharedDefaults stringForKey:@"LCLaunchExtensionLaunchURL"];
        
        [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionBundleID"];
        if (selectedContainer) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionContainerName"];
        if (launchUrl) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionLaunchURL"];
    } while (0);
    
    NSString* lastLaunchDataUUID;
    if(!isLiveProcess) {
        lastLaunchDataUUID = [lcUserDefaults objectForKey:@"lastLaunchDataUUID"];
    } else {
        lastLaunchDataUUID = selectedContainer;
    }
    
    // we put all files in app group after fixing 0xdead10cc. This call is here in case user upgraded lc with app's data in private Library/SharedDocuments
    [LCSharedUtils moveSharedAppFolderBack];
    
    if(lastLaunchDataUUID) {
        NSString* lastLaunchType = [lcUserDefaults objectForKey:@"lastLaunchType"];
        NSString* preferencesTo;
        if([lastLaunchType isEqualToString:@"Shared"]) {
            preferencesTo = [LCSharedUtils.appGroupPath.path stringByAppendingPathComponent:[NSString stringWithFormat:@"LiveContainer/Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        } else {
            NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
            preferencesTo = [docPath stringByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        }
        // recover preferences
        // this is not needed anymore, it's here for backward competability
        [LCSharedUtils dumpPreferenceToPath:preferencesTo dataUUID:lastLaunchDataUUID];
        if(!isLiveProcess) {
            [lcUserDefaults removeObjectForKey:@"lastLaunchDataUUID"];
            [lcUserDefaults removeObjectForKey:@"lastLaunchType"];
        }
    }
    // in case some weird apps remove the tmp folder
    [NSFileManager.defaultManager createDirectoryAtPath:@(getenv("TMPDIR")) withIntermediateDirectories:YES attributes:nil error:nil];
    
    if([selectedApp isEqualToString:@"ui"]) {
        selectedApp = nil;
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
    }
    
    if(isLiveProcess) {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreApp.framework"]];
    } else {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"]];
    }

    // LCOpenSideStore 是遗留的粘性开关：老的浮动菜单可能把它永久打开，
    // 结果宿主每次启动都直奔 SideStore。按「一次性请求」处理——本次生效，
    // 立刻清掉，启动目标由 selected=builtinSideStore 与一次性请求共同决定。
    BOOL legacySideStoreRequest = [lcUserDefaults boolForKey:@"LCOpenSideStore"];
    if (legacySideStoreRequest) {
        [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
        NSLog(@"[LCBootstrap] Consumed one-shot LCOpenSideStore request");
    }
    if(sideStoreExist && (legacySideStoreRequest || [selectedApp isEqualToString:@"builtinSideStore"])) {
        isSideStore = true;
        // 必须在 SideStore 的 storyboard 加载之前装好，否则首页还是英文。
        StrataInstallStoryboardZh();
    }
    
    if(selectedApp && !isSideStore && !selectedContainer) {
        selectedContainer = [LCSharedUtils findDefaultContainerWithBundleId:selectedApp];
    }
    NSString* runningLC = [LCSharedUtils getContainerUsingLCSchemeWithFolderName:selectedContainer];
    // if another instance is running, we just switch to that one, these should be called after uiapplication initialized
    // however if the running lc is liveprocess and current lc is livecontainer1 we just continue
    if(selectedApp && runningLC) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        
        if([runningLC hasSuffix:@"liveprocess"]) {
            runningLC = runningLC.stringByDeletingPathExtension;
        }
        
        NSString* selectedAppBackUp = selectedApp;
        selectedApp = nil;
        dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC));
        dispatch_after(delay, dispatch_get_main_queue(), ^{
            // Base64 encode the data
            NSString* urlStr;
            if(selectedContainer) {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@&container-folder-name=%@", runningLC, selectedAppBackUp, selectedContainer];
            } else {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@", runningLC, selectedAppBackUp];
            }
            
            NSURL* url = [NSURL URLWithString:urlStr];
            if([[NSClassFromString(@"UIApplication") sharedApplication] canOpenURL:url]){
                [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];
                
                NSString *launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
                // also pass url scheme to another lc
                if(launchUrl) {
                    [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];

                    // Base64 encode the data
                    NSData *data = [launchUrl dataUsingEncoding:NSUTF8StringEncoding];
                    NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
                    
                    NSString* finalUrl = [NSString stringWithFormat:@"%@://open-url?url=%@", runningLC, encodedUrl];
                    NSURL* url = [NSURL URLWithString: finalUrl];
                    
                    [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];

                }
            }
        });

    }
    NSSetUncaughtExceptionHandler(&exceptionHandler);
    if (selectedApp || isSideStore) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        if(launchUrl) {
            lcLaunchURL = launchUrl;
            [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];
        }
        NSString *appError = invokeAppMain(selectedApp, selectedContainer, argc, argv);
        if (appError) {
            if(isLiveProcess) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
                    [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: appError}]];
                    exit(1);
                });
                // spin and wait for iOS to terminate
                CFRunLoopRun();
            } else {
                [lcUserDefaults setObject:appError forKey:@"error"];
                // potentially unrecovable state, exit now
                return 1;
            }
        }
    }
    
    if(isLiveProcess) {
        NSLog(@"LiveProcess should not launch lcui!");
        return 0;
    }
    
    // put back cookies
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *libraryURL = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;;
    NSURL *cookies2URL = [libraryURL URLByAppendingPathComponent:@"Cookies2"];
    
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:cookies2URL.path isDirectory:&isDir] && isDir) {
        NSError *error = nil;
        NSURL *cookiesURL  = [libraryURL URLByAppendingPathComponent:@"Cookies"];
        // Remove old Caches folder if exists
        if ([fm fileExistsAtPath:cookiesURL.path]) {
            if ([fm removeItemAtURL:cookiesURL error:&error]) {
                [fm moveItemAtURL:cookies2URL toURL:cookiesURL error:&error];
            } else{
                NSLog(@"Failed to remove old Cookies folder: %@", error);
            }
        }
    }
    
    void *LiveContainerSwiftUIHandle = dlopen("@executable_path/Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI", RTLD_LAZY);
    NSCAssert(LiveContainerSwiftUIHandle, @"%s", dlerror());
    
    if(sideStoreExist) {
        void* sideStoreHandle = dlopen("@executable_path/Frameworks/SideStoreSupport.framework/SideStoreSupport", RTLD_LAZY);
    }

    // 把微珠 / 图标网格的残留 dylib 移出 Tweaks 目录（按名字，不看是否损坏）：
    // 宿主 Documents/Tweaks 与 AppGroup 共享目录各扫一次，目的目录是同级的 LCRemovedTweaks。
    // 这两个功能已整块移除，文件留在列表里只会让人以为「模块都关了」，还会让 TweakLoader 弹错。
    {
        NSString *hostDoc = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject.path;
        NSUInteger removed = LCQuarantineBlockedTweakLeftovers([hostDoc stringByAppendingPathComponent:@"Tweaks"]);
        if (lcAppGroupPath.length > 0) {
            removed += LCQuarantineBlockedTweakLeftovers([lcAppGroupPath stringByAppendingPathComponent:@"LiveContainer/Tweaks"]);
        }
        if (removed > 0) {
            NSLog(@"[LC] moved %lu removed built-in tweak leftover(s) out of Tweaks", (unsigned long)removed);
        }
    }

    // 微珠和 Orbit 编在 TweakLoader.dylib 里（和 v19 一致），但只在访客进程里启动。
    // 3.9.7 曾经为了让微珠在 LC 自己界面上也出现，替用户写了 LCLoadTweaksToSelf=YES，
    // 把 TweakLoader 硬拉进宿主——而 Orbit 的宿主分支是 4.0 宿主才配得上的，结果是
    // 点开就闪退。这里做一次性回收，之后宿主回到原生行为（用户自己开开关才加载）。
    // 3.9.7 为了让微珠在 LC 自己界面上也出现，替用户写过 LCLoadTweaksToSelf=YES，
    // 于是宿主启动就 dlopen TweakLoader —— 里面那套 Orbit 的宿主分支在 3.9 宿主上
    // 会启动即崩。3.9.8 起不再写这个键；这里只做一次性清理，之后尊重用户自己的选择
    // （LC 的开发者选项里本来就有这个开关）。
    if (![lcUserDefaults boolForKey:@"LCStrataHostTweakMigration"]) {
        [lcUserDefaults setBool:YES forKey:@"LCStrataHostTweakMigration"];
        if ([lcUserDefaults boolForKey:@"LCLoadTweaksToSelf"]) {
            [lcUserDefaults setBool:NO forKey:@"LCLoadTweaksToSelf"];
            StrataPluginLog(@"migrated LCLoadTweaksToSelf -> NO（一次性，撤销旧版宿主注入）");
        }
    }
    if ([lcUserDefaults boolForKey:@"LCLoadTweaksToSelf"]) {
        NSString *tweakFolder = nil;
        if (isSharedBundle) {
            NSURL *appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
            tweakFolder = [appGroupPath.path stringByAppendingPathComponent:@"LiveContainer/Tweaks"];
        } else {
            NSString *docPath = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject.path;
            tweakFolder = [docPath stringByAppendingPathComponent:@"Tweaks"];
        }
        setenv("LC_GLOBAL_TWEAKS_FOLDER", tweakFolder.UTF8String, 1);
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
        extern void DyldHookLoadableIntoProcess(void);
        DyldHookLoadableIntoProcess();
#endif
        dlopen("@executable_path/Frameworks/TweakLoader.dylib", RTLD_LAZY);
    }

    

    StrataLoadBuiltInHostPlugins();

    int (*LiveContainerSwiftUIMain)(void) = dlsym(LiveContainerSwiftUIHandle, "main");
    return LiveContainerSwiftUIMain();

}

#ifdef DEBUG
int callAppMain(int argc, char *argv[], char *envp[]) {
    assert(appMain != NULL);
    __attribute__((musttail)) return appMain(argc, argv, envp);
}
#endif
