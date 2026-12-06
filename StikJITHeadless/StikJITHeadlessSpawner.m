//
//  StikJITHeadlessSpawner.m
//  LiveContainerShared
//
//  Event-driven (zero fixed sleep) helper launcher for Built-in StikJIT 2.0.1
//  plus real host entitlement / provisioning-profile / Mach memory / LocalDevVPN
//  diagnostics shared by LiveContainer and LiveContainerSwiftUI.
//

@import Foundation;
@import Security;
#import "../LiveContainer/FoundationPrivate.h"
#import "../LiveContainer/LCSharedUtils.h"
#import "../LiveContainer/utils.h"
#import <mach/mach.h>
#import <os/proc.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#import <net/if.h>
#import <sys/socket.h>
#import <sys/sysctl.h>
#import <poll.h>
#import <fcntl.h>
#import <errno.h>
#import <string.h>
#import <stdlib.h>

static NSString *const kLastJITDiagKey = @"LCUltimateLastJITDiagnostic";

static NSUserDefaults *LCSharedUserDefaults(void) {
    NSString *groupID = [LCSharedUtils appGroupID];
    if (groupID.length > 0 && ![groupID isEqualToString:@"Unknown"]) {
        NSUserDefaults *suite = [[NSUserDefaults alloc] initWithSuiteName:groupID];
        if (suite) return suite;
    }
    return NSUserDefaults.standardUserDefaults;
}

static BOOL LCHostHasEntitlement(CFStringRef key) {
#if TARGET_OS_SIMULATOR
    return YES;
#else
    void *task = SecTaskCreateFromSelf(NULL);
    if (!task) return NO;
    CFTypeRef value = SecTaskCopyValueForEntitlement(task, key, NULL);
    BOOL granted = NO;
    if (value) {
        if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
            granted = CFBooleanGetValue((CFBooleanRef)value);
        }
        CFRelease(value);
    }
    CFRelease(task);
    return granted;
#endif
}

static NSDictionary *LCReadProvisioningProfileEntitlements(NSString **profileStatusOut) {
    NSString *profilePath = [NSBundle.mainBundle pathForResource:@"embedded" ofType:@"mobileprovision"];
    if (!profilePath || ![NSFileManager.defaultManager fileExistsAtPath:profilePath]) {
        if (profileStatusOut) *profileStatusOut = @"missing";
        return @{};
    }
    NSData *rawData = [NSData dataWithContentsOfFile:profilePath];
    if (!rawData || rawData.length == 0) {
        if (profileStatusOut) *profileStatusOut = @"unreadable";
        return @{};
    }

    NSData *startMarker = [@"<plist" dataUsingEncoding:NSASCIIStringEncoding];
    NSData *endMarker = [@"</plist>" dataUsingEncoding:NSASCIIStringEncoding];
    NSRange startRange = [rawData rangeOfData:startMarker options:0 range:NSMakeRange(0, rawData.length)];
    if (startRange.location == NSNotFound) {
        if (profileStatusOut) *profileStatusOut = @"parse_failed";
        return @{};
    }
    NSRange endRange = [rawData rangeOfData:endMarker options:0 range:NSMakeRange(startRange.location, rawData.length - startRange.location)];
    if (endRange.location == NSNotFound) {
        if (profileStatusOut) *profileStatusOut = @"parse_failed";
        return @{};
    }
    NSUInteger xmlLen = (endRange.location + endRange.length) - startRange.location;
    NSData *xmlData = [rawData subdataWithRange:NSMakeRange(startRange.location, xmlLen)];
    NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:xmlData options:0 format:NULL error:nil];
    if (![plist isKindOfClass:NSDictionary.class]) {
        if (profileStatusOut) *profileStatusOut = @"parse_failed";
        return @{};
    }
    NSDictionary *ents = plist[@"Entitlements"];
    if ([ents isKindOfClass:NSDictionary.class]) {
        if (profileStatusOut) *profileStatusOut = @"present";
        return ents;
    }
    if (profileStatusOut) *profileStatusOut = @"no_entitlements_dict";
    return @{};
}

static BOOL LCTestLocalDevVPNLoopback(const uint32_t *utunAddrs, size_t addrCount, int timeoutMs, NSString **routeLocalIPOut) {
    if (!utunAddrs || addrCount == 0) return NO;

    int fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (fd < 0) return NO;

    BOOL ok = NO;
    do {
        struct sockaddr_in local = {0};
        local.sin_len = sizeof(struct sockaddr_in);
        local.sin_family = AF_INET;
        if (bind(fd, (struct sockaddr *)&local, sizeof(local)) != 0) break;

        socklen_t len = sizeof(local);
        if (getsockname(fd, (struct sockaddr *)&local, &len) != 0) break;

        // LocalDevVPN and L3 proxy loopbacks swap src/dst IPv4 addresses without changing ports.
        struct sockaddr_in peer = {0};
        peer.sin_len = sizeof(struct sockaddr_in);
        peer.sin_family = AF_INET;
        peer.sin_port = local.sin_port;
        if (inet_pton(AF_INET, "10.7.0.1", &peer.sin_addr) != 1) break;

        if (connect(fd, (struct sockaddr *)&peer, sizeof(peer)) != 0) break;

        len = sizeof(local);
        if (getsockname(fd, (struct sockaddr *)&local, &len) != 0) break;

        char routeBuf[INET_ADDRSTRLEN] = {0};
        if (inet_ntop(AF_INET, &local.sin_addr, routeBuf, sizeof(routeBuf)) && routeLocalIPOut) {
            *routeLocalIPOut = [NSString stringWithUTF8String:routeBuf];
        }

        BOOL routedThroughUtun = NO;
        for (size_t i = 0; i < addrCount; i++) {
            if (local.sin_addr.s_addr == utunAddrs[i]) {
                routedThroughUtun = YES;
                break;
            }
        }
        if (!routedThroughUtun) break;

        uint8_t nonce[16];
        arc4random_buf(nonce, sizeof(nonce));
        ssize_t sent = send(fd, nonce, sizeof(nonce), MSG_DONTWAIT);
        if (sent != (ssize_t)sizeof(nonce)) break;

        struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
        int pollRes = poll(&pfd, 1, timeoutMs);
        if (pollRes <= 0 || !(pfd.revents & POLLIN)) break;

        uint8_t buf[64];
        ssize_t recvd = recv(fd, buf, sizeof(buf), MSG_DONTWAIT);
        if (recvd == (ssize_t)sizeof(nonce) && memcmp(buf, nonce, sizeof(nonce)) == 0) {
            ok = YES;
        }
    } while (0);

    close(fd);
    return ok;
}

// Verifies TCP-level local loopback (e.g. proxy clients forwarding 10.7.0.1 TCP to the local device)
// by performing an unencrypted lockdownd QueryType handshake on 10.7.0.1:62078.
// Prevents false positives from proxy TUNs that accept TCP locally without actually looping back.
static BOOL LCTestTCPRealLockdownLoopback(int timeoutMs, NSString **routeLocalIPOut) {
    int fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (fd < 0) return NO;

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }

    BOOL ok = NO;
    do {
        struct sockaddr_in peer = {0};
        peer.sin_len = sizeof(struct sockaddr_in);
        peer.sin_family = AF_INET;
        peer.sin_port = htons(62078);
        if (inet_pton(AF_INET, "10.7.0.1", &peer.sin_addr) != 1) break;

        int cres = connect(fd, (struct sockaddr *)&peer, sizeof(peer));
        if (cres != 0) {
            if (errno != EINPROGRESS) break;
            struct pollfd wpfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
            if (poll(&wpfd, 1, timeoutMs) <= 0 || !(wpfd.revents & POLLOUT)) break;
            int soErr = 0;
            socklen_t soLen = sizeof(soErr);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0) break;
        }

        struct sockaddr_in local = {0};
        socklen_t localLen = sizeof(local);
        if (getsockname(fd, (struct sockaddr *)&local, &localLen) == 0) {
            char routeBuf[INET_ADDRSTRLEN] = {0};
            if (inet_ntop(AF_INET, &local.sin_addr, routeBuf, sizeof(routeBuf)) && routeLocalIPOut) {
                *routeLocalIPOut = [NSString stringWithUTF8String:routeBuf];
            }
        }

        static const char kQueryPlist[] =
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
            "<plist version=\"1.0\"><dict><key>Request</key><string>QueryType</string></dict></plist>";
        uint32_t bodyLen = (uint32_t)(sizeof(kQueryPlist) - 1);
        uint32_t beLen = htonl(bodyLen);
        uint8_t packet[4 + sizeof(kQueryPlist)];
        memcpy(packet, &beLen, 4);
        memcpy(packet + 4, kQueryPlist, bodyLen);
        size_t totalToSend = 4 + (size_t)bodyLen;
        size_t totalSent = 0;
        while (totalSent < totalToSend) {
            ssize_t n = send(fd, packet + totalSent, totalToSend - totalSent, MSG_DONTWAIT);
            if (n > 0) {
                totalSent += (size_t)n;
            } else if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                struct pollfd spfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
                if (poll(&spfd, 1, timeoutMs) <= 0) break;
            } else {
                break;
            }
        }
        if (totalSent != totalToSend) break;

        uint8_t resp[1024];
        size_t totalRead = 0;
        uint32_t expectedTotal = 0;
        int remainingMs = timeoutMs;
        while (totalRead < sizeof(resp) - 1 && remainingMs > 0) {
            struct pollfd rpfd = { .fd = fd, .events = POLLIN, .revents = 0 };
            int pres = poll(&rpfd, 1, remainingMs);
            if (pres <= 0 || !(rpfd.revents & POLLIN)) break;
            ssize_t n = recv(fd, resp + totalRead, sizeof(resp) - 1 - totalRead, MSG_DONTWAIT);
            if (n <= 0) break;
            totalRead += (size_t)n;
            if (expectedTotal == 0 && totalRead >= 4) {
                uint32_t respBeLen = 0;
                memcpy(&respBeLen, resp, 4);
                uint32_t respLen = ntohl(respBeLen);
                if (respLen > 0 && respLen <= 4096) {
                    expectedTotal = 4 + respLen;
                }
            }
            if (expectedTotal > 0 && totalRead >= expectedTotal) break;
            remainingMs -= 40;
        }
        if (totalRead > 4) {
            resp[totalRead] = '\0';
            if (strstr((const char *)(resp + 4), "com.apple.mobile.lockdown") != NULL) {
                ok = YES;
            }
        }
    } while (0);

    close(fd);
    return ok;
}

static NSDictionary *LCDetectLocalDevVPNInterface(void) {
    struct ifaddrs *ifaddr = NULL;
    BOOL hasAnyUtunUp = NO;
    NSString *matchedIfName = @"";
    NSString *matchedLocalIP = @"";
    uint32_t utunAddrs[32];
    size_t utunAddrCount = 0;
    NSMutableDictionary<NSString *, NSString *> *ipToIfName = [NSMutableDictionary dictionary];

    if (getifaddrs(&ifaddr) == 0 && ifaddr != NULL) {
        for (struct ifaddrs *ifa = ifaddr; ifa != NULL; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || !ifa->ifa_name) continue;
            unsigned int flags = ifa->ifa_flags;
            if ((flags & IFF_UP) == 0) continue;

            NSString *name = [NSString stringWithUTF8String:ifa->ifa_name];
            if (![name hasPrefix:@"utun"]) continue;
            hasAnyUtunUp = YES;

            if (ifa->ifa_addr->sa_family == AF_INET) {
                char addrBuf[INET_ADDRSTRLEN] = {0};
                struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
                if (utunAddrCount < (sizeof(utunAddrs) / sizeof(utunAddrs[0]))) {
                    utunAddrs[utunAddrCount++] = sin->sin_addr.s_addr;
                }
                if (inet_ntop(AF_INET, &sin->sin_addr, addrBuf, sizeof(addrBuf))) {
                    NSString *ip = [NSString stringWithUTF8String:addrBuf];
                    if (ip.length > 0) {
                        ipToIfName[ip] = name;
                    }
                    // LocalDevVPN assigns 10.7.1.1 (local) -> 10.7.0.1 (peer); also accept 10.7.0.x variants.
                    if ([ip hasPrefix:@"10.7.1."] || [ip hasPrefix:@"10.7.0."]) {
                        matchedIfName = name;
                        matchedLocalIP = ip;
                    } else if (matchedIfName.length == 0) {
                        matchedIfName = name;
                        matchedLocalIP = ip;
                    }
                }
            }
        }
        freeifaddrs(ifaddr);
    }

    // 1. Fast UDP src/dst-swap loopback probe (<1ms on LocalDevVPN & L3 proxy loopbacks).
    NSString *routeLocalIP = nil;
    BOOL udpOK = LCTestLocalDevVPNLoopback(utunAddrs, utunAddrCount, 140, &routeLocalIP);

    // 2. TCP lockdownd QueryType handshake probe (catches TCP-only proxy loopbacks with zero false positives,
    //    and confirms real lockdownd responsiveness even when UDP loopback already succeeded).
    NSString *tcpRouteIP = nil;
    BOOL tcpOK = LCTestTCPRealLockdownLoopback(udpOK ? 180 : 220, &tcpRouteIP);
    if (routeLocalIP.length == 0 && tcpRouteIP.length > 0) {
        routeLocalIP = tcpRouteIP;
    }

    BOOL loopbackOK = udpOK || tcpOK;
    if (routeLocalIP.length > 0 && ipToIfName[routeLocalIP].length > 0) {
        matchedIfName = ipToIfName[routeLocalIP];
        matchedLocalIP = routeLocalIP;
    }

    NSString *source = @"none";
    if (loopbackOK) {
        NSString *checkIP = routeLocalIP.length > 0 ? routeLocalIP : matchedLocalIP;
        if ([checkIP hasPrefix:@"10.7."]) {
            source = @"localdevvpn";
        } else {
            source = @"proxy_loopback";
        }
    } else if (hasAnyUtunUp) {
        source = @"other_vpn_no_loopback";
    }

    return @{
        @"localDevVPNActive": @(loopbackOK),
        @"loopbackVerified": @(loopbackOK),
        @"udpLoopbackVerified": @(udpOK),
        @"tcpLockdownVerified": @(tcpOK),
        @"loopbackSource": source,
        @"anyUtunActive": @(hasAnyUtunUp),
        @"interfaceName": matchedIfName ?: @"",
        @"matchedLocalIP": matchedLocalIP ?: @"",
        @"routeLocalIP": routeLocalIP ?: @"",
    };
}

static BOOL LCFileIsRPPairingPlist(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data || data.length == 0) return NO;
    id obj = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary *dict = (NSDictionary *)obj;
    return dict[@"private_key"] != nil && dict[@"public_key"] != nil && dict[@"identifier"] != nil;
}

static NSString *LCResolvePairingFilePath(NSString *docPath, NSString **sourceOut) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *ssDocs = [docPath stringByAppendingPathComponent:@"SideStore/Documents"];

    NSMutableArray<NSArray<NSString *> *> *candidates = [NSMutableArray arrayWithArray:@[
        @[[docPath stringByAppendingPathComponent:@"StikJIT/pairingFile.plist"], @"Documents/StikJIT/pairingFile.plist"],
        @[[ssDocs stringByAppendingPathComponent:@"PairingFile_RemoteRP.plist"], @"SideStore/Documents/PairingFile_RemoteRP.plist"],
        @[[ssDocs stringByAppendingPathComponent:@"ALTPairingFile.mobiledevicepairing"], @"SideStore/Documents/ALTPairingFile.mobiledevicepairing"],
        @[[ssDocs stringByAppendingPathComponent:@"PairingFile_Lockdown.plist"], @"SideStore/Documents/PairingFile_Lockdown.plist"],
    ]];

    // Also inspect any *_RPPairing.plist / *.mobiledevicepairing created by SideStore WirelessPair
    NSArray<NSString *> *ssItems = [fm contentsOfDirectoryAtPath:ssDocs error:nil];
    for (NSString *name in ssItems) {
        if ([name hasSuffix:@"_RPPairing.plist"] || [name hasSuffix:@".mobiledevicepairing"]) {
            NSString *fullPath = [ssDocs stringByAppendingPathComponent:name];
            BOOL alreadyListed = NO;
            for (NSArray<NSString *> *entry in candidates) {
                if ([entry[0] isEqualToString:fullPath]) {
                    alreadyListed = YES;
                    break;
                }
            }
            if (!alreadyListed) {
                [candidates addObject:@[fullPath, [@"SideStore/Documents/" stringByAppendingString:name]]];
            }
        }
    }

    NSString *fallbackPath = nil;
    NSString *fallbackSource = nil;

    for (NSArray<NSString *> *entry in candidates) {
        NSString *path = entry[0];
        NSString *label = entry[1];
        if (![fm fileExistsAtPath:path]) continue;
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        if ([attrs[NSFileSize] unsignedLongLongValue] == 0) continue;

        // Strongly prefer RemotePairing (RPPairing) format required by StikJIT 2.0.1
        if (LCFileIsRPPairingPlist(path)) {
            if (sourceOut) *sourceOut = label;
            return path;
        }
        if (!fallbackPath) {
            fallbackPath = path;
            fallbackSource = label;
        }
    }

    if (fallbackPath) {
        if (sourceOut) *sourceOut = fallbackSource;
        return fallbackPath;
    }
    if (sourceOut) *sourceOut = @"none";
    return nil;
}

static void LCRecordJITDiagnostic(NSDictionary *info) {
    NSUserDefaults *defaults = LCSharedUserDefaults();
    if (!defaults || !info) return;
    NSMutableDictionary *sanitized = [NSMutableDictionary dictionary];
    for (NSString *k in info) {
        id v = info[k];
        if ([v isKindOfClass:NSString.class] || [v isKindOfClass:NSNumber.class] || [v isKindOfClass:NSArray.class] || [v isKindOfClass:NSDictionary.class]) {
            sanitized[k] = v;
        }
    }
    sanitized[@"timestamp"] = @((long long)[[NSDate date] timeIntervalSince1970]);
    [defaults setObject:sanitized forKey:kLastJITDiagKey];
    [defaults synchronize];
}

static NSMutableSet<NSExtension *> *LCActiveInteractiveExtensions(void) {
    static NSMutableSet<NSExtension *> *activeSet = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        activeSet = [NSMutableSet set];
    });
    return activeSet;
}

@interface LCStikJITAttachObserver : NSObject
@property (nonatomic, copy) void (^onAttached)(void);
@property (nonatomic, assign) CFNotificationName darwinName;
@end

@implementation LCStikJITAttachObserver
- (void)dealloc {
    if (_darwinName) {
        CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)self, _darwinName, NULL);
        CFRelease(_darwinName);
        _darwinName = NULL;
    }
}
@end

static void LCStikJITDarwinAttachCallback(CFNotificationCenterRef center,
                                          void *observer,
                                          CFNotificationName name,
                                          const void *object,
                                          CFDictionaryRef userInfo) {
    (void)center;
    (void)name;
    (void)object;
    (void)userInfo;
    LCStikJITAttachObserver *obs = (__bridge LCStikJITAttachObserver *)observer;
    if (obs.onAttached) {
        obs.onAttached();
    }
}

@implementation NSExtension(StikJITHeadlessPayload)

+ (BOOL)hasGetTaskAllowEntitlement {
    return LCHostHasEntitlement(CFSTR("get-task-allow"));
}

+ (BOOL)isCurrentProcessDebugged {
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return YES;
#else
    int flags = 0;
    csops(getpid(), 0, &flags, sizeof(flags));
    return (flags & CS_DEBUGGED) != 0;
#endif
}

+ (NSDictionary *)inspectHostEntitlementsAndMemory {
    // 1. Live Mach memory metrics (phys_footprint, peak, Jetsam available headroom)
    task_vm_info_data_t vmInfo;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    uint64_t footprint = 0;
    uint64_t peakFootprint = 0;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &count) == KERN_SUCCESS) {
        footprint = (uint64_t)vmInfo.phys_footprint;
        peakFootprint = (uint64_t)vmInfo.ledger_phys_footprint_peak;
    }
    size_t availableBytes = 0;
#if !TARGET_OS_MACCATALYST && !TARGET_OS_SIMULATOR
    availableBytes = os_proc_available_memory();
#endif
    uint64_t physicalMem = NSProcessInfo.processInfo.physicalMemory;
    NSInteger thermalState = (NSInteger)NSProcessInfo.processInfo.thermalState;

    // 2. Binary/runtime SecTask entitlements (real code-signature entitlements active on this process)
    NSDictionary *signedEnts = @{
        @"getTaskAllow": @(LCHostHasEntitlement(CFSTR("get-task-allow"))),
        @"increasedMemoryLimit": @(LCHostHasEntitlement(CFSTR("com.apple.developer.kernel.increased-memory-limit"))),
        @"extendedVirtualAddressing": @(LCHostHasEntitlement(CFSTR("com.apple.developer.kernel.extended-virtual-addressing"))),
        @"increasedDebuggingMemoryLimit": @(LCHostHasEntitlement(CFSTR("com.apple.developer.kernel.increased-debugging-memory-limit"))),
    };

    // 3. Provisioning profile (embedded.mobileprovision) actual portal authorizations
    NSString *profileStatus = @"unknown";
    NSDictionary *profileDict = LCReadProvisioningProfileEntitlements(&profileStatus);
    NSDictionary *profileEnts = @{
        @"status": profileStatus,
        @"getTaskAllow": @([profileDict[@"get-task-allow"] boolValue]),
        @"increasedMemoryLimit": @([profileDict[@"com.apple.developer.kernel.increased-memory-limit"] boolValue]),
        @"extendedVirtualAddressing": @([profileDict[@"com.apple.developer.kernel.extended-virtual-addressing"] boolValue]),
        @"increasedDebuggingMemoryLimit": @([profileDict[@"com.apple.developer.kernel.increased-debugging-memory-limit"] boolValue]),
    };

    // 4. Info.plist Game Mode & ProMotion checks
    NSDictionary *info = NSBundle.mainBundle.infoDictionary ?: @{};
    NSDictionary *infoChecks = @{
        @"LSSupportsGameMode": @([info[@"LSSupportsGameMode"] boolValue]),
        @"GCSupportsGameMode": @([info[@"GCSupportsGameMode"] boolValue]),
        @"LSApplicationCategoryType": info[@"LSApplicationCategoryType"] ?: @"",
        @"CADisableMinimumFrameDurationOnPhone": @([info[@"CADisableMinimumFrameDurationOnPhone"] boolValue]),
        @"CFBundleIdentifier": NSBundle.mainBundle.bundleIdentifier ?: @"",
        @"CFBundleShortVersionString": info[@"CFBundleShortVersionString"] ?: @"",
    };

    // 5. LocalDevVPN interface detection
    NSDictionary *vpnInfo = LCDetectLocalDevVPNInterface();

    // 6. LiveProcess helper availability
    NSString *liveProcessID = [LCSharedUtils liveProcessBundleIdentifier];
    BOOL helperAvailable = (liveProcessID.length > 0 && [NSExtension extensionWithIdentifier:liveProcessID error:nil] != nil);

    // 7. Build edition flags
#if LC_ENABLE_BUILTIN_STIKJIT
    BOOL builtInStikJIT = YES;
#else
    BOOL builtInStikJIT = NO;
#endif
#if LC_ULTIMATE_DEBUG
    BOOL debugEdition = YES;
#else
    BOOL debugEdition = NO;
#endif

    return @{
        @"physicalMemoryBytes": @(physicalMem),
        @"footprintBytes": @(footprint),
        @"peakFootprintBytes": @(peakFootprint),
        @"availableMemoryBytes": @((uint64_t)availableBytes),
        @"estimatedJetsamLimitBytes": @(availableBytes > 0 ? (footprint + (uint64_t)availableBytes) : 0ULL),
        @"thermalState": @(thermalState),
        @"signedEntitlements": signedEnts,
        @"profileEntitlements": profileEnts,
        @"infoPlist": infoChecks,
        @"vpn": vpnInfo,
        @"csDebugged": @([self isCurrentProcessDebugged]),
        @"helperAvailable": @(helperAvailable),
        @"helperBundleID": liveProcessID ?: @"",
        @"builtInStikJITCompiled": @(builtInStikJIT),
        @"stikJITVersion": builtInStikJIT ? @"2.0.1" : @"not_included",
        @"debugEdition": @(debugEdition),
    };
}

// Strata JIT engine bridge: drives the .JITHelper app extension (assembled from
// ShareExtension.appex) which links Vendor/StikJIT + ShareExtension/StikJIT.
// Resolve the assembled JITHelper.appex from the framework location so the lookup
// also works inside the LiveProcess guest (where mainBundle is the guest app).
static NSString *LCJITHelperBundleIdentifier(void) {
    NSBundle *shared = [NSBundle bundleForClass:NSClassFromString(@"LCSharedUtils")];
    NSString *appPath = [[shared.bundlePath stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    NSBundle *appBundle = [NSBundle bundleWithPath:appPath];
    NSString *plugins = appBundle.builtInPlugInsPath ?: [(appBundle ?: NSBundle.mainBundle).bundlePath stringByAppendingPathComponent:@"PlugIns"];
    NSBundle *helper = [NSBundle bundleWithPath:[plugins stringByAppendingPathComponent:@"JITHelper.appex"]];
    if (helper.bundleIdentifier.length > 0) return helper.bundleIdentifier;
    if (appBundle.bundleIdentifier.length > 0) return [appBundle.bundleIdentifier stringByAppendingString:@".JITHelper"];
    return [[NSBundle mainBundle].bundleIdentifier stringByAppendingString:@".JITHelper"];
}

static BOOL LCProcessIsTraced(pid_t pid) {
    struct kinfo_proc info = {0};
    size_t size = sizeof(info);
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) return NO;
    return (info.kp_proc.p_flag & P_TRACED) != 0;
}

+ (NSDictionary *)lc_invokeStikJITExtensionWithPayload:(NSDictionary *)payload
                                              docPath:(NSString *)docPath
                                        hostURLScheme:(NSString *)lcAppUrlScheme {
    if (@available(iOS 17.4, *)) {
        // Supported
    } else {
        return @{@"success": @NO, @"error": @"Built-in JIT requires iOS 17.4 or later.", @"stage": @"unsupported_ios"};
    }

    if (![self hasGetTaskAllowEntitlement]) {
        return @{@"success": @NO,
                 @"error": @"This installation lacks get-task-allow. Re-sign with SideStore or a development certificate.",
                 @"stage": @"entitlement_missing"};
    }

    NSString *pairingPath = [payload[@"pairingFilePath"] isKindOfClass:NSString.class] ? payload[@"pairingFilePath"] : nil;
    NSData *pairing = pairingPath.length > 0 ? [NSData dataWithContentsOfFile:pairingPath] : nil;
    if (pairing.length == 0) {
        return @{@"success": @NO, @"error": @"Pairing file is missing.", @"stage": @"pairing_missing"};
    }

    NSString *groupID = [LCSharedUtils appGroupID];
    NSURL *container = groupID.length > 0 ? [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:groupID] : nil;
    if (!container) {
        return @{@"success": @NO, @"error": @"Shared app container is unavailable. Re-sign keeping app groups.", @"stage": @"app_group_missing"};
    }

    NSString *helperID = LCJITHelperBundleIdentifier();
    NSError *extError = nil;
    NSExtension *ext = [NSExtension extensionWithIdentifier:helperID error:&extError];
    if (!ext) {
        return @{@"success": @NO,
                 @"error": [NSString stringWithFormat:@"JITHelper extension was not found (%@). Reinstall LiveContainer keeping app extensions.",
                            extError.localizedDescription ?: @"unknown"],
                 @"stage": @"helper_missing"};
    }

    NSString *requestedOperation = [payload[@"operation"] isKindOfClass:NSString.class] ? payload[@"operation"] : @"enableJIT";
    NSString *operation = @"enable";
    if ([requestedOperation isEqualToString:@"prepareDevice"] || [requestedOperation isEqualToString:@"checkDDI"]) {
        operation = @"prepare";
    } else if ([requestedOperation rangeOfString:@"reset"].location != NSNotFound ||
               [requestedOperation rangeOfString:@"clear"].location != NSNotFound) {
        operation = @"reset";
    }

    NSUserDefaults *sharedDefaults = LCSharedUserDefaults();
    NSString *address = [sharedDefaults stringForKey:@"StrataJITDeviceAddress"] ?: @"10.7.0.1";
    address = [[address componentsSeparatedByString:@"/"] firstObject] ?: @"10.7.0.1";
    NSInteger port = [sharedDefaults objectForKey:@"StrataJITRemotePairPort"] ? [sharedDefaults integerForKey:@"StrataJITRemotePairPort"] : 49152;
    if (port <= 0 || port > 65535) port = 49152;

    pid_t targetPID = [payload[@"pid"] isKindOfClass:NSNumber.class] ? (pid_t)[payload[@"pid"] intValue] : getpid();
    NSString *script = [payload[@"script"] isKindOfClass:NSString.class] ? payload[@"script"] : @"";
    BOOL returnOnAttach = [payload[@"returnOnAttach"] boolValue];

    NSString *token = NSUUID.UUID.UUIDString;
    NSURL *statusDirectory = [container URLByAppendingPathComponent:@"Library/StrataJIT" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:statusDirectory withIntermediateDirectories:YES attributes:nil error:nil];
    NSURL *statusURL = [statusDirectory URLByAppendingPathComponent:[token stringByAppendingString:@".json"]];

    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = @{
        @"strataJIT": @YES,
        @"group": groupID,
        @"operation": operation,
        @"token": token,
        @"pid": @(targetPID),
        @"pairing": pairing,
        @"script": script ?: @"",
        @"deviceAddress": address,
        @"remotePairPort": @(port),
    };

    __block NSDictionary *finalResult = nil;
    __block NSError *finalError = nil;
    __block BOOL finished = NO;
    NSLock *doneLock = [NSLock new];
    void (^signalDone)(NSDictionary *, NSError *) = ^(NSDictionary *res, NSError *err) {
        [doneLock lock];
        if (finished) {
            [doneLock unlock];
            return;
        }
        finished = YES;
        finalResult = res;
        finalError = err;
        [doneLock unlock];
    };
    BOOL (^isFinished)(void) = ^BOOL {
        [doneLock lock];
        BOOL value = finished;
        [doneLock unlock];
        return value;
    };

    ext.requestCompletionBlock = ^(NSUUID *uuid, NSArray *extensionItems) {
        (void)uuid;
        NSExtensionItem *first = [extensionItems.firstObject isKindOfClass:NSExtensionItem.class] ? extensionItems.firstObject : nil;
        NSDictionary *res = [first.userInfo isKindOfClass:NSDictionary.class] ? first.userInfo : @{@"success": @YES};
        signalDone(res, nil);
    };
    ext.requestCancellationBlock = ^(NSUUID *uuid, NSError *jitError) {
        (void)uuid;
        signalDone(nil, jitError);
    };
    ext.requestInterruptionBlock = ^(NSUUID *uuid) {
        (void)uuid;
        signalDone(nil, [NSError errorWithDomain:@"StrataJIT" code:2
                                       userInfo:@{NSLocalizedDescriptionKey: @"The JIT helper exited unexpectedly."}]);
    };

    [ext beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *uuid) {
        if (!uuid) {
            signalDone(nil, [NSError errorWithDomain:@"StrataJIT" code:3
                                           userInfo:@{NSLocalizedDescriptionKey: @"Failed to start the JIT helper extension."}]);
        }
    }];

    // Deadline: script driven attaches can take a while on a cold DDI cache.
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + (operation == @"reset" ? 45.0 : 300.0);
    NSTimeInterval startUptime = NSProcessInfo.processInfo.systemUptime;
    BOOL helperReported = NO;
    BOOL attached = NO;
    NSDictionary *lastStatus = nil;
    BOOL onMainThread = NSThread.isMainThread;

    while (!isFinished()) {
        if (!helperReported && NSProcessInfo.processInfo.systemUptime - startUptime > 20.0) {
            signalDone(nil, [NSError errorWithDomain:@"StrataJIT" code:4
                                           userInfo:@{NSLocalizedDescriptionKey: @"The JIT helper did not start. Reinstall LiveContainer keeping app extensions and retry."}]);
            break;
        }

        NSData *data = [NSData dataWithContentsOfURL:statusURL];
        if (data.length > 0) {
            NSDictionary *status = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([status isKindOfClass:NSDictionary.class]) {
                helperReported = YES;
                lastStatus = status;
                if ([status[@"done"] boolValue]) {
                    signalDone(status, nil);
                    break;
                }
            }
        }

        if (operation == @"enable" && !attached && LCProcessIsTraced(targetPID)) {
            attached = YES;
            // Keep the helper alive so the script can finish preparing executable regions.
            signalDone(@{@"success": @YES, @"attached": @YES, @"stage": @"attached"}, nil);
            break;
        }

        if (NSProcessInfo.processInfo.systemUptime >= deadline) {
            NSString *reason = attached ? @"JIT preparation timed out after the debugger attached."
                                        : @"JIT timed out. Check LocalDevVPN, the pairing file and Wi-Fi, then retry.";
            signalDone(nil, [NSError errorWithDomain:@"StrataJIT" code:5 userInfo:@{NSLocalizedDescriptionKey: reason}]);
            break;
        }

        if (onMainThread) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.15, false);
        } else {
            [NSThread sleepForTimeInterval:0.15];
        }
    }

    if (attached) {
        // Keep the helper process alive: the script still has to prepare executable
        // regions after the debugger attach has been observed.
        NSMutableSet *activeSet = LCActiveInteractiveExtensions();
        @synchronized (activeSet) {
            [activeSet addObject:ext];
        }
        ext.requestCompletionBlock = ^(NSUUID *uuid, NSArray *extensionItems) {
            (void)uuid; (void)extensionItems;
            NSMutableSet *set = LCActiveInteractiveExtensions();
            @synchronized (set) {
                [set removeObject:ext];
            }
        };
    } else {
        ext.requestCompletionBlock = nil;
        ext.requestCancellationBlock = nil;
        ext.requestInterruptionBlock = nil;
        [ext _kill:0];
        [[NSFileManager defaultManager] removeItemAtURL:statusURL error:nil];
    }

    if (finalResult) {
        return finalResult;
    }
    if (finalError) {
        return @{@"success": @NO, @"error": finalError.localizedDescription ?: @"Built-in JIT failed.", @"stage": @"helper_error"};
    }
    NSString *message = [lastStatus[@"message"] isKindOfClass:NSString.class] ? lastStatus[@"message"] : @"JIT helper finished without a result.";
    return @{@"success": @NO, @"error": message, @"stage": @"helper_incomplete"};
}

+ (NSString *)spawnStikJITWithHostURLScheme:(NSString *)lcAppUrlScheme
                                    docPath:(NSString *)docPath
                                     script:(NSString *)script
                                forceScript:(BOOL)forceScript
                                  targetPID:(pid_t)targetPID {
#if !LC_ENABLE_BUILTIN_STIKJIT
    return @"Built-in StikJIT is not included in Performance Edition.";
#else
    if (![self hasGetTaskAllowEntitlement]) {
        NSString *msg = @"This LiveContainer binary lacks the get-task-allow entitlement. Reinstall via SideStore or a development certificate before using Built-in StikJIT.";
        LCRecordJITDiagnostic(@{@"engine": @"StikJIT (built-in)", @"success": @NO, @"stage": @"entitlement_check", @"error": msg});
        return msg;
    }

    NSString *pairingSource = nil;
    NSString *pairingPath = LCResolvePairingFilePath(docPath, &pairingSource);
    if (!pairingPath) {
        NSString *msg = @"Pairing file is missing. Open Settings -> Performance & JIT Center to import a pairing file, or complete pairing in built-in SideStore.";
        LCRecordJITDiagnostic(@{@"engine": @"StikJIT (built-in)", @"success": @NO, @"stage": @"pairing_missing", @"error": msg});
        return msg;
    }

    pid_t pid = targetPID > 0 ? targetPID : getpid();
    NSString *trimmedScript = [script isKindOfClass:NSString.class]
        ? [script stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
        : @"";
    BOOL isInteractiveScript = (trimmedScript.length > 0 || forceScript);

    NSDictionary *vpnInfo = LCDetectLocalDevVPNInterface();
    NSDictionary *res = [self lc_invokeStikJITExtensionWithPayload:@{
        @"operation": @"enableJIT",
        @"pid": @(pid),
        @"timeout": @(5.0),
        @"pairingFilePath": pairingPath,
        @"script": trimmedScript ?: @"",
        @"forceScript": @(forceScript),
        @"returnOnAttach": @(isInteractiveScript),
    } docPath:docPath hostURLScheme:lcAppUrlScheme];

    NSMutableDictionary *diag = [res mutableCopy] ?: [NSMutableDictionary dictionary];
    diag[@"engine"] = @"StikJIT (built-in)";
    diag[@"pairingSource"] = pairingSource ?: @"unknown";
    diag[@"localDevVPNActive"] = vpnInfo[@"localDevVPNActive"] ?: @NO;
    LCRecordJITDiagnostic(diag);

    if ([res[@"success"] boolValue]) {
        return nil;
    }
    NSString *errText = res[@"error"] ?: @"Unknown error";
    return [@"Built-in StikJIT failed: " stringByAppendingString:errText];
#endif
}

+ (NSString *)spawnStikJITWithHostURLScheme:(NSString *)lcAppUrlScheme
                                    docPath:(NSString *)docPath
                                     script:(NSString *)script {
    return [self spawnStikJITWithHostURLScheme:lcAppUrlScheme
                                       docPath:docPath
                                        script:script
                                   forceScript:NO
                                     targetPID:getpid()];
}

+ (NSDictionary *)runStikJITUtilityOperation:(NSString *)operation
                                     docPath:(NSString *)docPath
                                     timeout:(NSTimeInterval)timeout {
    NSString *pairingSource = nil;
    NSString *pairingPath = LCResolvePairingFilePath(docPath, &pairingSource);
    NSMutableDictionary *payload = [NSMutableDictionary dictionary];
    payload[@"operation"] = operation ?: @"prepareDevice";
    payload[@"timeout"] = @(timeout > 0 ? timeout : 5.0);
    if (pairingPath) {
        payload[@"pairingFilePath"] = pairingPath;
    }

    NSDictionary *res = [self lc_invokeStikJITExtensionWithPayload:payload
                                                           docPath:docPath
                                                     hostURLScheme:@"livecontainer"];
    NSMutableDictionary *mutable = [res mutableCopy] ?: [NSMutableDictionary dictionary];
    mutable[@"pairingSource"] = pairingSource ?: @"none";
    if ([operation isEqualToString:@"prepareDevice"] || [operation isEqualToString:@"checkDDI"]) {
        mutable[@"engine"] = @"StikJIT (built-in)";
        LCRecordJITDiagnostic(mutable);
    }
    return mutable;
}

+ (void)syncPairingAndDDIForBuiltInStikDebugWithDocPath:(NSString *)docPath
                                              homePath:(NSString *)homePath {
    if (docPath.length == 0 || homePath.length == 0) return;
    NSFileManager *fm = NSFileManager.defaultManager;

    NSString *docsDir = [homePath stringByAppendingPathComponent:@"Documents"];
    NSString *appSupportPairingDir = [homePath stringByAppendingPathComponent:@"Library/Application Support/Pairing"];
    [fm createDirectoryAtPath:docsDir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:appSupportPairingDir withIntermediateDirectories:YES attributes:nil error:nil];

    // Sync RemotePairing pairing file into both paths expected by StikDebug PairingFileStore
    NSString *pairingSrc = LCResolvePairingFilePath(docPath, nil);
    if (pairingSrc.length > 0 && LCFileIsRPPairingPlist(pairingSrc)) {
        NSData *data = [NSData dataWithContentsOfFile:pairingSrc];
        if (data.length > 0) {
            NSString *destDocs = [docsDir stringByAppendingPathComponent:@"pairingFile.plist"];
            NSString *destAppSupport = [appSupportPairingDir stringByAppendingPathComponent:@"pairingFile.plist"];
            [data writeToFile:destDocs atomically:YES];
            [data writeToFile:destAppSupport atomically:YES];
        }
    }

    // Share cached DDI files from SideStore/Documents/DMG into StikDebugApp/Documents/DDI
    NSString *srcDDI = [docPath stringByAppendingPathComponent:@"SideStore/Documents/DMG"];
    NSString *dstDDI = [docsDir stringByAppendingPathComponent:@"DDI"];
    if ([fm fileExistsAtPath:srcDDI]) {
        [fm createDirectoryAtPath:dstDDI withIntermediateDirectories:YES attributes:nil error:nil];
        NSArray<NSString *> *ddiFiles = @[
            @"BuildManifest.plist",
            @"Image.dmg",
            @"Image.dmg.trustcache",
            @"Image.dmg.cryptex_info",
            @"Image.dmg.root_hash",
        ];
        for (NSString *fname in ddiFiles) {
            NSString *srcFile = [srcDDI stringByAppendingPathComponent:fname];
            NSString *dstFile = [dstDDI stringByAppendingPathComponent:fname];
            if ([fm fileExistsAtPath:srcFile] && ![fm fileExistsAtPath:dstFile]) {
                [fm copyItemAtPath:srcFile toPath:dstFile error:nil];
            }
        }
    }
}

+ (NSString *)autoStikDebugScriptForAppName:(NSString *)appName {
    if (appName.length == 0) return @"";
    static NSDictionary<NSString *, NSString *> *map = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *universal = @"/Frameworks/StikJIT.framework/universal.js";
        NSString *legacy = @"/Frameworks/StikJIT.framework/legacy.js";
        map = @{
            @"geode": @"/Geode.js",
            @"macios": @"/maciOS.js",
            @"utm": legacy,
            @"dolphinios": legacy,
            @"flycast": legacy,
            @"armsx2 ios": legacy,
            @"amethyst": universal,
            @"andarium": universal,
            @"melonx": universal,
            @"xenios": universal,
            @"melocafe": universal,
            @"manic emu": universal,
            @"dukex": universal,
            @"tachyonu": universal,
            @"touchhle": universal,
            @"hyperhle": universal,
            @"applesauce": universal,
            @"rpcs3": universal,
            @"aetherps4": universal,
            @"husk": universal,
            @"utsuro": universal,
            @"henge": universal,
        };
    });
    NSString *lower = [appName.lowercaseString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return map[lower] ?: @"";
}

@end
