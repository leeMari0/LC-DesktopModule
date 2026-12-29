// LCDesktopModule.m
// LiveContainer host module （模块）: list installed guest apps, generate
// a per-app shortcut (Open URLs), and keep an install ledger （安装台账）
// recording where each guest app was installed from -- including manual
// link / local IPA installs that no source browser can see.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>

#pragma mark - Host detection

// The dylib is a global tweak: TweakLoader loads it into every guest app and,
// with LCLoadTweaksToSelf (<=3.8.14) or UIAddOns (3.8.17+ nightly), into the
// LiveContainer host itself. Only activate in the host.
//
// Guard pattern converged on by existing host modules (LCAppUpdater,
// LC-iOSNative, LC-SanHeYi): probe the NSUserDefaults(LiveContainer)
// category accessors LC defines in LCBootstrap.m via the ObjC runtime.
// Host iff: isLiveProcess exists and is false, isSideStore false,
// lcGuestAppId empty (reliable guest marker), guestAppInfo has no keys
// other than LCTweakFolder (new LC sets guestAppInfo={LCTweakFolder:UIAddOns}
// when loading host Add-ons -- treating that as a guest broke LCAppUpdater
// on 3.8.17 nightly), and lcMainBundle path == main bundle path (guest
// runtime overwrites mainBundle with the guest bundle).
static id LCDesktopDefaultsValue(NSString *selectorName) {
    SEL sel = NSSelectorFromString(selectorName);
    if (![NSUserDefaults respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))[NSUserDefaults methodForSelector:sel])(
        NSUserDefaults.class, sel);
}

static BOOL LCDesktopIsHostProcess(void) {
    if (![NSUserDefaults respondsToSelector:NSSelectorFromString(@"isLiveProcess")]) {
        return NO; // not inside LiveContainer at all
    }
    NSNumber *isLiveProcess = LCDesktopDefaultsValue(@"isLiveProcess");
    NSNumber *isSideStore = LCDesktopDefaultsValue(@"isSideStore");
    if (isLiveProcess.boolValue || isSideStore.boolValue) return NO;

    NSString *guestAppId = LCDesktopDefaultsValue(@"lcGuestAppId");
    if ([guestAppId isKindOfClass:NSString.class] && guestAppId.length > 0) {
        return NO;
    }
    NSDictionary *guestInfo = LCDesktopDefaultsValue(@"guestAppInfo");
    if ([guestInfo isKindOfClass:NSDictionary.class]) {
        for (NSString *key in guestInfo) {
            if (![key isEqualToString:@"LCTweakFolder"]) return NO;
        }
    }
    NSBundle *lcMainBundle = LCDesktopDefaultsValue(@"lcMainBundle");
    if (![lcMainBundle isKindOfClass:NSBundle.class]) return NO;
    return [lcMainBundle.bundlePath isEqualToString:NSBundle.mainBundle.bundlePath];
}

#pragma mark - Floating button manual switch

// Manual on/off for the floating button, independent of the automatic
// guest-in-front hiding: the user can hide the button right away and
// bring it back without restarting LiveContainer (list switch, long
// press on the button to hide, shake to restore). Persisted so the
// choice survives relaunches; default on. Only the button is switched
// -- install capture/record keeping keeps running while it is hidden.
static NSString *const LCDesktopFloatingButtonEnabledKey =
    @"LCDesktopFloatingButtonEnabled";

static BOOL LCDesktopFloatingButtonEnabled(void) {
    NSNumber *value = [NSUserDefaults.standardUserDefaults
        objectForKey:LCDesktopFloatingButtonEnabledKey];
    return value ? value.boolValue : YES;
}

// Defined in the floating-entry section below.
static void LCDesktopUpdateOverlayVisibility(void);
static UIViewController *LCDesktopTopViewController(void);

static void LCDesktopSetFloatingButtonEnabled(BOOL enabled, BOOL showHint) {
    [NSUserDefaults.standardUserDefaults setBool:enabled
        forKey:LCDesktopFloatingButtonEnabledKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    LCDesktopUpdateOverlayVisibility();
    if (enabled || !showHint) return;
    // Delayed: when hiding from the long-press sheet, that sheet is
    // still dismissing and an immediate presentation would be dropped.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (LCDesktopFloatingButtonEnabled()) return;
        UIViewController *top = LCDesktopTopViewController();
        if (!top || top.presentedViewController) return;
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"悬浮按钮已隐藏"
            message:@"摇一摇手机即可恢复显示，不用重启。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"知道了"
            style:UIAlertActionStyleDefault handler:nil]];
        [top presentViewController:alert animated:YES completion:nil];
    });
}

#pragma mark - App model / scanning

@interface LCDesktopApp : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *bundleName;           // e.g. com.example.app_123456789.app
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, copy) NSString *originalBundleIdentifier;
@property (nonatomic, copy) NSString *version;
@property (nonatomic, copy) NSString *buildVersion;
@property (nonatomic, copy, nullable) NSString *containerFolderName;
@property (nonatomic, copy, nullable) NSString *containerName;
@property (nonatomic, copy) NSString *bundlePath;
@property (nonatomic) BOOL isShared;
@property (nonatomic) BOOL isLocked;
@property (nonatomic, strong, nullable) UIImage *icon;
- (NSString *)launchURLString;
@end

static NSString *LCDesktopPercentEncode(NSString *value) {
    static NSCharacterSet *allowed = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableCharacterSet *set =
            [NSMutableCharacterSet alphanumericCharacterSet];
        [set addCharactersInString:@"-._~"];
        allowed = [set copy];
    });
    return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed]
        ?: @"";
}

@implementation LCDesktopApp
- (NSString *)launchURLString {
    NSString *url = [NSString stringWithFormat:
        @"livecontainer://livecontainer-launch?bundle-name=%@",
        LCDesktopPercentEncode(self.bundleName ?: @"")];
    if (self.containerFolderName.length > 0) {
        url = [url stringByAppendingFormat:@"&container-folder-name=%@",
               LCDesktopPercentEncode(self.containerFolderName)];
    }
    return url;
}
@end

static NSString *LCDesktopDocumentsPath(void) {
    return NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES).lastObject;
}

// App-group folder that holds shared apps (<group>/LiveContainer).
// Prefer LiveContainer's own LCSharedUtils if present in-process.
static NSString *LCDesktopSharedRootPath(void) {
    NSString *groupPath = LCDesktopDefaultsValue(@"lcAppGroupPath");
    if ([groupPath isKindOfClass:NSString.class] && groupPath.length > 0) {
        return [groupPath stringByAppendingPathComponent:@"LiveContainer"];
    }
    Class utils = NSClassFromString(@"LCSharedUtils");
    SEL sel = NSSelectorFromString(@"appGroupPath");
    if (utils && [utils respondsToSelector:sel]) {
        NSURL *url = ((NSURL *(*)(id, SEL))[utils methodForSelector:sel])(utils, sel);
        if (url.path.length > 0) {
            return [url.path stringByAppendingPathComponent:@"LiveContainer"];
        }
    }
    // Fallback: SideStore/AltStore groups with team-id suffix from bundle id.
    NSString *bundleId = NSBundle.mainBundle.bundleIdentifier ?: @"";
    NSString *team = bundleId.pathExtension;
    for (NSString *base in @[@"group.com.SideStore.SideStore",
                             @"group.com.rileytestut.AltStore"]) {
        NSString *group = team.length ? [base stringByAppendingPathExtension:team] : base;
        NSURL *url = [NSFileManager.defaultManager
            containerURLForSecurityApplicationGroupIdentifier:group];
        if (url) return [url.path stringByAppendingPathComponent:@"LiveContainer"];
    }
    return nil;
}

static UIImage *LCDesktopIconForBundle(NSString *bundlePath, NSDictionary *infoPlist) {
    // LiveContainer caches a rendered icon inside the guest bundle.
    for (NSString *name in @[@"LCAppIconLight.png", @"LCAppIconDark.png"]) {
        UIImage *icon = [UIImage imageWithContentsOfFile:
            [bundlePath stringByAppendingPathComponent:name]];
        if (icon) return icon;
    }
    // Otherwise pick the largest declared icon file in the bundle.
    NSArray *files = infoPlist[@"CFBundleIcons"][@"CFBundlePrimaryIcon"][@"CFBundleIconFiles"];
    UIImage *best = nil;
    for (NSString *file in files ?: @[]) {
        for (NSString *candidate in @[file,
                                      [file stringByAppendingString:@"@3x.png"],
                                      [file stringByAppendingString:@"@2x.png"],
                                      [file stringByAppendingString:@".png"]]) {
            UIImage *icon = [UIImage imageWithContentsOfFile:
                [bundlePath stringByAppendingPathComponent:candidate]];
            if (icon && icon.size.width > best.size.width) best = icon;
        }
    }
    return best;
}

static void LCDesktopScanFolder(NSString *appsPath, BOOL shared,
                                NSMutableArray<LCDesktopApp *> *out,
                                NSMutableSet<NSString *> *seen) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *dirs = [fm contentsOfDirectoryAtPath:appsPath error:nil];
    for (NSString *dir in dirs) {
        if (![dir hasSuffix:@".app"]) continue;
        NSString *bundlePath = [appsPath stringByAppendingPathComponent:dir];
        NSDictionary *infoPlist = [NSDictionary dictionaryWithContentsOfFile:
            [bundlePath stringByAppendingPathComponent:@"Info.plist"]] ?: @{};
        NSDictionary *lcInfo = [NSDictionary dictionaryWithContentsOfFile:
            [bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"]] ?: @{};
        if ([lcInfo[@"isHidden"] boolValue]) continue;

        NSString *name = infoPlist[@"CFBundleDisplayName"] ?: infoPlist[@"CFBundleName"]
            ?: infoPlist[@"CFBundleExecutable"] ?: dir.stringByDeletingPathExtension;
        NSArray<NSDictionary *> *containers = lcInfo[@"LCContainers"];
        if (![containers isKindOfClass:NSArray.class] || containers.count == 0) {
            // Fall back to the default container (LCDataUUID), else one row
            // without container-folder-name (LC picks the default itself).
            NSString *dataUUID = lcInfo[@"LCDataUUID"];
            containers = dataUUID.length > 0
                ? @[@{@"folderName": dataUUID}] : @[@{}];
        }
        for (NSDictionary *container in containers) {
            NSString *folder = container[@"folderName"];
            NSString *key = [NSString stringWithFormat:@"%@|%@", dir, folder ?: @""];
            if ([seen containsObject:key]) continue;
            [seen addObject:key];
            LCDesktopApp *app = [LCDesktopApp new];
            app.name = name;
            app.bundleName = dir;
            app.bundleIdentifier = infoPlist[@"CFBundleIdentifier"] ?: @"";
            // LC may rewrite the bundle id; the original is what sources
            // list, so ledger source-matching prefers it. (Key spelling
            // "LCOrignalBundleIdentifier" is LiveContainer's own.)
            app.originalBundleIdentifier =
                lcInfo[@"LCOrignalBundleIdentifier"] ?: @"";
            app.version = infoPlist[@"CFBundleShortVersionString"] ?: @"";
            app.buildVersion = infoPlist[@"CFBundleVersion"] ?: @"";
            app.containerFolderName = folder;
            app.containerName = container[@"name"];
            app.bundlePath = bundlePath;
            app.isShared = shared;
            app.isLocked = [lcInfo[@"isLocked"] boolValue];
            app.icon = LCDesktopIconForBundle(bundlePath, infoPlist);
            [out addObject:app];
        }
    }
}

static NSArray<LCDesktopApp *> *LCDesktopScanApps(void) {
    NSMutableArray<LCDesktopApp *> *apps = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSString *privateApps = [LCDesktopDocumentsPath()
        stringByAppendingPathComponent:@"Applications"];
    LCDesktopScanFolder(privateApps, NO, apps, seen);
    NSString *sharedRoot = LCDesktopSharedRootPath();
    if (sharedRoot) {
        LCDesktopScanFolder([sharedRoot stringByAppendingPathComponent:@"Applications"],
                            YES, apps, seen);
    }
    [apps sortUsingComparator:^NSComparisonResult(LCDesktopApp *a, LCDesktopApp *b) {
        return [a.name localizedStandardCompare:b.name];
    }];
    return apps;
}

#pragma mark - Install ledger （安装台账）

// Records every guest app ever seen plus where it was installed from,
// including installs that bypass any source （手动链接 / 本地 IPA) -- the
// part source-browser modules cannot see. Stored as JSON in the App
// Group LiveContainer folder so LiveContainer and LiveContainer2 share
// one ledger; falls back to Documents when the group path is unknown.
//
// Record fields: name, bundleIdentifier, originalBundleIdentifier,
// bundleName, version, buildVersion, launchURL, installURL,
// installFilePath, installFileOrigin, sourceURL,
// origin (source-match / manual / captured / local-file / unknown),
// firstSeen, lastSeen (ISO-8601), installed (bool), isShared (bool).
// Uninstalled apps keep their record with installed=false.
//
// installURL provenance, most trustworthy first: captured (the actual
// download URL observed in-process at install time) and manual (user
// pasted it) are never overwritten by source-match (inferred by matching
// bundle id + version against the user's added AltStore sources).
// Apps installed from a local IPA file have no link: installFilePath
// records the file instead (origin=local-file), captured in-process at
// install time or matched reliably from a leftover IPA whose packaged
// bundle identifier equals the record's. No reliable signal -> both
// fields stay empty; nothing is ever guessed from a file name.

static NSString *LCDesktopISODateString(NSDate *date) {
    static NSISO8601DateFormatter *formatter = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSISO8601DateFormatter new];
        formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    });
    return [formatter stringFromDate:date] ?: @"";
}

static NSDate *LCDesktopDateFromISOString(NSString *string) {
    if (![string isKindOfClass:NSString.class] || string.length == 0) return nil;
    static NSISO8601DateFormatter *formatter = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSISO8601DateFormatter new];
        formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    });
    return [formatter dateFromString:string];
}

static NSString *LCDesktopOriginLabel(NSString *origin) {
    if ([origin isEqualToString:@"captured"]) return @"安装时捕获";
    if ([origin isEqualToString:@"manual"]) return @"手动补录";
    if ([origin isEqualToString:@"source-match"]) return @"源匹配推断";
    if ([origin isEqualToString:@"local-file"]) return @"本地 IPA 文件";
    return @"未记录";
}

static NSString *LCDesktopFileOriginLabel(NSString *origin) {
    if ([origin isEqualToString:@"local-file"]) return @"安装时捕获";
    if ([origin isEqualToString:@"inbox-match"]) return @"文件包内标识匹配";
    if ([origin isEqualToString:@"manual"]) return @"手动补录";
    return @"未记录";
}

// Suppresses local-file capture while this module itself scans/reads
// leftover IPAs, so our own reads never become pending candidates.
static BOOL LCDesktopSuppressFileCapture = NO;

// --- Leftover IPA inspection -------------------------------------------
// Read Payload/<App>.app/Info.plist straight out of an .ipa (zip) via
// the central directory, without extracting anything. Returns the
// packaged CFBundleIdentifier (and version via out param), or nil when
// the file is not a readable IPA. This is the only reliable way to tie
// a leftover file to an installed record -- file names are never used.
static uint16_t LCDesktopReadU16(const uint8_t *b) {
    return (uint16_t)(b[0] | (b[1] << 8));
}
static uint32_t LCDesktopReadU32(const uint8_t *b) {
    return (uint32_t)b[0] | ((uint32_t)b[1] << 8) |
           ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
}

static NSString *LCDesktopBundleIdInIPA(NSString *path, NSString **versionOut) {
    if (versionOut) *versionOut = nil;
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) return nil;
    NSString *result = nil;
    @try {
        unsigned long long size = [handle seekToEndOfFile];
        if (size < 22) return nil;
        unsigned long long tailLen = MIN(size, (unsigned long long)66000);
        [handle seekToFileOffset:size - tailLen];
        NSData *tail = [handle readDataOfLength:(NSUInteger)tailLen];
        const uint8_t *tb = tail.bytes;
        NSInteger eocd = -1;
        for (NSInteger i = (NSInteger)tail.length - 22; i >= 0; i--) {
            if (LCDesktopReadU32(tb + i) == 0x06054b50) { eocd = i; break; }
        }
        if (eocd < 0) return nil;
        uint32_t count = LCDesktopReadU16(tb + eocd + 10);
        uint32_t cdSize = LCDesktopReadU32(tb + eocd + 12);
        uint32_t cdOffset = LCDesktopReadU32(tb + eocd + 16);
        if (cdOffset == 0xFFFFFFFF || cdSize > 16 * 1024 * 1024) return nil;
        [handle seekToFileOffset:cdOffset];
        NSData *cd = [handle readDataOfLength:cdSize];
        const uint8_t *cb = cd.bytes;
        NSUInteger pos = 0;
        for (uint32_t i = 0; i < count && pos + 46 <= cd.length; i++) {
            if (LCDesktopReadU32(cb + pos) != 0x02014b50) break;
            uint16_t method = LCDesktopReadU16(cb + pos + 10);
            uint32_t compSize = LCDesktopReadU32(cb + pos + 20);
            uint32_t uncompSize = LCDesktopReadU32(cb + pos + 24);
            uint16_t nameLen = LCDesktopReadU16(cb + pos + 28);
            uint16_t extraLen = LCDesktopReadU16(cb + pos + 30);
            uint16_t commentLen = LCDesktopReadU16(cb + pos + 32);
            uint32_t localOffset = LCDesktopReadU32(cb + pos + 42);
            if (pos + 46 + nameLen > cd.length) break;
            NSString *name = [[NSString alloc]
                initWithBytes:cb + pos + 46 length:nameLen
                encoding:NSUTF8StringEncoding] ?: @"";
            pos += 46 + nameLen + extraLen + commentLen;
            NSArray<NSString *> *parts = [name componentsSeparatedByString:@"/"];
            if (parts.count != 3 ||
                ![parts[0] isEqualToString:@"Payload"] ||
                ![parts[1] hasSuffix:@".app"] ||
                ![parts[2] isEqualToString:@"Info.plist"]) {
                continue;
            }
            if (compSize > 4 * 1024 * 1024 || uncompSize > 8 * 1024 * 1024) {
                return nil;
            }
            [handle seekToFileOffset:localOffset];
            NSData *local = [handle readDataOfLength:30];
            if (local.length < 30 ||
                LCDesktopReadU32(local.bytes) != 0x04034b50) return nil;
            uint16_t lNameLen = LCDesktopReadU16((const uint8_t *)local.bytes + 26);
            uint16_t lExtraLen = LCDesktopReadU16((const uint8_t *)local.bytes + 28);
            [handle seekToFileOffset:(unsigned long long)localOffset + 30 +
                                     lNameLen + lExtraLen];
            NSData *packed = [handle readDataOfLength:compSize];
            if (packed.length != compSize) return nil;
            NSData *plistData = nil;
            if (method == 0) {
                plistData = packed;
            } else if (method == 8 && uncompSize > 0) {
                // Raw-deflate via libcompression, resolved at runtime so
                // the single-clang CI build needs no extra link flags.
                typedef size_t (*LCDesktopDecodeFn)(void *, size_t,
                    const void *, size_t, void *, int);
                static LCDesktopDecodeFn decode = NULL;
                static dispatch_once_t decodeOnce;
                dispatch_once(&decodeOnce, ^{
                    decode = (LCDesktopDecodeFn)dlsym(
                        RTLD_DEFAULT, "compression_decode_buffer");
                });
                if (!decode) return nil;
                NSMutableData *out = [NSMutableData dataWithLength:uncompSize];
                // COMPRESSION_ZLIB = raw DEFLATE in libcompression terms.
                size_t decoded = decode(out.mutableBytes, uncompSize,
                    packed.bytes, packed.length, NULL, 0x205);
                if (decoded != uncompSize) return nil;
                plistData = out;
            } else {
                return nil;
            }
            id plist = [NSPropertyListSerialization
                propertyListWithData:plistData options:0 format:nil error:nil];
            if ([plist isKindOfClass:NSDictionary.class]) {
                NSString *bundleId = plist[@"CFBundleIdentifier"];
                if ([bundleId isKindOfClass:NSString.class] &&
                    bundleId.length > 0) {
                    result = bundleId;
                    if (versionOut) {
                        NSString *v = plist[@"CFBundleShortVersionString"];
                        *versionOut = [v isKindOfClass:NSString.class] ? v : nil;
                    }
                }
            }
            return result;
        }
    } @catch (NSException *exception) {
        return nil;
    } @finally {
        [handle closeFile];
    }
    return result;
}

// IPA files still sitting in Documents/Inbox (share-sheet imports) or
// Documents itself. Top level only; returns {path, mtime(NSDate)}.
static NSArray<NSDictionary *> *LCDesktopLeftoverIPAFiles(void) {
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    NSString *docs = LCDesktopDocumentsPath();
    if (docs.length == 0) return out;
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *dir in @[[docs stringByAppendingPathComponent:@"Inbox"],
                            docs]) {
        for (NSString *file in [fm contentsOfDirectoryAtPath:dir error:nil]
                 ?: @[]) {
            if (![file.pathExtension.lowercaseString isEqualToString:@"ipa"]) {
                continue;
            }
            NSString *path = [dir stringByAppendingPathComponent:file];
            NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
            if (![attrs[NSFileType] isEqualToString:NSFileTypeRegular]) {
                continue;
            }
            [out addObject:@{@"path": path,
                             @"mtime": attrs[NSFileModificationDate]
                                 ?: [NSDate distantPast]}];
        }
    }
    return out;
}

// Packaged bundle id + version of an IPA file, cached by path+mtime.
// Returns {bundleId, version} with empty strings when unreadable. This
// is the exact-match signal for auto-filling a captured local file: a
// file whose packaged bundle id equals a record's belongs to that app,
// no guessing involved.
static NSDictionary *LCDesktopIdentifiedIPAFile(NSString *path, NSDate *mtime) {
    if (path.length == 0) return @{@"bundleId": @"", @"version": @""};
    if (!mtime) {
        NSDictionary *attrs = [NSFileManager.defaultManager
            attributesOfItemAtPath:path error:nil];
        mtime = attrs[NSFileModificationDate];
    }
    static NSMutableDictionary<NSString *, NSDictionary *> *cache = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    NSString *key = [NSString stringWithFormat:@"%@|%@",
        path, mtime ? LCDesktopISODateString(mtime) : @""];
    NSDictionary *hit = cache[key];
    if (hit) return hit;
    BOOL previousSuppress = LCDesktopSuppressFileCapture;
    LCDesktopSuppressFileCapture = YES;
    NSString *version = nil;
    NSString *bundleId = LCDesktopBundleIdInIPA(path, &version);
    LCDesktopSuppressFileCapture = previousSuppress;
    hit = @{@"bundleId": bundleId ?: @"", @"version": version ?: @""};
    cache[key] = hit;
    return hit;
}

// --- Pending auto-fill matching ----------------------------------------
// Captured pending entries should fill themselves in; the user should
// never have to pick from a list when the relation is clear. Signals,
// strongest first: packaged bundle id of a local IPA (exact), then
// name / bundle-id / version tokens appearing in the URL or file name,
// then uniqueness (one empty record, one fresh capture). Only genuine
// ambiguity stays manual.
static NSString *LCDesktopCompactString(NSString *string) {
    if (string.length == 0) return @"";
    NSMutableString *out = [NSMutableString string];
    NSString *lower = string.lowercaseString;
    NSCharacterSet *alnum = NSCharacterSet.alphanumericCharacterSet;
    for (NSUInteger i = 0; i < lower.length; i++) {
        unichar c = [lower characterAtIndex:i];
        if ([alnum characterIsMember:c]) {
            [out appendFormat:@"%C", c];
        }
    }
    return out;
}

static NSSet<NSString *> *LCDesktopTokenSet(NSString *string) {
    if (string.length == 0) return [NSSet set];
    NSArray<NSString *> *parts = [string.lowercaseString
        componentsSeparatedByCharactersInSet:
            NSCharacterSet.alphanumericCharacterSet.invertedSet];
    NSMutableSet<NSString *> *tokens = [NSMutableSet set];
    for (NSString *part in parts) {
        if (part.length > 0) [tokens addObject:part];
    }
    return tokens;
}

// How strongly a pending entry's URL/path points at this record.
// >= 30 counts as a token match; version alone (15) never does.
static NSInteger LCDesktopPendingMatchScore(NSDictionary *entry,
                                           NSDictionary *record) {
    NSString *value = [entry[@"path"] length] > 0
        ? entry[@"path"] : (entry[@"url"] ?: @"");
    if (value.length == 0) return 0;
    NSString *decoded = [value stringByRemovingPercentEncoding] ?: value;
    NSString *compactValue = LCDesktopCompactString(decoded);
    NSSet<NSString *> *tokens = LCDesktopTokenSet(decoded);
    NSInteger score = 0;
    for (NSString *bundleId in @[record[@"originalBundleIdentifier"] ?: @"",
                                 record[@"bundleIdentifier"] ?: @""]) {
        NSString *compactId = LCDesktopCompactString(bundleId);
        if (compactId.length >= 5 &&
            [compactValue containsString:compactId]) {
            return 100;
        }
    }
    NSString *name = record[@"name"] ?: @"";
    NSString *compactName = LCDesktopCompactString(name);
    if (compactName.length >= 2 &&
        [compactValue containsString:compactName]) {
        score += 80;
    } else {
        NSInteger nameScore = 0;
        for (NSString *token in LCDesktopTokenSet(name)) {
            if (token.length >= 3 && [tokens containsObject:token]) {
                nameScore += 30;
            }
        }
        score += MIN(nameScore, 60);
    }
    // Bundle folder name (com.example_123.app -> com/example): its
    // distinctive components often show up in IPA file names.
    NSString *bundleBase = [(record[@"bundleName"] ?: @"")
        stringByDeletingPathExtension];
    NSInteger bundleScore = 0;
    for (NSString *token in LCDesktopTokenSet(bundleBase)) {
        if (token.length < 3) continue;
        if ([@[@"com", @"app", @"net", @"org", @"www"]
                containsObject:token]) continue;
        // Pure-number tokens are the reinstall timestamp, not identity.
        if ([token rangeOfCharacterFromSet:
                NSCharacterSet.decimalDigitCharacterSet.invertedSet]
                .location == NSNotFound) continue;
        if ([tokens containsObject:token]) bundleScore += 15;
    }
    score += MIN(bundleScore, 30);
    if ([record[@"version"] length] > 0 &&
        [tokens containsObject:[record[@"version"] lowercaseString]]) {
        score += 15;
    }
    if ([record[@"buildVersion"] length] > 0 &&
        [tokens containsObject:[record[@"buildVersion"] lowercaseString]]) {
        score += 5;
    }
    return score;
}

@interface LCDesktopLedger : NSObject
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *records;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *pending;
+ (instancetype)sharedLedger;
- (void)loadIfNeeded;
- (void)save;
- (void)syncWithApps:(NSArray<LCDesktopApp *> *)apps;
// Detail-page fallback: fill an empty record from captured pending
// entries automatically (exact > token > latest fresh). Returns YES
// when the record changed. The manual picker stays as a re-pick entry.
- (BOOL)autoFillPendingForRecord:(NSMutableDictionary *)record;
- (NSMutableDictionary *)recordForBundleName:(NSString *)bundleName;
- (NSArray<NSMutableDictionary *> *)uninstalledRecords;
- (void)recordPendingURLString:(NSString *)urlString;
- (void)recordPendingFilePath:(NSString *)path;
- (void)applyManualInstallURL:(NSString *)urlString
                    forRecord:(NSMutableDictionary *)record;
- (void)applyManualInstallFilePath:(NSString *)path
                         forRecord:(NSMutableDictionary *)record;
- (void)associatePendingEntry:(NSDictionary *)entry
                    forRecord:(NSMutableDictionary *)record;
- (void)refreshSourceMatchesWithCompletion:(void (^)(BOOL changed))completion;
- (NSURL *)exportFileURL;
- (BOOL)importLedgerData:(NSData *)data error:(NSError **)error;
@end

@interface LCDesktopLedger ()
@property (nonatomic) BOOL loaded;
@property (nonatomic, copy) NSString *filePath;
@property (nonatomic, copy) NSString *createdAt;
@property (nonatomic) NSInteger syncCount;
- (BOOL)recordIsEmptyForAutoFill:(NSDictionary *)record;
- (void)identifyPendingEntry:(NSMutableDictionary *)entry;
- (BOOL)pendingEntry:(NSDictionary *)entry
    matchesRecordBundleId:(NSDictionary *)record;
- (BOOL)pendingEntryHasKnownBundleId:(NSDictionary *)entry;
- (void)applyPendingEntry:(NSDictionary *)entry
                 toRecord:(NSMutableDictionary *)record;
- (void)consumePendingEntry:(NSDictionary *)entry;
- (NSMutableDictionary *)exactFilePendingForRecord:(NSDictionary *)record
                                             among:(NSArray *)entries
                                            strict:(BOOL)strict;
- (NSMutableDictionary *)bestPendingForRecord:(NSDictionary *)record
                                        among:(NSArray *)entries
                         allowAmbiguousLatest:(BOOL)allowAmbiguousLatest;
- (void)autoFillEmptyRecordsAtDate:(NSDate *)now firstSync:(BOOL)firstSync;
@end

@implementation LCDesktopLedger

+ (instancetype)sharedLedger {
    static LCDesktopLedger *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [LCDesktopLedger new]; });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _records = [NSMutableArray array];
        _pending = [NSMutableArray array];
    }
    return self;
}

- (NSString *)ledgerFilePath {
    if (self.filePath) return self.filePath;
    NSString *sharedRoot = LCDesktopSharedRootPath();
    NSString *dir = sharedRoot ?: LCDesktopDocumentsPath();
    self.filePath = [dir stringByAppendingPathComponent:@"LCDesktopLedger.json"];
    return self.filePath;
}

- (void)loadIfNeeded {
    if (self.loaded) return;
    self.loaded = YES;
    NSData *data = [NSData dataWithContentsOfFile:[self ledgerFilePath]];
    if (!data) {
        self.createdAt = LCDesktopISODateString([NSDate date]);
        return;
    }
    NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data
        options:0 error:nil];
    if (![root isKindOfClass:NSDictionary.class]) {
        self.createdAt = LCDesktopISODateString([NSDate date]);
        return;
    }
    self.createdAt = root[@"createdAt"] ?: LCDesktopISODateString([NSDate date]);
    self.syncCount = [root[@"syncCount"] integerValue];
    for (NSDictionary *record in root[@"records"] ?: @[]) {
        if ([record isKindOfClass:NSDictionary.class]) {
            NSMutableDictionary *mutable = [record mutableCopy];
            // Ledgers written before installFilePath existed.
            if (!mutable[@"installFilePath"]) mutable[@"installFilePath"] = @"";
            if (!mutable[@"installFileOrigin"]) {
                mutable[@"installFileOrigin"] = @"";
            }
            [self.records addObject:mutable];
        }
    }
    for (NSDictionary *entry in root[@"pending"] ?: @[]) {
        // Older ledgers only have {url, time}; kind defaults to url.
        if ([entry isKindOfClass:NSDictionary.class] &&
            ([entry[@"url"] isKindOfClass:NSString.class] ||
             [entry[@"path"] isKindOfClass:NSString.class])) {
            [self.pending addObject:[entry mutableCopy]];
        }
    }
}

- (NSData *)serializedDataPretty:(BOOL)pretty {
    NSDictionary *root = @{
        @"version": @1,
        @"createdAt": self.createdAt ?: LCDesktopISODateString([NSDate date]),
        @"syncCount": @(self.syncCount),
        @"records": self.records ?: @[],
        @"pending": self.pending ?: @[],
    };
    NSJSONWritingOptions options = pretty
        ? (NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys) : 0;
    return [NSJSONSerialization dataWithJSONObject:root options:options error:nil];
}

- (void)save {
    [self loadIfNeeded];
    NSData *data = [self serializedDataPretty:NO];
    if (!data) return;
    NSString *path = [self ledgerFilePath];
    [NSFileManager.defaultManager
        createDirectoryAtPath:path.stringByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:nil];
    [data writeToFile:path atomically:YES];
}

- (NSMutableDictionary *)recordForBundleName:(NSString *)bundleName {
    [self loadIfNeeded];
    for (NSMutableDictionary *record in self.records) {
        if ([record[@"bundleName"] isEqualToString:bundleName]) return record;
    }
    return nil;
}

- (NSArray<NSMutableDictionary *> *)uninstalledRecords {
    [self loadIfNeeded];
    NSMutableArray *out = [NSMutableArray array];
    for (NSMutableDictionary *record in self.records) {
        if (![record[@"installed"] boolValue]) [out addObject:record];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(a[@"name"] ?: @"") localizedStandardCompare:(b[@"name"] ?: @"")];
    }];
    return out;
}

// Most recent pending download inside [earliest, now], or nil.
- (NSMutableDictionary *)latestPendingSince:(NSDate *)earliest {
    NSMutableDictionary *best = nil;
    NSDate *bestDate = nil;
    for (NSMutableDictionary *entry in self.pending) {
        NSDate *date = LCDesktopDateFromISOString(entry[@"time"]);
        if (!date) continue;
        if (earliest && [date compare:earliest] == NSOrderedAscending) continue;
        if (!bestDate || [date compare:bestDate] == NSOrderedDescending) {
            best = entry;
            bestDate = date;
        }
    }
    return best;
}

// Empty = no link and no file path, and not a protected provenance.
// Such records are the auto-fill candidates; manual/captured/local-file
// values are never overwritten automatically.
- (BOOL)recordIsEmptyForAutoFill:(NSDictionary *)record {
    if ([record[@"installURL"] length] > 0) return NO;
    if ([record[@"installFilePath"] length] > 0) return NO;
    NSString *origin = record[@"origin"] ?: @"unknown";
    return ![origin isEqualToString:@"manual"] &&
           ![origin isEqualToString:@"captured"] &&
           ![origin isEqualToString:@"local-file"];
}

// Stamp a file pending entry with its packaged bundle id + version when
// readable, so exact matching works for captured files too (not just
// leftover Inbox files). Retried while unknown: a file still being
// copied in may not parse yet at capture time.
- (void)identifyPendingEntry:(NSMutableDictionary *)entry {
    if (![entry[@"kind"] isEqualToString:@"file"]) return;
    if ([entry[@"path"] length] == 0) return;
    if ([entry[@"bundleId"] length] > 0) return;
    NSDictionary *identified =
        LCDesktopIdentifiedIPAFile(entry[@"path"], nil);
    if ([identified[@"bundleId"] length] > 0) {
        entry[@"bundleId"] = identified[@"bundleId"];
        entry[@"version"] = identified[@"version"] ?: @"";
    }
}

- (BOOL)pendingEntryHasKnownBundleId:(NSDictionary *)entry {
    return [entry[@"bundleId"] length] > 0;
}

- (BOOL)pendingEntry:(NSDictionary *)entry
    matchesRecordBundleId:(NSDictionary *)record {
    NSString *bundleId = entry[@"bundleId"] ?: @"";
    if (bundleId.length == 0) return NO;
    return [bundleId isEqualToString:
                (record[@"originalBundleIdentifier"] ?: @"")] ||
           [bundleId isEqualToString:(record[@"bundleIdentifier"] ?: @"")];
}

// Auto-fill application: the captured entry describes the install, so
// it replaces the other kind's stale value (same as adoption).
- (void)applyPendingEntry:(NSDictionary *)entry
                 toRecord:(NSMutableDictionary *)record {
    if ([entry[@"kind"] isEqualToString:@"file"] &&
        [entry[@"path"] length] > 0) {
        record[@"installFilePath"] = entry[@"path"];
        record[@"installFileOrigin"] =
            [entry[@"leftover"] boolValue] ? @"inbox-match" : @"local-file";
        record[@"installURL"] = @"";
        record[@"sourceURL"] = @"";
        record[@"origin"] = @"local-file";
    } else if ([entry[@"url"] length] > 0) {
        record[@"installURL"] = entry[@"url"];
        record[@"origin"] = @"captured";
        record[@"installFilePath"] = @"";
        record[@"installFileOrigin"] = @"";
    }
}

- (void)consumePendingEntry:(NSDictionary *)entry {
    NSMutableArray *kept = [NSMutableArray array];
    for (NSMutableDictionary *candidate in self.pending) {
        BOOL same = candidate == entry ||
            ([entry[@"path"] length] > 0 &&
             [candidate[@"path"] isEqualToString:entry[@"path"]]) ||
            ([entry[@"url"] length] > 0 &&
             [candidate[@"url"] isEqualToString:entry[@"url"]] &&
             [candidate[@"time"] isEqualToString:(entry[@"time"] ?: @"")]);
        if (!same) [kept addObject:candidate];
    }
    self.pending = kept;
}

// Exact packaged-bundle-id file match. Strict mode (sync): several
// matching files only resolve via a unique version match, otherwise
// ambiguous -> nil. Non-strict (detail page / install event): version
// match wins, else the most recent matching file.
- (NSMutableDictionary *)exactFilePendingForRecord:(NSDictionary *)record
                                             among:(NSArray *)entries
                                            strict:(BOOL)strict {
    NSMutableArray<NSMutableDictionary *> *matches = [NSMutableArray array];
    for (NSMutableDictionary *entry in entries) {
        [self identifyPendingEntry:entry];
        if (![self pendingEntry:entry matchesRecordBundleId:record]) continue;
        if (![NSFileManager.defaultManager
                fileExistsAtPath:entry[@"path"]]) continue;
        [matches addObject:entry];
    }
    if (matches.count == 0) return nil;
    if (matches.count == 1) return matches.firstObject;
    if ([record[@"version"] length] > 0) {
        NSMutableArray<NSMutableDictionary *> *sameVersion =
            [NSMutableArray array];
        for (NSMutableDictionary *entry in matches) {
            if ([entry[@"version"] isEqualToString:record[@"version"]]) {
                [sameVersion addObject:entry];
            }
        }
        if (sameVersion.count == 1) return sameVersion.firstObject;
        if (sameVersion.count > 1) matches = sameVersion;
    }
    if (strict) return nil;
    NSMutableDictionary *best = nil;
    NSDate *bestDate = nil;
    for (NSMutableDictionary *entry in matches) {
        NSDate *date = LCDesktopDateFromISOString(entry[@"time"]);
        if (!bestDate || (date &&
            [date compare:bestDate] == NSOrderedDescending)) {
            best = entry;
            bestDate = date;
        }
    }
    return best;
}

// Best pending entry for one record among eligible entries: exact file
// match first, then a unique highest token score. Entries whose known
// packaged bundle id belongs to a different app are never eligible.
// allowAmbiguousLatest (detail page / install event) falls back to the
// most recent eligible entry; sync auto-fill passes NO here and uses
// its own cross-candidate uniqueness rules instead.
- (NSMutableDictionary *)bestPendingForRecord:(NSDictionary *)record
                                        among:(NSArray *)entries
                         allowAmbiguousLatest:(BOOL)allowAmbiguousLatest {
    NSMutableArray<NSMutableDictionary *> *eligible = [NSMutableArray array];
    for (NSMutableDictionary *entry in entries) {
        [self identifyPendingEntry:entry];
        if ([self pendingEntryHasKnownBundleId:entry] &&
            ![self pendingEntry:entry matchesRecordBundleId:record]) {
            continue;
        }
        [eligible addObject:entry];
    }
    NSMutableDictionary *exact = [self exactFilePendingForRecord:record
                                                           among:eligible
                                                          strict:NO];
    if (exact) return exact;
    NSMutableDictionary *best = nil;
    NSInteger bestScore = 0;
    BOOL tied = NO;
    for (NSMutableDictionary *entry in eligible) {
        NSInteger score = LCDesktopPendingMatchScore(entry, record);
        if (score < 30) continue;
        if (score > bestScore) {
            best = entry;
            bestScore = score;
            tied = NO;
        } else if (score == bestScore) {
            tied = YES;
        }
    }
    if (best && !tied) return best;
    if (!allowAmbiguousLatest) return nil;
    // Detail page: the user opened this app, so the most recent fresh
    // capture is the intended fill even without a token signal.
    NSMutableDictionary *latest = nil;
    NSDate *latestDate = nil;
    for (NSMutableDictionary *entry in eligible) {
        NSDate *date = LCDesktopDateFromISOString(entry[@"time"]);
        if (!date) continue;
        if (!latestDate ||
            [date compare:latestDate] == NSOrderedDescending) {
            latest = entry;
            latestDate = date;
        }
    }
    return latest;
}

- (void)prunePending {
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-7 * 24 * 3600];
    NSMutableArray *kept = [NSMutableArray array];
    for (NSMutableDictionary *entry in self.pending) {
        NSDate *date = LCDesktopDateFromISOString(entry[@"time"]);
        if (date && [date compare:cutoff] != NSOrderedAscending) {
            [kept addObject:entry];
        }
    }
    while (kept.count > 50) [kept removeObjectAtIndex:0];
    self.pending = kept;
}

// Recent leftover IPAs (Inbox/Documents) become pending file candidates
// stamped with the file's modification time, so the same freshness rules
// as captured downloads decide adoption. Files already recorded on a
// record, or already pending, are not re-added (a consumed candidate
// must not resurrect on every sync).
- (void)refreshPendingFromLeftoverFiles:(NSArray<NSDictionary *> *)files {
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-7 * 24 * 3600];
    NSMutableSet<NSString *> *known = [NSMutableSet set];
    for (NSDictionary *entry in self.pending) {
        if (entry[@"path"]) [known addObject:entry[@"path"]];
    }
    for (NSDictionary *record in self.records) {
        if ([record[@"installFilePath"] length] > 0) {
            [known addObject:record[@"installFilePath"]];
        }
    }
    for (NSDictionary *file in files) {
        NSDate *mtime = file[@"mtime"];
        if ([mtime compare:cutoff] == NSOrderedAscending) continue;
        if ([known containsObject:file[@"path"]]) continue;
        NSMutableDictionary *entry = [@{
            @"kind": @"file",
            @"path": file[@"path"],
            @"time": LCDesktopISODateString(mtime),
            @"leftover": @YES,
        } mutableCopy];
        NSDictionary *identified =
            LCDesktopIdentifiedIPAFile(file[@"path"], mtime);
        if ([identified[@"bundleId"] length] > 0) {
            entry[@"bundleId"] = identified[@"bundleId"];
            entry[@"version"] = identified[@"version"] ?: @"";
        }
        [self.pending addObject:entry];
        [known addObject:file[@"path"]];
    }
}

// Stock apps with no link and no path: fill the path only when a
// leftover IPA's packaged bundle identifier matches the record exactly
// (version breaks ties between several files; still ambiguous -> leave
// empty rather than guess).
- (void)backfillLocalFilePathsFromLeftoverFiles:(NSArray<NSDictionary *> *)files {
    if (files.count == 0) return;
    NSMutableArray<NSDictionary *> *identified = [NSMutableArray array];
    for (NSDictionary *file in files) {
        NSDictionary *hit =
            LCDesktopIdentifiedIPAFile(file[@"path"], file[@"mtime"]);
        if ([hit[@"bundleId"] length] > 0) {
            [identified addObject:@{@"path": file[@"path"],
                                    @"bundleId": hit[@"bundleId"],
                                    @"version": hit[@"version"]}];
        }
    }
    if (identified.count == 0) return;
    for (NSMutableDictionary *record in self.records) {
        if (![record[@"installed"] boolValue]) continue;
        if ([record[@"installURL"] length] > 0) continue;
        if ([record[@"installFilePath"] length] > 0) continue;
        NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
        for (NSDictionary *candidate in identified) {
            if ([candidate[@"bundleId"]
                    isEqualToString:(record[@"originalBundleIdentifier"] ?: @"")] ||
                [candidate[@"bundleId"]
                    isEqualToString:(record[@"bundleIdentifier"] ?: @"")]) {
                [matches addObject:candidate];
            }
        }
        NSDictionary *chosen = nil;
        if (matches.count == 1) {
            chosen = matches.firstObject;
        } else if (matches.count > 1 && [record[@"version"] length] > 0) {
            NSMutableArray<NSDictionary *> *sameVersion =
                [NSMutableArray array];
            for (NSDictionary *candidate in matches) {
                if ([candidate[@"version"] isEqualToString:record[@"version"]]) {
                    [sameVersion addObject:candidate];
                }
            }
            if (sameVersion.count == 1) chosen = sameVersion.firstObject;
        }
        if (chosen) {
            record[@"installFilePath"] = chosen[@"path"];
            record[@"installFileOrigin"] = @"inbox-match";
            record[@"origin"] = @"local-file";
        }
    }
}

// Auto-fill empty installed records from captured pending entries, so
// a capture lands on its app without the user picking it by hand.
// Order: exact packaged-bundle-id file match (any age, file must still
// exist, first sync included), then token matches that are unique on
// both sides, then uniqueness (single empty candidate adopts the best
// fresh capture). Fresh = inside the same 2-hour window adoption uses.
// Genuine ambiguity (several candidates, several captures, no token
// signal) is left for the detail page, which auto-fills on open.
- (void)autoFillEmptyRecordsAtDate:(NSDate *)now firstSync:(BOOL)firstSync {
    // Exact file matches first; also drop pending entries whose path a
    // record already carries (e.g. just backfilled from a leftover).
    NSMutableArray *kept = [NSMutableArray array];
    NSMutableSet<NSString *> *recordedPaths = [NSMutableSet set];
    for (NSDictionary *record in self.records) {
        if ([record[@"installFilePath"] length] > 0) {
            [recordedPaths addObject:record[@"installFilePath"]];
        }
    }
    for (NSMutableDictionary *entry in self.pending) {
        if ([entry[@"path"] length] > 0 &&
            [recordedPaths containsObject:entry[@"path"]]) {
            continue;
        }
        [kept addObject:entry];
    }
    self.pending = kept;

    for (NSMutableDictionary *record in self.records) {
        if (![record[@"installed"] boolValue]) continue;
        if (![self recordIsEmptyForAutoFill:record]) continue;
        NSMutableDictionary *exact =
            [self exactFilePendingForRecord:record
                                      among:self.pending
                                     strict:YES];
        if (exact) {
            [self applyPendingEntry:exact toRecord:record];
            [self consumePendingEntry:exact];
        }
    }

    NSDate *earliest = [now dateByAddingTimeInterval:-2 * 3600];
    BOOL progressed = YES;
    while (progressed) {
        progressed = NO;
        NSMutableArray<NSMutableDictionary *> *candidates =
            [NSMutableArray array];
        for (NSMutableDictionary *record in self.records) {
            if ([record[@"installed"] boolValue] &&
                [self recordIsEmptyForAutoFill:record]) {
                [candidates addObject:record];
            }
        }
        NSMutableArray<NSMutableDictionary *> *fresh =
            [NSMutableArray array];
        for (NSMutableDictionary *entry in self.pending) {
            NSDate *date = LCDesktopDateFromISOString(entry[@"time"]);
            if (!date || [date compare:earliest] == NSOrderedAscending) {
                continue;
            }
            [self identifyPendingEntry:entry];
            [fresh addObject:entry];
        }
        if (candidates.count == 0 || fresh.count == 0) break;

        // Token phase: a capture fills a record only when it token-
        // matches exactly one candidate and is that candidate's unique
        // best capture. Known-bundle-id files never enter this phase
        // for a different app (exact phase above owns them).
        for (NSMutableDictionary *entry in fresh) {
            NSMutableArray<NSMutableDictionary *> *matched =
                [NSMutableArray array];
            for (NSMutableDictionary *record in candidates) {
                if ([self pendingEntryHasKnownBundleId:entry] &&
                    ![self pendingEntry:entry
                        matchesRecordBundleId:record]) {
                    continue;
                }
                if (LCDesktopPendingMatchScore(entry, record) >= 30) {
                    [matched addObject:record];
                }
            }
            if (matched.count != 1) continue;
            NSMutableDictionary *record = matched.firstObject;
            NSMutableDictionary *best =
                [self bestPendingForRecord:record
                                     among:fresh
                      allowAmbiguousLatest:NO];
            if (best == entry) {
                [self applyPendingEntry:entry toRecord:record];
                [self consumePendingEntry:entry];
                progressed = YES;
                break;
            }
        }
        if (progressed) continue;

        // Uniqueness phase: one empty candidate adopts its best fresh
        // capture (token-best, else most recent). On the first sync
        // every stock app is a candidate, so also require a single
        // fresh capture -- many-to-many with no signal stays manual.
        if (candidates.count == 1 &&
            (!firstSync || fresh.count == 1)) {
            NSMutableDictionary *record = candidates.firstObject;
            NSMutableDictionary *best =
                [self bestPendingForRecord:record
                                     among:fresh
                      allowAmbiguousLatest:YES];
            if (best) {
                [self applyPendingEntry:best toRecord:record];
                [self consumePendingEntry:best];
                progressed = YES;
            }
        }
    }
}

// Detail-page fallback: opening an empty record is itself the signal
// which app a capture belongs to, so fill it right there -- exact
// file match, else token-best fresh capture, else the most recent
// fresh capture -- and show the filled result. The manual picker
// remains for re-picking a different capture afterwards.
- (BOOL)autoFillPendingForRecord:(NSMutableDictionary *)record {
    [self loadIfNeeded];
    if (!record || ![self recordIsEmptyForAutoFill:record]) return NO;
    NSArray<NSDictionary *> *leftoverFiles = LCDesktopLeftoverIPAFiles();
    [self refreshPendingFromLeftoverFiles:leftoverFiles];
    if ([record[@"installed"] boolValue]) {
        [self backfillLocalFilePathsFromLeftoverFiles:leftoverFiles];
    }
    if (![self recordIsEmptyForAutoFill:record]) {
        // Backfilled from a leftover IPA; drop its pending twin.
        NSMutableArray *kept = [NSMutableArray array];
        for (NSMutableDictionary *entry in self.pending) {
            if ([entry[@"path"] length] > 0 &&
                [entry[@"path"] isEqualToString:record[@"installFilePath"]]) {
                continue;
            }
            [kept addObject:entry];
        }
        self.pending = kept;
        [self save];
        return YES;
    }
    NSMutableDictionary *exact =
        [self exactFilePendingForRecord:record
                                  among:self.pending
                                 strict:NO];
    if (exact) {
        [self applyPendingEntry:exact toRecord:record];
        [self consumePendingEntry:exact];
        [self save];
        return YES;
    }
    NSDate *earliest = [NSDate dateWithTimeIntervalSinceNow:-2 * 3600];
    NSMutableArray<NSMutableDictionary *> *fresh = [NSMutableArray array];
    for (NSMutableDictionary *entry in self.pending) {
        NSDate *date = LCDesktopDateFromISOString(entry[@"time"]);
        if (!date || [date compare:earliest] == NSOrderedAscending) continue;
        [fresh addObject:entry];
    }
    NSMutableDictionary *best =
        [self bestPendingForRecord:record
                             among:fresh
              allowAmbiguousLatest:YES];
    if (!best) {
        [self prunePending];
        [self save];
        return NO;
    }
    [self applyPendingEntry:best toRecord:record];
    [self consumePendingEntry:best];
    [self save];
    return YES;
}

// Upsert the scanned apps into the ledger. New bundles and version
// changes adopt a captured pending entry -- exact file match first,
// then token-best, then most recent inside the freshness window.
// The very first sync does not adopt by recency (every pre-existing
// app looks "new" then); exact/token/uniqueness auto-fill below still
// applies, and anything ambiguous fills on detail-page open instead
// of waiting for a manual pick.
- (void)syncWithApps:(NSArray<LCDesktopApp *> *)apps {
    [self loadIfNeeded];
    NSArray<NSDictionary *> *leftoverFiles = LCDesktopLeftoverIPAFiles();
    [self refreshPendingFromLeftoverFiles:leftoverFiles];
    NSDate *now = [NSDate date];
    NSString *nowString = LCDesktopISODateString(now);
    BOOL firstSync = (self.syncCount == 0);
    self.syncCount += 1;

    // One ledger row per bundle; the scan emits one row per container.
    NSMutableDictionary<NSString *, LCDesktopApp *> *byBundleName =
        [NSMutableDictionary dictionary];
    for (LCDesktopApp *app in apps) {
        if (app.bundleName.length > 0 && !byBundleName[app.bundleName]) {
            byBundleName[app.bundleName] = app;
        }
    }

    for (NSString *bundleName in byBundleName) {
        LCDesktopApp *app = byBundleName[bundleName];
        NSMutableDictionary *record = [self recordForBundleName:bundleName];
        BOOL isNew = (record == nil);
        NSString *previousLastSeen = record[@"lastSeen"];
        BOOL versionChanged = NO;
        if (isNew) {
            record = [NSMutableDictionary dictionary];
            record[@"bundleName"] = bundleName;
            record[@"firstSeen"] = nowString;
            record[@"origin"] = @"unknown";
            record[@"installURL"] = @"";
            record[@"installFilePath"] = @"";
            record[@"installFileOrigin"] = @"";
            record[@"sourceURL"] = @"";
            // Reinstall under a new bundle folder (…_<timestamp>.app):
            // carry the link over from the vanished record of the same
            // app instead of starting from unknown.
            NSMutableDictionary *donor = nil;
            for (NSMutableDictionary *candidate in self.records) {
                if (byBundleName[candidate[@"bundleName"] ?: @""]) continue;
                BOOL sameApp =
                    (app.bundleIdentifier.length > 0 &&
                     [candidate[@"bundleIdentifier"]
                         isEqualToString:app.bundleIdentifier]) ||
                    (app.originalBundleIdentifier.length > 0 &&
                     [candidate[@"originalBundleIdentifier"]
                         isEqualToString:app.originalBundleIdentifier]);
                if (!sameApp) continue;
                if (!donor ||
                    [(candidate[@"lastSeen"] ?: @"")
                        compare:(donor[@"lastSeen"] ?: @"")] == NSOrderedDescending) {
                    donor = candidate;
                }
            }
            if (donor && ([donor[@"installURL"] length] > 0 ||
                          [donor[@"installFilePath"] length] > 0)) {
                record[@"installURL"] = donor[@"installURL"] ?: @"";
                record[@"installFilePath"] = donor[@"installFilePath"] ?: @"";
                record[@"installFileOrigin"] =
                    donor[@"installFileOrigin"] ?: @"";
                record[@"sourceURL"] = donor[@"sourceURL"] ?: @"";
                record[@"origin"] = donor[@"origin"] ?: @"unknown";
                if (donor[@"firstSeen"]) record[@"firstSeen"] = donor[@"firstSeen"];
            }
            [self.records addObject:record];
        } else {
            versionChanged =
                ![record[@"version"] isEqualToString:(app.version ?: @"")] ||
                ![record[@"buildVersion"] isEqualToString:(app.buildVersion ?: @"")];
        }

        record[@"name"] = app.name ?: @"";
        record[@"bundleIdentifier"] = app.bundleIdentifier ?: @"";
        record[@"originalBundleIdentifier"] = app.originalBundleIdentifier ?: @"";
        record[@"version"] = app.version ?: @"";
        record[@"buildVersion"] = app.buildVersion ?: @"";
        record[@"launchURL"] = [app launchURLString];
        record[@"isShared"] = @(app.isShared);
        // Private apps are only visible to their own instance; remember
        // the owner so the other instance's sync does not mark them
        // uninstalled (the ledger file itself is shared via App Group).
        record[@"privateOwner"] = app.isShared
            ? @"" : (NSBundle.mainBundle.bundleIdentifier ?: @"");
        record[@"installed"] = @YES;
        record[@"lastSeen"] = nowString;
        if (!record[@"installFilePath"]) record[@"installFilePath"] = @"";
        if (!record[@"installFileOrigin"]) record[@"installFileOrigin"] = @"";

        BOOL carriedLink = isNew &&
            (([record[@"installURL"] length] > 0 &&
              ([record[@"origin"] isEqualToString:@"manual"] ||
               [record[@"origin"] isEqualToString:@"captured"])) ||
             [record[@"installFilePath"] length] > 0);
        if (!firstSync && !carriedLink && (isNew || versionChanged)) {
            NSDate *earliest = [now dateByAddingTimeInterval:-2 * 3600];
            if (versionChanged && previousLastSeen) {
                NSDate *seen = LCDesktopDateFromISOString(previousLastSeen);
                if (seen) {
                    NSDate *bound = [seen dateByAddingTimeInterval:-120];
                    if ([bound compare:earliest] == NSOrderedDescending) {
                        earliest = bound;
                    }
                }
            }
            NSMutableArray<NSMutableDictionary *> *fresh =
                [NSMutableArray array];
            for (NSMutableDictionary *entry in self.pending) {
                NSDate *date = LCDesktopDateFromISOString(entry[@"time"]);
                if (date &&
                    [date compare:earliest] != NSOrderedAscending) {
                    [fresh addObject:entry];
                }
            }
            NSMutableDictionary *pending =
                [self bestPendingForRecord:record
                                     among:fresh
                      allowAmbiguousLatest:YES];
            if (pending) {
                // The adopted entry describes this install event, so it
                // replaces the other kind's stale value.
                [self applyPendingEntry:pending toRecord:record];
                [self consumePendingEntry:pending];
            }
        }
    }

    NSString *instanceId = NSBundle.mainBundle.bundleIdentifier ?: @"";
    for (NSMutableDictionary *record in self.records) {
        if (byBundleName[record[@"bundleName"] ?: @""]) continue;
        NSString *owner = record[@"privateOwner"] ?: @"";
        BOOL visibleHere = [record[@"isShared"] boolValue] ||
            owner.length == 0 || [owner isEqualToString:instanceId];
        if (visibleHere) {
            record[@"installed"] = @NO; // keep the record, mark uninstalled
        }
    }
    [self backfillLocalFilePathsFromLeftoverFiles:leftoverFiles];
    // Captures fill empty records by themselves (exact / token /
    // uniqueness); the user never has to pick when it is clear.
    [self autoFillEmptyRecordsAtDate:now firstSync:firstSync];
    [self prunePending];
    [self save];
}

- (void)recordPendingURLString:(NSString *)urlString {
    if (urlString.length == 0) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self loadIfNeeded];
        if ([[self sourceURLStrings] containsObject:urlString]) return;
        // The same download often surfaces through several NSURLSession
        // entry points; collapse repeats inside a few seconds.
        NSDate *recent = [NSDate dateWithTimeIntervalSinceNow:-10];
        for (NSDictionary *entry in self.pending) {
            if ([entry[@"url"] isEqualToString:urlString]) {
                NSDate *date = LCDesktopDateFromISOString(entry[@"time"]);
                if (date && [date compare:recent] != NSOrderedAscending) return;
            }
        }
        [self.pending addObject:[@{
            @"url": urlString,
            @"time": LCDesktopISODateString([NSDate date]),
        } mutableCopy]];
        [self prunePending];
        [self save];
    });
}

- (void)recordPendingFilePath:(NSString *)path {
    if (path.length == 0 || LCDesktopSuppressFileCapture) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self loadIfNeeded];
        // Copy + read + unzip of one install fire several events for the
        // same path; keep one pending entry and refresh its time.
        for (NSMutableDictionary *entry in self.pending) {
            if ([entry[@"path"] isEqualToString:path]) {
                entry[@"time"] = LCDesktopISODateString([NSDate date]);
                [self identifyPendingEntry:entry];
                [self save];
                return;
            }
        }
        NSMutableDictionary *entry = [@{
            @"kind": @"file",
            @"path": path,
            @"time": LCDesktopISODateString([NSDate date]),
        } mutableCopy];
        // Stamp the packaged bundle id right away when readable, so
        // sync can exact-match this capture to its app by itself.
        [self identifyPendingEntry:entry];
        [self.pending addObject:entry];
        [self prunePending];
        [self save];
    });
}

- (void)applyManualInstallURL:(NSString *)urlString
                    forRecord:(NSMutableDictionary *)record {
    [self loadIfNeeded];
    NSString *trimmed = [urlString
        stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    record[@"installURL"] = trimmed;
    if (trimmed.length > 0) {
        record[@"origin"] = @"manual";
    } else {
        record[@"sourceURL"] = @"";
        record[@"origin"] = [record[@"installFilePath"] length] > 0
            ? @"local-file" : @"unknown";
    }
    [self save];
}

- (void)applyManualInstallFilePath:(NSString *)path
                         forRecord:(NSMutableDictionary *)record {
    [self loadIfNeeded];
    NSString *trimmed = [path
        stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    record[@"installFilePath"] = trimmed;
    record[@"installFileOrigin"] = trimmed.length > 0 ? @"manual" : @"";
    if ([record[@"installURL"] length] == 0) {
        record[@"origin"] = trimmed.length > 0 ? @"local-file" : @"unknown";
    }
    [self save];
}

- (void)associatePendingEntry:(NSDictionary *)entry
                    forRecord:(NSMutableDictionary *)record {
    [self loadIfNeeded];
    if ([entry[@"kind"] isEqualToString:@"file"] &&
        [entry[@"path"] length] > 0) {
        record[@"installFilePath"] = entry[@"path"];
        record[@"installFileOrigin"] =
            [entry[@"leftover"] boolValue] ? @"inbox-match" : @"local-file";
        NSString *origin = record[@"origin"] ?: @"unknown";
        if ([record[@"installURL"] length] == 0 ||
            [origin isEqualToString:@"source-match"] ||
            [origin isEqualToString:@"unknown"]) {
            record[@"origin"] = @"local-file";
        }
    } else if ([entry[@"url"] length] > 0) {
        record[@"installURL"] = entry[@"url"];
        record[@"origin"] = @"captured";
    }
    [self consumePendingEntry:entry];
    [self save];
}

#pragma mark Source matching

// Source URLs LiveContainer itself persists (LCAltStoreSourcesView writes
// [String] under this key). Fall back to scanning the preferences folder
// in case the host defaults domain differs (combined SideStore build).
- (NSArray<NSString *> *)sourceURLStrings {
    id value = [NSUserDefaults.standardUserDefaults
        objectForKey:@"LCAltStoreSourceURLs"];
    NSMutableArray<NSString *> *urls = [NSMutableArray array];
    if ([value isKindOfClass:NSArray.class]) {
        for (id entry in (NSArray *)value) {
            if ([entry isKindOfClass:NSString.class] &&
                [(NSString *)entry length] > 0) {
                [urls addObject:entry];
            }
        }
    }
    if (urls.count > 0) return urls;
    NSString *prefs = [[LCDesktopDocumentsPath()
        stringByDeletingLastPathComponent]
        stringByAppendingPathComponent:@"Library/Preferences"];
    NSArray<NSString *> *files = [NSFileManager.defaultManager
        contentsOfDirectoryAtPath:prefs error:nil];
    for (NSString *file in files ?: @[]) {
        if (![file hasSuffix:@".plist"]) continue;
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:
            [prefs stringByAppendingPathComponent:file]];
        id entries = plist[@"LCAltStoreSourceURLs"];
        if (![entries isKindOfClass:NSArray.class]) continue;
        for (id entry in (NSArray *)entries) {
            if ([entry isKindOfClass:NSString.class] &&
                [(NSString *)entry length] > 0 &&
                ![urls containsObject:entry]) {
                [urls addObject:entry];
            }
        }
    }
    return urls;
}

// Flatten one AltStore source JSON into candidates:
// bundleIdentifier -> [ {sourceURL, downloadURL, version}, ... ]
// Handles both versions[] and the legacy top-level downloadURL shape.
- (void)collectCandidatesFromSourceJSON:(NSDictionary *)json
                              sourceURL:(NSString *)sourceURL
                                   into:(NSMutableDictionary *)candidates {
    NSArray *apps = json[@"apps"];
    if (![apps isKindOfClass:NSArray.class]) return;
    for (NSDictionary *app in apps) {
        if (![app isKindOfClass:NSDictionary.class]) continue;
        NSString *bundleId = app[@"bundleIdentifier"];
        if (![bundleId isKindOfClass:NSString.class] || bundleId.length == 0) {
            continue;
        }
        NSMutableArray *list = candidates[bundleId];
        if (!list) {
            list = [NSMutableArray array];
            candidates[bundleId] = list;
        }
        NSArray *versions = app[@"versions"];
        if ([versions isKindOfClass:NSArray.class] && versions.count > 0) {
            for (NSDictionary *version in versions) {
                if (![version isKindOfClass:NSDictionary.class]) continue;
                NSString *download = version[@"downloadURL"];
                if (![download isKindOfClass:NSString.class] ||
                    download.length == 0) continue;
                [list addObject:@{
                    @"sourceURL": sourceURL,
                    @"downloadURL": download,
                    @"version": [version[@"version"] isKindOfClass:NSString.class]
                        ? version[@"version"] : @"",
                }];
            }
        } else {
            NSString *download = app[@"downloadURL"];
            if ([download isKindOfClass:NSString.class] && download.length > 0) {
                [list addObject:@{
                    @"sourceURL": sourceURL,
                    @"downloadURL": download,
                    @"version": [app[@"version"] isKindOfClass:NSString.class]
                        ? app[@"version"] : @"",
                }];
            }
        }
    }
}

// Fetch every added source (async, failures silent) and backfill
// installURL/sourceURL for installed records that have no manual or
// captured link. Prefers the candidate whose version equals the
// installed version; otherwise the first candidate wins.
- (void)refreshSourceMatchesWithCompletion:(void (^)(BOOL changed))completion {
    [self loadIfNeeded];
    // Opening/closing the list repeatedly should not hammer the sources.
    static NSDate *lastFetch = nil;
    if (lastFetch && [lastFetch timeIntervalSinceNow] > -300) {
        if (completion) completion(NO);
        return;
    }
    lastFetch = [NSDate date];
    NSArray<NSString *> *sourceURLs = [self sourceURLStrings];
    if (sourceURLs.count == 0) {
        if (completion) completion(NO);
        return;
    }
    NSMutableDictionary *candidates = [NSMutableDictionary dictionary];
    dispatch_group_t group = dispatch_group_create();
    NSObject *lock = [NSObject new];
    for (NSString *sourceURL in sourceURLs) {
        NSURL *url = [NSURL URLWithString:sourceURL];
        if (!url) continue;
        if (url.isFileURL) {
            NSData *data = [NSData dataWithContentsOfURL:url];
            NSDictionary *json = data
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil]
                : nil;
            if ([json isKindOfClass:NSDictionary.class]) {
                @synchronized (lock) {
                    [self collectCandidatesFromSourceJSON:json
                        sourceURL:sourceURL into:candidates];
                }
            }
            continue;
        }
        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.timeoutInterval = 15;
        dispatch_group_enter(group);
        [[NSURLSession.sharedSession dataTaskWithRequest:request
            completionHandler:^(NSData *data, NSURLResponse *response,
                                NSError *error) {
            if (data && !error) {
                NSDictionary *json = [NSJSONSerialization
                    JSONObjectWithData:data options:0 error:nil];
                if ([json isKindOfClass:NSDictionary.class]) {
                    @synchronized (lock) {
                        [self collectCandidatesFromSourceJSON:json
                            sourceURL:sourceURL into:candidates];
                    }
                }
            }
            dispatch_group_leave(group);
        }] resume];
    }
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        BOOL changed = NO;
        for (NSMutableDictionary *record in self.records) {
            if (![record[@"installed"] boolValue]) continue;
            NSString *origin = record[@"origin"] ?: @"unknown";
            if ([origin isEqualToString:@"manual"] ||
                [origin isEqualToString:@"captured"] ||
                [origin isEqualToString:@"local-file"]) continue;
            NSArray<NSDictionary *> *matches = nil;
            for (NSString *key in @[record[@"originalBundleIdentifier"] ?: @"",
                                    record[@"bundleIdentifier"] ?: @""]) {
                if (key.length > 0 && candidates[key]) {
                    matches = candidates[key];
                    break;
                }
            }
            if (!matches) {
                // LiveContainer may rewrite the bundle id with a team
                // suffix; accept sourceId + "." prefix matches.
                NSString *bundleId = record[@"bundleIdentifier"] ?: @"";
                for (NSString *key in candidates) {
                    if ([bundleId hasPrefix:[key stringByAppendingString:@"."]]) {
                        matches = candidates[key];
                        break;
                    }
                }
            }
            if (matches.count == 0) continue;
            NSDictionary *chosen = matches.firstObject;
            for (NSDictionary *candidate in matches) {
                if ([candidate[@"version"] isEqualToString:(record[@"version"] ?: @"")] &&
                    [record[@"version"] length] > 0) {
                    chosen = candidate;
                    break;
                }
            }
            if (![record[@"installURL"] isEqualToString:chosen[@"downloadURL"]] ||
                ![record[@"sourceURL"] isEqualToString:chosen[@"sourceURL"]] ||
                ![origin isEqualToString:@"source-match"]) {
                record[@"installURL"] = chosen[@"downloadURL"];
                record[@"sourceURL"] = chosen[@"sourceURL"];
                record[@"origin"] = @"source-match";
                changed = YES;
            }
        }
        if (changed) [self save];
        if (completion) completion(changed);
    });
}

#pragma mark Export / import

- (NSURL *)exportFileURL {
    [self loadIfNeeded];
    NSData *data = [self serializedDataPretty:YES];
    if (!data) return nil;
    NSString *path = [NSTemporaryDirectory()
        stringByAppendingPathComponent:@"LCDesktopLedger.json"];
    if (![data writeToFile:path atomically:YES]) return nil;
    return [NSURL fileURLWithPath:path];
}

// Merge an exported ledger back in (no UI in v1; kept ready for a
// restore entry point). Manual/captured links win over inferred ones.
- (BOOL)importLedgerData:(NSData *)data error:(NSError **)error {
    [self loadIfNeeded];
    NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data
        options:0 error:error];
    if (![root isKindOfClass:NSDictionary.class] ||
        ![root[@"records"] isKindOfClass:NSArray.class]) {
        if (error && !*error) {
            *error = [NSError errorWithDomain:@"LCDesktopLedger" code:1
                userInfo:@{NSLocalizedDescriptionKey: @"记录文件格式不对"}];
        }
        return NO;
    }
    for (NSDictionary *incoming in root[@"records"]) {
        if (![incoming isKindOfClass:NSDictionary.class]) continue;
        NSString *bundleName = incoming[@"bundleName"];
        if (![bundleName isKindOfClass:NSString.class] || bundleName.length == 0) {
            continue;
        }
        NSMutableDictionary *existing = [self recordForBundleName:bundleName];
        if (!existing) {
            NSMutableDictionary *record = [incoming mutableCopy];
            if (!record[@"installFilePath"]) record[@"installFilePath"] = @"";
            if (!record[@"installFileOrigin"]) {
                record[@"installFileOrigin"] = @"";
            }
            record[@"installed"] = @NO; // next sync re-marks what exists
            [self.records addObject:record];
            continue;
        }
        BOOL existingStrong =
            [existing[@"origin"] isEqualToString:@"manual"] ||
            [existing[@"origin"] isEqualToString:@"captured"] ||
            [existing[@"origin"] isEqualToString:@"local-file"];
        if (!existingStrong && [incoming[@"installURL"] length] > 0) {
            existing[@"installURL"] = incoming[@"installURL"];
            existing[@"sourceURL"] = incoming[@"sourceURL"] ?: @"";
            existing[@"origin"] = incoming[@"origin"] ?: @"unknown";
        }
        if ([existing[@"installFilePath"] length] == 0 &&
            [incoming[@"installFilePath"] length] > 0) {
            existing[@"installFilePath"] = incoming[@"installFilePath"];
            existing[@"installFileOrigin"] =
                incoming[@"installFileOrigin"] ?: @"";
            if ([existing[@"installURL"] length] == 0) {
                existing[@"origin"] = @"local-file";
            }
        }
    }
    [self save];
    return YES;
}

@end

#pragma mark - Install download capture

// Observe (never intercept or modify) download/data task creation in the
// host process and remember IPA-like URLs. LiveContainer's install-from-
// URL, itms-services handling and source modules' self-download all run
// in this process, so the URL that actually gets installed is seen here
// even when the install started outside any source. The next ledger
// sync attaches it to the new/updated app. Local-file installs create
// no network task and simply stay unknown until manually filled in.
static BOOL LCDesktopShouldCaptureURL(NSURL *url) {
    if (!url) return NO;
    NSString *scheme = url.scheme.lowercaseString ?: @"";
    if ([scheme isEqualToString:@"itms-services"]) return YES;
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) {
        return NO;
    }
    NSString *ext = url.pathExtension.lowercaseString ?: @"";
    if ([ext isEqualToString:@"ipa"] || [ext isEqualToString:@"plist"]) return YES;
    NSString *query = url.query.lowercaseString ?: @"";
    return [query containsString:@".ipa"];
}

static void LCDesktopCaptureURL(NSURL *url) {
    if (!LCDesktopShouldCaptureURL(url)) return;
    [LCDesktopLedger.sharedLedger recordPendingURLString:url.absoluteString];
}

@interface NSURLSession (LCDesktopCapture)
- (NSURLSessionDataTask *)lcd_dataTaskWithURL:(NSURL *)url;
- (NSURLSessionDataTask *)lcd_dataTaskWithRequest:(NSURLRequest *)request;
- (NSURLSessionDataTask *)lcd_dataTaskWithURL:(NSURL *)url
    completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))handler;
- (NSURLSessionDataTask *)lcd_dataTaskWithRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))handler;
- (NSURLSessionDownloadTask *)lcd_downloadTaskWithURL:(NSURL *)url;
- (NSURLSessionDownloadTask *)lcd_downloadTaskWithRequest:(NSURLRequest *)request;
- (NSURLSessionDownloadTask *)lcd_downloadTaskWithURL:(NSURL *)url
    completionHandler:(void (^)(NSURL *, NSURLResponse *, NSError *))handler;
- (NSURLSessionDownloadTask *)lcd_downloadTaskWithRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURL *, NSURLResponse *, NSError *))handler;
@end

@implementation NSURLSession (LCDesktopCapture)

- (NSURLSessionDataTask *)lcd_dataTaskWithURL:(NSURL *)url {
    LCDesktopCaptureURL(url);
    return [self lcd_dataTaskWithURL:url];
}
- (NSURLSessionDataTask *)lcd_dataTaskWithRequest:(NSURLRequest *)request {
    LCDesktopCaptureURL(request.URL);
    return [self lcd_dataTaskWithRequest:request];
}
- (NSURLSessionDataTask *)lcd_dataTaskWithURL:(NSURL *)url
    completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))handler {
    LCDesktopCaptureURL(url);
    return [self lcd_dataTaskWithURL:url completionHandler:handler];
}
- (NSURLSessionDataTask *)lcd_dataTaskWithRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))handler {
    LCDesktopCaptureURL(request.URL);
    return [self lcd_dataTaskWithRequest:request completionHandler:handler];
}
- (NSURLSessionDownloadTask *)lcd_downloadTaskWithURL:(NSURL *)url {
    LCDesktopCaptureURL(url);
    return [self lcd_downloadTaskWithURL:url];
}
- (NSURLSessionDownloadTask *)lcd_downloadTaskWithRequest:(NSURLRequest *)request {
    LCDesktopCaptureURL(request.URL);
    return [self lcd_downloadTaskWithRequest:request];
}
- (NSURLSessionDownloadTask *)lcd_downloadTaskWithURL:(NSURL *)url
    completionHandler:(void (^)(NSURL *, NSURLResponse *, NSError *))handler {
    LCDesktopCaptureURL(url);
    return [self lcd_downloadTaskWithURL:url completionHandler:handler];
}
- (NSURLSessionDownloadTask *)lcd_downloadTaskWithRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURL *, NSURLResponse *, NSError *))handler {
    LCDesktopCaptureURL(request.URL);
    return [self lcd_downloadTaskWithRequest:request completionHandler:handler];
}

@end

#pragma mark - Local IPA file capture

// Observe (never intercept) .ipa file access in the host process: a
// local install has to copy or read the file somehow. Paths inside
// LiveContainer's own working areas are ignored -- a downloaded IPA
// staged in tmp/Caches would otherwise be recorded as a "local file"
// and shadow the real download URL captured above. What remains is
// user-visible locations: Documents/Inbox, Documents, file-provider
// and security-scoped external paths. Extraction itself likely runs
// through C zip code (fopen), which these hooks cannot see; the copy
// into the sandbox and the Inbox/Documents scan are the safety net.
static BOOL LCDesktopShouldCaptureIPAFilePath(NSString *path) {
    if (LCDesktopSuppressFileCapture || path.length == 0) return NO;
    if (![path.pathExtension.lowercaseString isEqualToString:@"ipa"]) {
        return NO;
    }
    NSString *standard = path.stringByStandardizingPath;
    NSMutableArray<NSString *> *ignored = [NSMutableArray array];
    NSString *tmp = NSTemporaryDirectory().stringByStandardizingPath;
    if (tmp.length > 0) [ignored addObject:tmp];
    NSString *home = NSHomeDirectory();
    [ignored addObject:[home stringByAppendingPathComponent:@"Library/Caches"]];
    NSString *docs = LCDesktopDocumentsPath();
    if (docs.length > 0) {
        [ignored addObject:[docs stringByAppendingPathComponent:@"Applications"]];
        [ignored addObject:[docs stringByAppendingPathComponent:@"Data"]];
    }
    NSString *sharedRoot = LCDesktopSharedRootPath();
    if (sharedRoot.length > 0) {
        [ignored addObject:
            [sharedRoot stringByAppendingPathComponent:@"Applications"]];
        [ignored addObject:[sharedRoot stringByAppendingPathComponent:@"Data"]];
    }
    if (NSBundle.mainBundle.bundlePath.length > 0) {
        [ignored addObject:NSBundle.mainBundle.bundlePath];
    }
    [ignored addObject:@"/System"];
    [ignored addObject:@"/usr"];
    for (NSString *prefix in ignored) {
        NSString *standardPrefix = prefix.stringByStandardizingPath;
        if ([standard isEqualToString:standardPrefix] ||
            [standard hasPrefix:[standardPrefix stringByAppendingString:@"/"]]) {
            return NO;
        }
    }
    return YES;
}

static void LCDesktopCaptureIPAFilePath(NSString *path) {
    if (!LCDesktopShouldCaptureIPAFilePath(path)) return;
    [LCDesktopLedger.sharedLedger recordPendingFilePath:path];
}

static void LCDesktopCaptureIPAFileURL(NSURL *url) {
    if (url.isFileURL) LCDesktopCaptureIPAFilePath(url.path);
}

@interface NSFileManager (LCDesktopCapture)
- (BOOL)lcd_copyItemAtPath:(NSString *)src toPath:(NSString *)dst
                     error:(NSError **)error;
- (BOOL)lcd_moveItemAtPath:(NSString *)src toPath:(NSString *)dst
                     error:(NSError **)error;
- (BOOL)lcd_linkItemAtPath:(NSString *)src toPath:(NSString *)dst
                     error:(NSError **)error;
- (BOOL)lcd_copyItemAtURL:(NSURL *)src toURL:(NSURL *)dst
                    error:(NSError **)error;
- (BOOL)lcd_moveItemAtURL:(NSURL *)src toURL:(NSURL *)dst
                    error:(NSError **)error;
- (BOOL)lcd_linkItemAtURL:(NSURL *)src toURL:(NSURL *)dst
                    error:(NSError **)error;
@end

@implementation NSFileManager (LCDesktopCapture)
- (BOOL)lcd_copyItemAtPath:(NSString *)src toPath:(NSString *)dst
                     error:(NSError **)error {
    LCDesktopCaptureIPAFilePath(src);
    return [self lcd_copyItemAtPath:src toPath:dst error:error];
}
- (BOOL)lcd_moveItemAtPath:(NSString *)src toPath:(NSString *)dst
                     error:(NSError **)error {
    LCDesktopCaptureIPAFilePath(src);
    return [self lcd_moveItemAtPath:src toPath:dst error:error];
}
- (BOOL)lcd_linkItemAtPath:(NSString *)src toPath:(NSString *)dst
                     error:(NSError **)error {
    LCDesktopCaptureIPAFilePath(src);
    return [self lcd_linkItemAtPath:src toPath:dst error:error];
}
- (BOOL)lcd_copyItemAtURL:(NSURL *)src toURL:(NSURL *)dst
                    error:(NSError **)error {
    LCDesktopCaptureIPAFileURL(src);
    return [self lcd_copyItemAtURL:src toURL:dst error:error];
}
- (BOOL)lcd_moveItemAtURL:(NSURL *)src toURL:(NSURL *)dst
                    error:(NSError **)error {
    LCDesktopCaptureIPAFileURL(src);
    return [self lcd_moveItemAtURL:src toURL:dst error:error];
}
- (BOOL)lcd_linkItemAtURL:(NSURL *)src toURL:(NSURL *)dst
                    error:(NSError **)error {
    LCDesktopCaptureIPAFileURL(src);
    return [self lcd_linkItemAtURL:src toURL:dst error:error];
}
@end

@interface NSData (LCDesktopCapture)
+ (instancetype)lcd_dataWithContentsOfFile:(NSString *)path;
+ (instancetype)lcd_dataWithContentsOfURL:(NSURL *)url;
+ (instancetype)lcd_dataWithContentsOfFile:(NSString *)path
    options:(NSDataReadingOptions)options error:(NSError **)error;
+ (instancetype)lcd_dataWithContentsOfURL:(NSURL *)url
    options:(NSDataReadingOptions)options error:(NSError **)error;
- (instancetype)lcd_initWithContentsOfFile:(NSString *)path;
- (instancetype)lcd_initWithContentsOfURL:(NSURL *)url;
- (instancetype)lcd_initWithContentsOfFile:(NSString *)path
    options:(NSDataReadingOptions)options error:(NSError **)error;
- (instancetype)lcd_initWithContentsOfURL:(NSURL *)url
    options:(NSDataReadingOptions)options error:(NSError **)error;
@end

@implementation NSData (LCDesktopCapture)
+ (instancetype)lcd_dataWithContentsOfFile:(NSString *)path {
    LCDesktopCaptureIPAFilePath(path);
    return [self lcd_dataWithContentsOfFile:path];
}
+ (instancetype)lcd_dataWithContentsOfURL:(NSURL *)url {
    LCDesktopCaptureIPAFileURL(url);
    return [self lcd_dataWithContentsOfURL:url];
}
+ (instancetype)lcd_dataWithContentsOfFile:(NSString *)path
    options:(NSDataReadingOptions)options error:(NSError **)error {
    LCDesktopCaptureIPAFilePath(path);
    return [self lcd_dataWithContentsOfFile:path options:options error:error];
}
+ (instancetype)lcd_dataWithContentsOfURL:(NSURL *)url
    options:(NSDataReadingOptions)options error:(NSError **)error {
    LCDesktopCaptureIPAFileURL(url);
    return [self lcd_dataWithContentsOfURL:url options:options error:error];
}
- (instancetype)lcd_initWithContentsOfFile:(NSString *)path {
    LCDesktopCaptureIPAFilePath(path);
    return [self lcd_initWithContentsOfFile:path];
}
- (instancetype)lcd_initWithContentsOfURL:(NSURL *)url {
    LCDesktopCaptureIPAFileURL(url);
    return [self lcd_initWithContentsOfURL:url];
}
- (instancetype)lcd_initWithContentsOfFile:(NSString *)path
    options:(NSDataReadingOptions)options error:(NSError **)error {
    LCDesktopCaptureIPAFilePath(path);
    return [self lcd_initWithContentsOfFile:path options:options error:error];
}
- (instancetype)lcd_initWithContentsOfURL:(NSURL *)url
    options:(NSDataReadingOptions)options error:(NSError **)error {
    LCDesktopCaptureIPAFileURL(url);
    return [self lcd_initWithContentsOfURL:url options:options error:error];
}
@end

@interface NSFileHandle (LCDesktopCapture)
+ (instancetype)lcd_fileHandleForReadingAtPath:(NSString *)path;
+ (instancetype)lcd_fileHandleForReadingFromURL:(NSURL *)url
                                         error:(NSError **)error;
@end

@implementation NSFileHandle (LCDesktopCapture)
+ (instancetype)lcd_fileHandleForReadingAtPath:(NSString *)path {
    LCDesktopCaptureIPAFilePath(path);
    return [self lcd_fileHandleForReadingAtPath:path];
}
+ (instancetype)lcd_fileHandleForReadingFromURL:(NSURL *)url
                                         error:(NSError **)error {
    LCDesktopCaptureIPAFileURL(url);
    return [self lcd_fileHandleForReadingFromURL:url error:error];
}
@end

// YES only if cls (or its metaclass, for class methods) defines sel
// itself. class_getInstanceMethod also finds inherited methods, and
// exchanging an inherited Method would rewrite the superclass --
// polluting every sibling subclass, whose instances then run our hook
// and call the lcd_ selector they do not implement (the exact crash
// the old motionEnded shake hook caused via UIResponder). Capture is
// best-effort: if a future OS moves a method up the hierarchy, skip
// the hook and lose capture rather than risk a crash.
static BOOL LCDesktopClassOwnsMethod(Class cls, BOOL isClassMethod, SEL sel) {
    Class target = isClassMethod ? object_getClass(cls) : cls;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(target, &count);
    BOOL owns = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == sel) { owns = YES; break; }
    }
    free(methods);
    return owns;
}

static void LCDesktopSwizzleMethod(Class cls, BOOL isClassMethod,
                                   NSString *name) {
    SEL original = NSSelectorFromString(name);
    SEL swizzled = NSSelectorFromString([@"lcd_" stringByAppendingString:name]);
    if (!LCDesktopClassOwnsMethod(cls, isClassMethod, original) ||
        !LCDesktopClassOwnsMethod(cls, isClassMethod, swizzled)) {
        return;
    }
    Method originalMethod = isClassMethod
        ? class_getClassMethod(cls, original)
        : class_getInstanceMethod(cls, original);
    Method swizzledMethod = isClassMethod
        ? class_getClassMethod(cls, swizzled)
        : class_getInstanceMethod(cls, swizzled);
    if (originalMethod && swizzledMethod) {
        method_exchangeImplementations(originalMethod, swizzledMethod);
    }
}

static void LCDesktopInstallLocalFileCaptureHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (NSString *name in @[@"copyItemAtPath:toPath:error:",
                                 @"moveItemAtPath:toPath:error:",
                                 @"linkItemAtPath:toPath:error:",
                                 @"copyItemAtURL:toURL:error:",
                                 @"moveItemAtURL:toURL:error:",
                                 @"linkItemAtURL:toURL:error:"]) {
            LCDesktopSwizzleMethod(NSFileManager.class, NO, name);
        }
        for (NSString *name in @[@"dataWithContentsOfFile:",
                                 @"dataWithContentsOfURL:",
                                 @"dataWithContentsOfFile:options:error:",
                                 @"dataWithContentsOfURL:options:error:"]) {
            LCDesktopSwizzleMethod(NSData.class, YES, name);
        }
        for (NSString *name in @[@"initWithContentsOfFile:",
                                 @"initWithContentsOfURL:",
                                 @"initWithContentsOfFile:options:error:",
                                 @"initWithContentsOfURL:options:error:"]) {
            LCDesktopSwizzleMethod(NSData.class, NO, name);
        }
        LCDesktopSwizzleMethod(NSFileHandle.class, YES,
                               @"fileHandleForReadingAtPath:");
        LCDesktopSwizzleMethod(NSFileHandle.class, YES,
                               @"fileHandleForReadingFromURL:error:");
    });
}

// Exchange each pair exactly once; missing methods are skipped so a
// future OS/LC change degrades to "no capture" instead of a crash.
static void LCDesktopInstallCaptureHooks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *names = @[
            @"dataTaskWithURL:", @"dataTaskWithRequest:",
            @"dataTaskWithURL:completionHandler:",
            @"dataTaskWithRequest:completionHandler:",
            @"downloadTaskWithURL:", @"downloadTaskWithRequest:",
            @"downloadTaskWithURL:completionHandler:",
            @"downloadTaskWithRequest:completionHandler:",
        ];
        for (NSString *name in names) {
            LCDesktopSwizzleMethod(NSURLSession.class, NO, name);
        }
        LCDesktopInstallLocalFileCaptureHooks();
    });
}

#pragma mark - Shortcut building / signing

// Per-app shortcut: URL action holding the launch URL, then Open URLs.
// Same action shapes as a hand-built shortcut (verified against exported
// samples). The shortcut file can only carry a glyph+color icon; the real
// app icon is saved to Photos separately for the add-to-home-screen step.
static NSDictionary *LCDesktopBuildShortcut(LCDesktopApp *app) {
    NSString *urlUUID = NSUUID.UUID.UUIDString;
    return @{
        @"WFQuickActionSurfaces": @[],
        @"WFWorkflowActions": @[
            @{@"WFWorkflowActionIdentifier": @"is.workflow.actions.url",
              @"WFWorkflowActionParameters": @{
                  @"UUID": urlUUID,
                  @"WFURLActionURL": @{
                      @"Value": @{@"attachmentsByRange": @{},
                                  @"string": [app launchURLString]},
                      @"WFSerializationType": @"WFTextTokenString"}}},
            @{@"WFWorkflowActionIdentifier": @"is.workflow.actions.openurl",
              @"WFWorkflowActionParameters": @{
                  @"UUID": NSUUID.UUID.UUIDString,
                  @"WFInput": @{
                      @"Value": @{@"OutputName": @"URL",
                                  @"OutputUUID": urlUUID,
                                  @"Type": @"ActionOutput"},
                      @"WFSerializationType": @"WFTextTokenAttachment"}}},
        ],
        @"WFWorkflowClientVersion": @"3612.0.1.1",
        @"WFWorkflowHasOutputFallback": @NO,
        @"WFWorkflowHasShortcutInputVariables": @NO,
        @"WFWorkflowIcon": @{@"WFWorkflowIconGlyphNumber": @59867,
                             @"WFWorkflowIconStartColor": @2071128575},
        @"WFWorkflowImportQuestions": @[],
        @"WFWorkflowInputContentItemClasses": @[],
        @"WFWorkflowMinimumClientVersion": @900,
        @"WFWorkflowMinimumClientVersionString": @"900",
        @"WFWorkflowName": app.name ?: @"App",
        @"WFWorkflowOutputContentItemClasses": @[],
        @"WFWorkflowTypes": @[],
    };
}

// iOS 15+ only imports signed .shortcut files. Sign via Shortcuty
// (POST multipart, JSON response with base64 AEA1 payload). The unsigned
// plist (app name + launch URL) is uploaded to that third-party server.
static void LCDesktopSignShortcut(NSData *unsignedData, NSString *fileName,
                                  void (^done)(NSData * _Nullable signedData,
                                               NSError * _Nullable error)) {
    NSString *boundary = [NSString stringWithFormat:@"----LCDesktop%@",
                          NSUUID.UUID.UUIDString];
    NSMutableData *body = [NSMutableData data];
    [body appendData:[[NSString stringWithFormat:
        @"--%@\r\nContent-Disposition: form-data; name=\"file\"; "
        @"filename=\"%@\"\r\nContent-Type: application/octet-stream\r\n\r\n",
        boundary, fileName] dataUsingEncoding:NSUTF8StringEncoding]];
    [body appendData:unsignedData];
    [body appendData:[[NSString stringWithFormat:@"\r\n--%@--\r\n", boundary]
        dataUsingEncoding:NSUTF8StringEncoding]];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://sign.shortcuty.app/api/v1/sign?response=json"]];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 60;
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [request setValue:[NSString stringWithFormat:
        @"multipart/form-data; boundary=%@", boundary]
        forHTTPHeaderField:@"Content-Type"];
    request.HTTPBody = body;
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response,
                            NSError *error) {
        NSData *signedData = nil;
        NSError *failure = error;
        if (!failure && data) {
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data
                options:0 error:&failure];
            NSString *b64 = json[@"file"][@"content_base64"];
            if ([json[@"success"] boolValue] && b64.length > 0) {
                signedData = [[NSData alloc]
                    initWithBase64EncodedString:b64 options:0];
            }
            if (signedData.length < 4 ||
                memcmp(signedData.bytes, "AEA1", 4) != 0) {
                signedData = nil;
                failure = [NSError errorWithDomain:@"LCDesktop" code:1
                    userInfo:@{NSLocalizedDescriptionKey:
                        @"签名服务返回异常"}];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            done(signedData, failure);
        });
    }] resume];
}

#pragma mark - Ledger detail

// One app's ledger record: identity, install link + provenance, and the
// actions （生成快捷指令 / 复制 / 补录 / 关联捕获记录）. Works for
// uninstalled records too (app == nil), minus shortcut generation.
@interface LCDesktopDetailViewController : UITableViewController
@property (nonatomic, strong) NSMutableDictionary *record;
@property (nonatomic, strong, nullable) LCDesktopApp *app;
@property (nonatomic, copy, nullable) void (^onGenerateShortcut)(LCDesktopApp *app);
- (instancetype)initWithRecord:(NSMutableDictionary *)record
                           app:(LCDesktopApp *)app;
@end

@implementation LCDesktopDetailViewController

- (instancetype)initWithRecord:(NSMutableDictionary *)record
                           app:(LCDesktopApp *)app {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) {
        _record = record;
        _app = app;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // Captured install records fill themselves in on open; the user
    // only re-picks manually if the auto-filled one is wrong.
    [LCDesktopLedger.sharedLedger autoFillPendingForRecord:self.record];
    self.title = self.record[@"name"] ?: @"App";
    self.navigationItem.largeTitleDisplayMode =
        UINavigationItemLargeTitleDisplayModeNever;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 48;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
}

// Row model rebuilt on demand so edits show immediately.
- (NSArray<NSArray<NSDictionary *> *> *)sections {
    NSMutableDictionary *record = self.record;
    NSString *installURL = record[@"installURL"] ?: @"";
    NSString *installFilePath = record[@"installFilePath"] ?: @"";
    NSString *sourceURL = record[@"sourceURL"] ?: @"";
    NSMutableArray *info = [NSMutableArray array];
    NSString *version = record[@"version"] ?: @"";
    if ([record[@"buildVersion"] length] > 0) {
        version = [NSString stringWithFormat:@"%@ (%@)",
                   version, record[@"buildVersion"]];
    }
    BOOL installed = [record[@"installed"] boolValue];
    NSString *state = installed
        ? ([record[@"isShared"] boolValue]
               ? @"已安装 · 共享" : @"已安装 · 私有")
        : @"已卸载（记录保留）";
    [info addObject:@{@"title": @"版本",
                      @"value": version.length > 0
                          ? [NSString stringWithFormat:@"%@ · %@", version, state]
                          : state}];
    // Bundle ID row doubles as the copy menu (Bundle ID / launch URL),
    // so neither needs its own action row.
    [info addObject:@{@"title": @"Bundle ID",
                      @"value": record[@"bundleIdentifier"] ?: @"",
                      @"action": @"bundleMenu"}];
    if ([record[@"firstSeen"] length] > 0 ||
        [record[@"lastSeen"] length] > 0) {
        NSString *first = [self compactDate:record[@"firstSeen"]];
        NSString *last = [self compactDate:record[@"lastSeen"]];
        NSString *value = [first isEqualToString:last] || last.length == 0
            ? first
            : [NSString stringWithFormat:@"%@ → %@", first, last];
        [info addObject:@{@"title": @"记录时间", @"value": value}];
    }

    // Actions live on the info rows themselves (tap a row for its
    // menu); provenance is a subtitle, not its own row. The only
    // standalone action left is shortcut generation.
    NSMutableArray *link = [NSMutableArray array];
    NSString *linkSubtitle = installURL.length > 0
        ? [NSString stringWithFormat:@"%@\n%@ · 点按操作",
              installURL, LCDesktopOriginLabel(record[@"origin"])]
        : @"未记录 · 点按补录";
    [link addObject:@{@"title": @"安装链接", @"value": linkSubtitle,
                      @"multiline": @YES, @"action": @"installMenu"}];
    NSString *fileSubtitle = installFilePath.length > 0
        ? [NSString stringWithFormat:@"%@\n%@ · 点按操作",
              installFilePath,
              LCDesktopFileOriginLabel(record[@"installFileOrigin"])]
        : @"未记录 · 点按补录";
    [link addObject:@{@"title": @"安装文件", @"value": fileSubtitle,
                      @"multiline": @YES, @"action": @"fileMenu"}];
    if (sourceURL.length > 0) {
        [link addObject:@{@"title": @"源地址",
                          @"value": [sourceURL stringByAppendingString:
                              @"\n点按复制"],
                          @"multiline": @YES, @"action": @"copySource"}];
    }

    NSMutableArray *sections = [NSMutableArray arrayWithObjects:info, link, nil];
    if (self.app) {
        [sections addObject:@[@{@"title": @"生成快捷指令",
                                @"action": @"shortcut",
                                @"icon": @"bolt.fill"}]];
    }
    return sections;
}

- (NSString *)shortDate:(NSString *)isoString {
    NSDate *date = LCDesktopDateFromISOString(isoString);
    if (!date) return isoString ?: @"";
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.dateFormat = @"yyyy-MM-dd HH:mm";
    });
    return [formatter stringFromDate:date];
}

- (NSString *)compactDate:(NSString *)isoString {
    NSDate *date = LCDesktopDateFromISOString(isoString);
    if (!date) return isoString ?: @"";
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.dateFormat = @"MM-dd HH:mm";
    });
    return [formatter stringFromDate:date];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return (NSInteger)[self sections].count;
}

- (NSString *)tableView:(UITableView *)tableView
    titleForHeaderInSection:(NSInteger)section {
    return @[@"应用信息", @"安装来源", @""][(NSUInteger)section];
}

- (NSInteger)tableView:(UITableView *)tableView
    numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)[self sections][(NSUInteger)section].count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    NSDictionary *row = [self sections][(NSUInteger)indexPath.section]
                                      [(NSUInteger)indexPath.row];
    BOOL isAction = row[@"action"] != nil;
    BOOL isButton = row[@"icon"] != nil;
    BOOL multiline = [row[@"multiline"] boolValue];
    NSString *identifier = multiline ? @"detailMultiline"
        : (isButton ? @"detailAction" : @"detailValue");
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc]
            initWithStyle:multiline ? UITableViewCellStyleSubtitle
                                    : UITableViewCellStyleValue1
            reuseIdentifier:identifier];
    }
    cell.textLabel.text = row[@"title"];
    cell.textLabel.font = [UIFont systemFontOfSize:16];
    if (isButton) {
        cell.detailTextLabel.text = nil;
        cell.imageView.image = [UIImage systemImageNamed:row[@"icon"]];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else if (multiline) {
        cell.detailTextLabel.text = row[@"value"];
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.imageView.image = nil;
        cell.accessoryType = isAction
            ? UITableViewCellAccessoryDisclosureIndicator
            : UITableViewCellAccessoryNone;
        cell.selectionStyle = isAction
            ? UITableViewCellSelectionStyleDefault
            : UITableViewCellSelectionStyleNone;
    } else {
        cell.detailTextLabel.text = row[@"value"];
        cell.detailTextLabel.numberOfLines = 1;
        cell.imageView.image = nil;
        cell.accessoryType = isAction
            ? UITableViewCellAccessoryDisclosureIndicator
            : UITableViewCellAccessoryNone;
        cell.selectionStyle = isAction
            ? UITableViewCellSelectionStyleDefault
            : UITableViewCellSelectionStyleNone;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView
    didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *row = [self sections][(NSUInteger)indexPath.section]
                                      [(NSUInteger)indexPath.row];
    NSString *action = row[@"action"];
    if (!action) return;
    CGRect sourceRect = [tableView rectForRowAtIndexPath:indexPath];
    if ([action isEqualToString:@"shortcut"]) {
        if (self.app && self.onGenerateShortcut) {
            self.onGenerateShortcut(self.app);
        }
    } else if ([action isEqualToString:@"installMenu"]) {
        [self showInstallMenuFromRect:sourceRect];
    } else if ([action isEqualToString:@"fileMenu"]) {
        [self showFileMenuFromRect:sourceRect];
    } else if ([action isEqualToString:@"bundleMenu"]) {
        [self showBundleMenuFromRect:sourceRect];
    } else if ([action isEqualToString:@"copySource"]) {
        [self copyText:self.record[@"sourceURL"] label:@"源地址"];
    }
}

// Tap-a-row menus: every install-link / install-file / identity action
// lives on its own row, so the detail page needs no action section.
- (UIAlertController *)menuSheetWithTitle:(NSString *)title
                                 fromRect:(CGRect)sourceRect {
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:title message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    sheet.popoverPresentationController.sourceView = self.tableView;
    sheet.popoverPresentationController.sourceRect = sourceRect;
    return sheet;
}

- (void)showInstallMenuFromRect:(CGRect)sourceRect {
    NSString *installURL = self.record[@"installURL"] ?: @"";
    UIAlertController *sheet = [self menuSheetWithTitle:@"安装链接"
                                               fromRect:sourceRect];
    __weak typeof(self) weakSelf = self;
    if (installURL.length > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"复制链接"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
                [weakSelf copyText:weakSelf.record[@"installURL"]
                             label:@"安装链接"];
            }]];
        NSString *scheme =
            [NSURL URLWithString:installURL].scheme.lowercaseString;
        if ([scheme isEqualToString:@"http"] ||
            [scheme isEqualToString:@"https"] ||
            [scheme isEqualToString:@"itms-services"]) {
            [sheet addAction:[UIAlertAction
                actionWithTitle:@"打开链接重新安装"
                style:UIAlertActionStyleDefault
                handler:^(UIAlertAction *act) {
                    NSURL *url = [NSURL URLWithString:
                        weakSelf.record[@"installURL"] ?: @""];
                    if (url) {
                        [UIApplication.sharedApplication openURL:url
                            options:@{} completionHandler:nil];
                    }
                }]];
        }
    }
    [sheet addAction:[UIAlertAction
        actionWithTitle:installURL.length > 0 ? @"编辑链接" : @"补录链接"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
            [weakSelf editInstallURL];
        }]];
    if (LCDesktopLedger.sharedLedger.pending.count > 0) {
        [sheet addAction:[UIAlertAction
            actionWithTitle:installURL.length > 0
                ? @"从捕获记录改选" : @"从捕获记录选择"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
                [weakSelf pickPendingEntry];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showFileMenuFromRect:(CGRect)sourceRect {
    NSString *filePath = self.record[@"installFilePath"] ?: @"";
    UIAlertController *sheet = [self menuSheetWithTitle:@"安装文件"
                                               fromRect:sourceRect];
    __weak typeof(self) weakSelf = self;
    if (filePath.length > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"复制路径"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
                [weakSelf copyText:weakSelf.record[@"installFilePath"]
                             label:@"安装文件路径"];
            }]];
    }
    [sheet addAction:[UIAlertAction
        actionWithTitle:filePath.length > 0 ? @"编辑路径" : @"补录路径"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
            [weakSelf editInstallFilePath];
        }]];
    if (LCDesktopLedger.sharedLedger.pending.count > 0) {
        [sheet addAction:[UIAlertAction
            actionWithTitle:filePath.length > 0
                ? @"从捕获记录改选" : @"从捕获记录选择"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
                [weakSelf pickPendingEntry];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showBundleMenuFromRect:(CGRect)sourceRect {
    UIAlertController *sheet = [self menuSheetWithTitle:@"Bundle ID"
                                               fromRect:sourceRect];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:@"复制 Bundle ID"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
            [weakSelf copyText:weakSelf.record[@"bundleIdentifier"]
                         label:@"Bundle ID"];
        }]];
    if ([self.record[@"launchURL"] length] > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"复制启动 URL"
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
                [weakSelf copyText:weakSelf.record[@"launchURL"]
                             label:@"启动 URL"];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)copyText:(NSString *)text label:(NSString *)label {
    if (text.length == 0) return;
    UIPasteboard.generalPasteboard.string = text;
    UIAlertController *toast = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"已复制%@", label]
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:toast animated:YES completion:^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                      (int64_t)(0.8 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                [toast dismissViewControllerAnimated:YES completion:nil];
            });
    }];
}

- (void)editInstallURL {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"安装链接"
        message:@"粘贴这个 App 的 IPA 下载链接或 itms-services 链接，"
                @"清空保存则删除记录。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = self.record[@"installURL"];
        field.placeholder = @"https://…/app.ipa";
        field.keyboardType = UIKeyboardTypeURL;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"保存"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
            typeof(self) self = weakSelf;
            if (!self) return;
            [LCDesktopLedger.sharedLedger
                applyManualInstallURL:alert.textFields.firstObject.text
                forRecord:self.record];
            [self.tableView reloadData];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)editInstallFilePath {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"安装文件路径"
        message:@"粘贴这个 App 当初安装用的 IPA 文件路径，"
                @"清空保存则删除记录。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = self.record[@"installFilePath"];
        field.placeholder = @"/var/mobile/…/app.ipa";
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"保存"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
            typeof(self) self = weakSelf;
            if (!self) return;
            [LCDesktopLedger.sharedLedger
                applyManualInstallFilePath:alert.textFields.firstObject.text
                forRecord:self.record];
            [self.tableView reloadData];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)pickPendingEntry {
    NSArray<NSMutableDictionary *> *pending =
        LCDesktopLedger.sharedLedger.pending;
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"捕获到的安装记录"
        message:@"自动填的不对时，在这里改选一条关联到这个 App"
                @"（安装时在 LiveContainer 里观察到的下载链接或 IPA 文件）。"
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    // Newest first.
    for (NSDictionary *entry in pending.reverseObjectEnumerator) {
        NSString *value = [entry[@"path"] length] > 0
            ? entry[@"path"] : (entry[@"url"] ?: @"");
        NSString *title = [NSString stringWithFormat:@"%@  %@",
            [self shortDate:entry[@"time"]], value];
        [sheet addAction:[UIAlertAction actionWithTitle:title
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
                typeof(self) self = weakSelf;
                if (!self) return;
                [LCDesktopLedger.sharedLedger
                    associatePendingEntry:entry forRecord:self.record];
                [self.tableView reloadData];
            }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView = self.view;
    sheet.popoverPresentationController.sourceRect = self.view.bounds;
    [self presentViewController:sheet animated:YES completion:nil];
}

@end

#pragma mark - UI

@interface LCDesktopListViewController : UITableViewController
@property (nonatomic, strong) NSArray<LCDesktopApp *> *apps;
@property (nonatomic, strong) UISwitch *floatingButtonSwitch;
@property (nonatomic, strong) UIDocumentInteractionController *docController;
@property (nonatomic) BOOL generatingShortcut;
@end

@interface LCDesktopListViewController ()
- (void)generateShortcutForApp:(LCDesktopApp *)app;
- (void)showAlert:(NSString *)message;
@end

@implementation LCDesktopListViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"";
    self.apps = LCDesktopScanApps();
    // Ledger: upsert what is installed now, then backfill install links
    // from the user's sources in the background (manual/captured links
    // are never overwritten). Reload when backfill changed anything.
    LCDesktopLedger *ledger = LCDesktopLedger.sharedLedger;
    [ledger syncWithApps:self.apps];
    __weak typeof(self) weakSelf = self;
    [ledger refreshSourceMatchesWithCompletion:^(BOOL changed) {
        if (changed) [weakSelf.tableView reloadData];
    }];
    self.navigationController.navigationBar.prefersLargeTitles = NO;
    self.navigationItem.largeTitleDisplayMode =
        UINavigationItemLargeTitleDisplayModeNever;
    self.tableView.rowHeight = 56;
    self.tableView.separatorInset = UIEdgeInsetsMake(0, 68, 0, 0);

    UILabel *hint = [UILabel new];
    hint.text = @"点 App 查看安装链接和安装文件；"
                @"左滑或长按可直接生成快捷指令，加到桌面后打开。";
    hint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    hint.textColor = UIColor.secondaryLabelColor;
    hint.numberOfLines = 0;
    CGFloat width = self.tableView.bounds.size.width;
    if (width <= 0) width = UIScreen.mainScreen.bounds.size.width;
    CGSize fit = [hint sizeThatFits:CGSizeMake(width - 64, CGFLOAT_MAX)];
    hint.frame = CGRectMake(32, 12, width - 64, fit.height);
    UIView *header = [[UIView alloc]
        initWithFrame:CGRectMake(0, 0, width, fit.height + 68)];
    [header addSubview:hint];

    // Instant floating-button switch: takes effect immediately, no
    // LiveContainer restart. Turning it off hides the button behind
    // this list right away; shake the phone to bring it back (or flip
    // this switch back on before closing the list).
    UILabel *switchLabel = [UILabel new];
    switchLabel.text = @"悬浮按钮";
    switchLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    switchLabel.frame = CGRectMake(32, fit.height + 20, 160, 28);
    [header addSubview:switchLabel];
    self.floatingButtonSwitch = [UISwitch new];
    self.floatingButtonSwitch.on = LCDesktopFloatingButtonEnabled();
    [self.floatingButtonSwitch addTarget:self
        action:@selector(floatingButtonSwitchChanged:)
        forControlEvents:UIControlEventValueChanged];
    CGSize switchSize = self.floatingButtonSwitch.bounds.size;
    self.floatingButtonSwitch.frame = CGRectMake(
        width - 32 - switchSize.width, fit.height + 20,
        switchSize.width, switchSize.height);
    self.floatingButtonSwitch.autoresizingMask =
        UIViewAutoresizingFlexibleLeftMargin;
    [header addSubview:self.floatingButtonSwitch];
    self.tableView.tableHeaderView = header;

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose
        target:self action:@selector(closeTapped)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithImage:[UIImage systemImageNamed:@"square.and.arrow.up"]
        style:UIBarButtonItemStylePlain
        target:self action:@selector(exportLedgerTapped)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData]; // reflect detail-page edits
    self.floatingButtonSwitch.on = LCDesktopFloatingButtonEnabled();
}

- (void)floatingButtonSwitchChanged:(UISwitch *)sender {
    LCDesktopSetFloatingButtonEnabled(sender.on, YES);
}

// Share the ledger JSON (backup / move to a new phone). Import is not
// wired up in v1; the format is versioned for it.
- (void)exportLedgerTapped {
    NSURL *fileURL = [LCDesktopLedger.sharedLedger exportFileURL];
    if (!fileURL) {
        [self showAlert:@"导出失败"];
        return;
    }
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[fileURL] applicationActivities:nil];
    share.popoverPresentationController.barButtonItem =
        self.navigationItem.rightBarButtonItem;
    [self presentViewController:share animated:YES completion:nil];
}

// Push the ledger detail page for an installed app or a kept record.
- (void)openDetailForApp:(LCDesktopApp *)app
                  record:(NSMutableDictionary *)record {
    if (!record) return;
    LCDesktopDetailViewController *detail =
        [[LCDesktopDetailViewController alloc] initWithRecord:record app:app];
    __weak typeof(self) weakSelf = self;
    detail.onGenerateShortcut = ^(LCDesktopApp *target) {
        [weakSelf generateShortcutForApp:target];
    };
    [self.navigationController pushViewController:detail animated:YES];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark Per-app shortcut

- (NSString *)safeFileName:(NSString *)name {
    NSCharacterSet *bad = [NSCharacterSet
        characterSetWithCharactersInString:@"/\\:*?\"<>|"];
    NSString *clean = [[name componentsSeparatedByCharactersInSet:bad]
        componentsJoinedByString:@"-"];
    return clean.length > 0 ? clean : @"App";
}

- (void)generateShortcutForApp:(LCDesktopApp *)app {
    if (self.generatingShortcut) return;
    NSDictionary *shortcut = LCDesktopBuildShortcut(app);
    NSError *error = nil;
    NSData *unsignedData = [NSPropertyListSerialization
        dataWithPropertyList:shortcut
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
    if (!unsignedData) {
        [self showAlert:[NSString stringWithFormat:@"生成失败：%@", error]];
        return;
    }
    NSString *fileName = [[self safeFileName:app.name]
        stringByAppendingPathExtension:@"shortcut"];
    NSString *unsignedPath = [NSTemporaryDirectory()
        stringByAppendingPathComponent:
            [[self safeFileName:app.name]
                stringByAppendingString:@".unsigned.shortcut"]];
    [unsignedData writeToFile:unsignedPath atomically:YES];

    self.generatingShortcut = YES;
    UIAlertController *progress = [UIAlertController
        alertControllerWithTitle:@"生成快捷指令"
        message:[NSString stringWithFormat:@"正在为「%@」签名…", app.name]
        preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:progress animated:YES completion:nil];

    __weak typeof(self) weakSelf = self;
    LCDesktopSignShortcut(unsignedData, fileName,
        ^(NSData *signedData, NSError *signError) {
        typeof(self) self = weakSelf;
        if (!self) return;
        self.generatingShortcut = NO;
        [progress dismissViewControllerAnimated:YES completion:^{
            if (signedData) {
                NSString *signedPath = [NSTemporaryDirectory()
                    stringByAppendingPathComponent:fileName];
                [signedData writeToFile:signedPath atomically:YES];
                [self saveIconToPhotos:app];
                [self presentShortcutFile:signedPath app:app];
            } else {
                [self showSignFailure:app unsignedPath:unsignedPath
                                error:signError];
            }
        }];
    });
}

- (void)showSignFailure:(LCDesktopApp *)app
           unsignedPath:(NSString *)unsignedPath
                  error:(NSError *)error {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"签名失败"
        message:[NSString stringWithFormat:
            @"%@\n检查网络后重试，或先导出未签名文件。",
            error.localizedDescription ?: @"未知错误"]
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"重试"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [weakSelf generateShortcutForApp:app];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"导出未签名文件"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            UIActivityViewController *share = [[UIActivityViewController alloc]
                initWithActivityItems:@[[NSURL fileURLWithPath:unsignedPath]]
                applicationActivities:nil];
            share.popoverPresentationController.sourceView = weakSelf.view;
            [weakSelf presentViewController:share animated:YES completion:nil];
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// LC's Info.plist declares NSPhotoLibraryAddUsageDescription, so saving
// via UIKit is safe (no Photos framework link needed). The icon lands in
// Photos for the manual pick during add-to-home-screen.
- (void)saveIconToPhotos:(LCDesktopApp *)app {
    if (!app.icon) return;
    if (![NSBundle.mainBundle objectForInfoDictionaryKey:
            @"NSPhotoLibraryAddUsageDescription"]) return;
    UIImageWriteToSavedPhotosAlbum(app.icon, nil, nil, nil);
}

- (void)presentShortcutFile:(NSString *)path app:(LCDesktopApp *)app {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"快捷指令已生成"
        message:[NSString stringWithFormat:
            @"点「导入」后在快捷指令 App 里点「添加快捷指令」。\n"
            @"加到桌面：长按该指令 → 分享 → 添加到主屏幕 → "
            @"点图标选相册里的「%@」图标 → 添加。\n"
            @"（图标已存入相册）", app.name]
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"导入"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            typeof(self) self = weakSelf;
            if (!self) return;
            self.docController = [UIDocumentInteractionController
                interactionControllerWithURL:[NSURL fileURLWithPath:path]];
            if (![self.docController
                    presentOpenInMenuFromRect:self.view.bounds
                    inView:self.view animated:YES]) {
                UIActivityViewController *share =
                    [[UIActivityViewController alloc]
                        initWithActivityItems:@[[NSURL fileURLWithPath:path]]
                        applicationActivities:nil];
                share.popoverPresentationController.sourceView = self.view;
                [self presentViewController:share animated:YES completion:nil];
            }
        }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"稍后"
        style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showAlert:(NSString *)message {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"生成快捷指令" message:message
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark UITableView

// 40pt icon with app-icon-style continuous corners.
- (UIImage *)roundedIcon:(UIImage *)icon {
    CGSize size = CGSizeMake(40, 40);
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:size];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGRect rect = CGRectMake(0, 0, size.width, size.height);
        [[UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:10] addClip];
        if (icon) {
            [icon drawInRect:rect];
        } else {
            [UIColor.tertiarySystemFillColor setFill];
            UIRectFill(rect);
        }
    }];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return LCDesktopLedger.sharedLedger.uninstalledRecords.count > 0 ? 2 : 1;
}

- (NSString *)tableView:(UITableView *)tableView
    titleForHeaderInSection:(NSInteger)section {
    if (section == 1) return @"已卸载（记录保留）";
    return LCDesktopLedger.sharedLedger.uninstalledRecords.count > 0
        ? @"已安装" : nil;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 1) {
        return (NSInteger)LCDesktopLedger.sharedLedger.uninstalledRecords.count;
    }
    return (NSInteger)self.apps.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"app"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"app"];
    }
    cell.textLabel.font = [UIFont systemFontOfSize:16];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    if (indexPath.section == 1) {
        NSDictionary *record = LCDesktopLedger.sharedLedger
            .uninstalledRecords[(NSUInteger)indexPath.row];
        cell.textLabel.text = record[@"name"];
        NSMutableArray<NSString *> *detail = [NSMutableArray array];
        if ([record[@"version"] length] > 0) [detail addObject:record[@"version"]];
        [detail addObject:[record[@"installURL"] length] > 0
            ? @"已记录链接"
            : ([record[@"installFilePath"] length] > 0
                   ? @"已记录文件路径" : @"未记录")];
        cell.detailTextLabel.text = [detail componentsJoinedByString:@" · "];
        cell.imageView.image = [self roundedIcon:nil];
        return cell;
    }
    LCDesktopApp *app = self.apps[(NSUInteger)indexPath.row];
    cell.textLabel.text = app.name;
    NSMutableArray<NSString *> *detail = [NSMutableArray array];
    if (app.containerName.length > 0) [detail addObject:app.containerName];
    [detail addObject:app.isShared ? @"共享" : @"私有"];
    if (app.isLocked) [detail addObject:@"已锁定"];
    NSDictionary *record = [LCDesktopLedger.sharedLedger
        recordForBundleName:app.bundleName];
    [detail addObject:[record[@"installURL"] length] > 0
        ? @"已记录链接"
        : ([record[@"installFilePath"] length] > 0
               ? @"已记录文件路径" : @"未记录")];
    cell.detailTextLabel.text = [detail componentsJoinedByString:@" · "];
    cell.imageView.image = [self roundedIcon:app.icon];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 1) {
        NSMutableDictionary *record = LCDesktopLedger.sharedLedger
            .uninstalledRecords[(NSUInteger)indexPath.row];
        [self openDetailForApp:nil record:record];
        return;
    }
    LCDesktopApp *app = self.apps[(NSUInteger)indexPath.row];
    NSMutableDictionary *record = [LCDesktopLedger.sharedLedger
        recordForBundleName:app.bundleName];
    [self openDetailForApp:app record:record];
}

// Trailing swipe and long-press keep the direct shortcut route.
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 1) return nil;
    LCDesktopApp *app = self.apps[(NSUInteger)indexPath.row];
    __weak typeof(self) weakSelf = self;
    UIContextualAction *shortcut = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"快捷指令"
        handler:^(UIContextualAction *act, UIView *view,
                  void (^done)(BOOL)) {
            done(YES);
            [weakSelf generateShortcutForApp:app];
        }];
    shortcut.backgroundColor = UIColor.systemIndigoColor;
    shortcut.image = [UIImage systemImageNamed:@"bolt.fill"];
    UIContextualAction *ledger = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"安装记录"
        handler:^(UIContextualAction *act, UIView *view,
                  void (^done)(BOOL)) {
            done(YES);
            NSMutableDictionary *record = [LCDesktopLedger.sharedLedger
                recordForBundleName:app.bundleName];
            [weakSelf openDetailForApp:app record:record];
        }];
    ledger.backgroundColor = UIColor.systemTealColor;
    ledger.image = [UIImage systemImageNamed:@"list.bullet.rectangle"];
    return [UISwipeActionsConfiguration
        configurationWithActions:@[shortcut, ledger]];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
    point:(CGPoint)point {
    if (indexPath.section == 1) return nil;
    LCDesktopApp *app = self.apps[(NSUInteger)indexPath.row];
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
        previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
            NSMutableArray<UIMenuElement *> *items = [NSMutableArray array];
            [items addObject:[UIAction actionWithTitle:@"安装记录"
                image:[UIImage systemImageNamed:@"list.bullet.rectangle"]
                identifier:nil handler:^(UIAction *act) {
                    NSMutableDictionary *record = [LCDesktopLedger.sharedLedger
                        recordForBundleName:app.bundleName];
                    [weakSelf openDetailForApp:app record:record];
                }]];
            [items addObject:[UIAction actionWithTitle:@"生成快捷指令"
                image:[UIImage systemImageNamed:@"bolt.fill"]
                identifier:nil handler:^(UIAction *act) {
                    [weakSelf generateShortcutForApp:app];
                }]];
            NSDictionary *record = [LCDesktopLedger.sharedLedger
                recordForBundleName:app.bundleName];
            NSString *installURL = record[@"installURL"];
            if (installURL.length > 0) {
                [items addObject:[UIAction actionWithTitle:@"复制安装链接"
                    image:[UIImage systemImageNamed:@"doc.on.doc"]
                    identifier:nil handler:^(UIAction *act) {
                        UIPasteboard.generalPasteboard.string = installURL;
                    }]];
            }
            return [UIMenu menuWithTitle:app.name children:items];
        }];
}

@end

#pragma mark - Floating entry button

static UIWindow *LCDesktopOverlayWindow = nil;

@interface LCDesktopEntry : NSObject
+ (void)install;
@end

static UIViewController *LCDesktopTopViewController(void) {
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:UIWindowScene.class] &&
            scene.activationState == UISceneActivationStateForegroundActive) {
            for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
                if (candidate == LCDesktopOverlayWindow) continue;
                if (candidate.isKeyWindow) { window = candidate; break; }
                if (!window && candidate.rootViewController) window = candidate;
            }
        }
    }
    UIViewController *top = window.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    return top;
}

// Guest-running detection for hiding the floating button.
//
// Two guest modes, two signals:
// 1. In-process guest: lcGuestAppId is set while the guest owns this
//    process. (Deliberately not the full host guard: after returning
//    from a guest, parts of the guard -- mainBundle, guestAppInfo --
//    may stay flipped even though the LiveContainer UI is back, which
//    used to keep the button hidden forever. lcGuestAppId clearing is
//    the reliable "back in the host UI" signal here; a classic guest
//    exit kills the process and the constructor reinstalls anyway.)
// 2. Multitask/windowed guest: the guest runs in a LiveProcess
//    extension and its UI is hosted by an AppSceneViewController
//    (DecoratedAppSceneViewController in windowed mode) inside our own
//    window hierarchy. It only counts as "in front" when it is the
//    frontmost covering content: a minimized/docked guest (small
//    frame, or retained in the hierarchy behind the LiveContainer UI
//    after closing) must not keep the button hidden -- that was the
//    reported bug: shrink/exit the guest, back in LiveContainer, and
//    the button never came back.
static BOOL LCDesktopIsGuestSceneVC(UIViewController *vc) {
    return [NSStringFromClass(vc.class)
        containsString:@"AppSceneViewController"];
}

// Fraction of the window the VC's view visibly covers (0 when the view
// is not in a window, hidden, or effectively transparent). The
// converted rect accounts for minimize transforms.
static CGFloat LCDesktopVCCoverage(UIViewController *vc) {
    UIView *view = vc.view;
    if (!view.window || view.hidden || view.alpha <= 0.01) return 0;
    CGRect inWindow = [view convertRect:view.bounds toView:nil];
    CGRect overlap = CGRectIntersection(inWindow, view.window.bounds);
    if (CGRectIsNull(overlap) || CGRectIsEmpty(overlap)) return 0;
    CGFloat windowArea = view.window.bounds.size.width *
                         view.window.bounds.size.height;
    if (windowArea <= 0) return 0;
    return (overlap.size.width * overlap.size.height) / windowArea;
}

// Frontmost-content walk: presented VC first, then children in reverse
// (topmost subview) order. A non-guest child covering most of the
// window occludes everything below it, so the walk stops there; small
// children (dock, bars) are looked past. A guest scene only hides the
// button when it itself covers most of the window -- a shrunk guest
// window leaves the LiveContainer UI usable, button included.
static BOOL LCDesktopFrontmostGuestScene(UIViewController *vc) {
    if (!vc) return NO;
    if (vc.presentedViewController &&
        LCDesktopVCCoverage(vc.presentedViewController) > 0.5) {
        return LCDesktopFrontmostGuestScene(vc.presentedViewController);
    }
    if (LCDesktopIsGuestSceneVC(vc)) {
        return LCDesktopVCCoverage(vc) > 0.5;
    }
    for (UIViewController *child in vc.childViewControllers.reverseObjectEnumerator) {
        if (LCDesktopVCCoverage(child) <= 0.01) continue;
        if (LCDesktopFrontmostGuestScene(child)) return YES;
        if (LCDesktopVCCoverage(child) > 0.5) return NO; // occludes below
    }
    return NO;
}

static BOOL LCDesktopGuestAppInFront(void) {
    NSString *guestAppId = LCDesktopDefaultsValue(@"lcGuestAppId");
    if ([guestAppId isKindOfClass:NSString.class] &&
        guestAppId.length > 0) {
        return YES;
    }
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window == LCDesktopOverlayWindow || window.hidden) continue;
            if (LCDesktopFrontmostGuestScene(window.rootViewController)) {
                return YES;
            }
        }
    }
    return NO;
}

static NSTimer *LCDesktopVisibilityTimer = nil;
static void LCDesktopUpdateShakeDetection(void);

// Reattach the overlay to a live foreground scene if its scene went
// away (guest scene churn can disconnect the scene it was created
// with, after which unhiding alone never shows it again), then apply
// the hide/show decision. Called by the poll timer and by lifecycle
// notifications, so returning to LiveContainer restores the button
// even when no notification fires for the guest shrinking/closing.
static void LCDesktopUpdateOverlayVisibility(void) {
    if (!LCDesktopOverlayWindow) {
        [LCDesktopEntry install];
        return;
    }
    UIWindowScene *activeScene = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if ([candidate isKindOfClass:UIWindowScene.class] &&
            candidate.activationState == UISceneActivationStateForegroundActive) {
            activeScene = (UIWindowScene *)candidate;
            break;
        }
    }
    if (activeScene &&
        LCDesktopOverlayWindow.windowScene != activeScene &&
        LCDesktopOverlayWindow.windowScene.activationState !=
            UISceneActivationStateForegroundActive) {
        LCDesktopOverlayWindow.windowScene = activeScene;
    }
    // Manual switch wins over the automatic logic: while manually
    // off, guest enter/exit must never bring the button back.
    BOOL hide = !LCDesktopFloatingButtonEnabled() ||
                LCDesktopGuestAppInFront();
    if (LCDesktopOverlayWindow.hidden != hide) {
        LCDesktopOverlayWindow.hidden = hide;
    }
    LCDesktopUpdateShakeDetection();
}

static UIView *LCDesktopCapsuleView = nil;
static BOOL LCDesktopSuppressTap = NO;

// Shake to restore: while the button is manually hidden the list
// cannot be opened, so shaking the phone in the LiveContainer UI is
// the way back without restarting.
//
// This used to swizzle motionEnded:withEvent: on UIWindow and
// UIViewController. That crashed on device:
//   -[UIViewControllerWrapperView lcDesktop_motionEnded:withEvent:]:
//   unrecognized selector
// Root cause: neither class owns motionEnded -- it is UIResponder's.
// The hook added motionEnded to each class and pointed the hook
// selector at UIResponder's implementation, but UIResponder's default
// motionEnded forwards to the next responder using _cmd, which was
// the hook selector, so the next responder (a plain UIView subclass
// with no hook) received a selector it does not implement. Any
// responder-chain method has this trap; do not swizzle them.
//
// Instead, detect the shake with the accelerometer. CoreMotion is
// loaded dynamically (dlopen + NSClassFromString + objc_msgSend) so
// the build command needs no extra -framework. Detection only runs
// while the button is manually off, the app is active, and no guest
// app is in front; it stops as soon as any of those changes (the
// 0.5s visibility poll and lifecycle notifications re-evaluate), so
// a guest app's own shake handling and battery are untouched.
typedef struct {
    double x, y, z;
} LCDesktopAcceleration;

static id LCDesktopMotionManager = nil;
static BOOL LCDesktopShakeDetectionRunning = NO;
static LCDesktopAcceleration LCDesktopLastAcceleration;
static BOOL LCDesktopHasLastAcceleration = NO;
static NSTimeInterval LCDesktopShakeWindowStart = 0;
static NSTimeInterval LCDesktopLastShakePeak = 0;
static NSInteger LCDesktopShakePeakCount = 0;
static NSTimeInterval LCDesktopLastShakeRestore = 0;

static id LCDesktopSharedMotionManager(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/CoreMotion.framework/CoreMotion",
               RTLD_LAZY);
        Class cls = NSClassFromString(@"CMMotionManager");
        if (cls) LCDesktopMotionManager = [[cls alloc] init];
    });
    return LCDesktopMotionManager;
}

static void LCDesktopStopShakeDetection(void) {
    if (!LCDesktopShakeDetectionRunning) return;
    LCDesktopShakeDetectionRunning = NO;
    LCDesktopHasLastAcceleration = NO;
    LCDesktopShakePeakCount = 0;
    id manager = LCDesktopMotionManager;
    SEL sel = NSSelectorFromString(@"stopAccelerometerUpdates");
    if (manager && [manager respondsToSelector:sel]) {
        ((void (*)(id, SEL))[manager methodForSelector:sel])(manager, sel);
    }
}

static void LCDesktopHandleShakeSample(LCDesktopAcceleration accel) {
    if (LCDesktopFloatingButtonEnabled()) return;
    if (UIApplication.sharedApplication.applicationState !=
        UIApplicationStateActive) return;
    if (LCDesktopGuestAppInFront()) return;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now - LCDesktopLastShakeRestore < 1.5) return; // cooldown
    if (!LCDesktopHasLastAcceleration) {
        LCDesktopLastAcceleration = accel;
        LCDesktopHasLastAcceleration = YES;
        return;
    }
    // High-pass: change since the previous sample, gravity removed.
    // A real shake reverses direction hard, giving repeated large
    // deltas; walking/handling stays well under the threshold.
    double dx = accel.x - LCDesktopLastAcceleration.x;
    double dy = accel.y - LCDesktopLastAcceleration.y;
    double dz = accel.z - LCDesktopLastAcceleration.z;
    LCDesktopLastAcceleration = accel;
    double delta = sqrt(dx * dx + dy * dy + dz * dz);
    if (delta < 1.3) return;
    if (now - LCDesktopLastShakePeak < 0.08) return; // same peak
    if (now - LCDesktopShakeWindowStart > 0.8) {
        LCDesktopShakeWindowStart = now;
        LCDesktopShakePeakCount = 0;
    }
    LCDesktopLastShakePeak = now;
    LCDesktopShakePeakCount++;
    if (LCDesktopShakePeakCount < 2) return;
    LCDesktopShakePeakCount = 0;
    LCDesktopLastShakeRestore = now;
    LCDesktopStopShakeDetection();
    LCDesktopSetFloatingButtonEnabled(YES, NO);
    UINotificationFeedbackGenerator *feedback =
        [UINotificationFeedbackGenerator new];
    [feedback notificationOccurred:UINotificationFeedbackTypeSuccess];
}

static void LCDesktopStartShakeDetection(void) {
    if (LCDesktopShakeDetectionRunning) return;
    id manager = LCDesktopSharedMotionManager();
    if (!manager) return;
    SEL availableSel = NSSelectorFromString(@"isAccelerometerAvailable");
    if (![manager respondsToSelector:availableSel] ||
        !((BOOL (*)(id, SEL))[manager methodForSelector:availableSel])(
            manager, availableSel)) {
        return;
    }
    SEL intervalSel = NSSelectorFromString(@"setAccelerometerUpdateInterval:");
    if ([manager respondsToSelector:intervalSel]) {
        ((void (*)(id, SEL, double))[manager methodForSelector:intervalSel])(
            manager, intervalSel, 0.05);
    }
    SEL startSel = NSSelectorFromString(
        @"startAccelerometerUpdatesToQueue:withHandler:");
    if (![manager respondsToSelector:startSel]) return;
    LCDesktopShakeDetectionRunning = YES;
    LCDesktopHasLastAcceleration = NO;
    LCDesktopShakePeakCount = 0;
    void (^handler)(id, NSError *) = ^(id data, NSError *error) {
        if (!data || error) return;
        // CMAccelerometerData.acceleration via KVC: NSValue wrapping
        // the {x,y,z} struct, no CoreMotion headers/link needed.
        NSValue *value = [data valueForKey:@"acceleration"];
        if (![value isKindOfClass:NSValue.class]) return;
        LCDesktopAcceleration accel = {0, 0, 0};
        [value getValue:&accel];
        LCDesktopHandleShakeSample(accel);
    };
    ((void (*)(id, SEL, NSOperationQueue *, id))
        [manager methodForSelector:startSel])(
            manager, startSel, NSOperationQueue.mainQueue, handler);
}

// Start/stop accelerometer shake detection to match current state.
// Called from the visibility poll, lifecycle notifications, and the
// manual switch, so entering a guest app or restoring the button
// stops detection within one poll tick at the latest.
static void LCDesktopUpdateShakeDetection(void) {
    BOOL shouldRun = !LCDesktopFloatingButtonEnabled() &&
        UIApplication.sharedApplication.applicationState ==
            UIApplicationStateActive &&
        !LCDesktopGuestAppInFront();
    if (shouldRun) {
        LCDesktopStartShakeDetection();
    } else {
        LCDesktopStopShakeDetection();
    }
}

// Poll + lifecycle observers driving hide/restore. The poll is the
// safety net for guest shrink/close paths that fire no notification
// (cheap: one runtime probe plus a bounded VC walk, twice a second,
// only while the host process is alive); notifications make the common
// return-to-host path restore immediately.
static void LCDesktopEnsureVisibilityMachinery(void) {
    static dispatch_once_t observersOnce;
    dispatch_once(&observersOnce, ^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        for (NSNotificationName name in @[
                 UIApplicationDidBecomeActiveNotification,
                 UISceneDidActivateNotification,
                 UIWindowDidBecomeKeyNotification]) {
            [center addObserverForName:name object:nil
                queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
                    LCDesktopUpdateOverlayVisibility();
                    LCDesktopUpdateShakeDetection();
                }];
        }
    });
    if (!LCDesktopVisibilityTimer || !LCDesktopVisibilityTimer.isValid) {
        LCDesktopVisibilityTimer = [NSTimer
            scheduledTimerWithTimeInterval:0.5 repeats:YES
            block:^(NSTimer *timer) {
                LCDesktopUpdateOverlayVisibility();
            }];
        [NSRunLoop.mainRunLoop addTimer:LCDesktopVisibilityTimer
                                forMode:NSRunLoopCommonModes];
    }
}

@implementation LCDesktopEntry

+ (void)install {
    dispatch_async(dispatch_get_main_queue(), ^{
        LCDesktopEnsureVisibilityMachinery();
        if (LCDesktopOverlayWindow) {
            LCDesktopUpdateOverlayVisibility();
            return;
        }
        UIWindowScene *scene = nil;
        for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
            if ([candidate isKindOfClass:UIWindowScene.class]) {
                scene = (UIWindowScene *)candidate;
                break;
            }
        }
        if (!scene) return;
        CGRect bounds = scene.coordinateSpace.bounds;
        // Window is a bit larger than the 76x40 capsule to leave room
        // for the soft shadow. Start at the right edge, above the tab bar.
        LCDesktopOverlayWindow = [[UIWindow alloc] initWithWindowScene:scene];
        LCDesktopOverlayWindow.frame = CGRectMake(bounds.size.width - 98,
                                                  bounds.size.height - 186, 92, 56);
        LCDesktopOverlayWindow.windowLevel = UIWindowLevelAlert + 1;
        LCDesktopOverlayWindow.backgroundColor = UIColor.clearColor;

        // Frosted-glass capsule, matching LiveContainer's floating bars.
        UIView *capsule = [[UIView alloc] initWithFrame:CGRectMake(8, 8, 76, 40)];
        capsule.layer.shadowColor = UIColor.blackColor.CGColor;
        capsule.layer.shadowOpacity = 0.18;
        capsule.layer.shadowRadius = 12;
        capsule.layer.shadowOffset = CGSizeMake(0, 4);
        UIBlurEffect *blur = [UIBlurEffect
            effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
        UIVisualEffectView *glass =
            [[UIVisualEffectView alloc] initWithEffect:blur];
        glass.frame = capsule.bounds;
        glass.layer.cornerRadius = 20;
        glass.layer.cornerCurve = kCACornerCurveContinuous;
        glass.layer.borderWidth = 0.5;
        glass.layer.borderColor = UIColor.separatorColor.CGColor;
        glass.clipsToBounds = YES;
        glass.userInteractionEnabled = NO;
        [capsule addSubview:glass];

        UIImageSymbolConfiguration *symbolConfig = [UIImageSymbolConfiguration
            configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
        UIImageView *iconView = [[UIImageView alloc] initWithImage:
            [UIImage systemImageNamed:@"square.grid.2x2"
                    withConfiguration:symbolConfig]];
        iconView.tintColor = UIColor.labelColor;
        [iconView sizeToFit];
        UILabel *label = [UILabel new];
        label.text = @"桌面";
        label.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        label.textColor = UIColor.labelColor;
        [label sizeToFit];
        CGFloat contentWidth = iconView.bounds.size.width + 5 + label.bounds.size.width;
        CGFloat startX = (76 - contentWidth) / 2;
        iconView.center = CGPointMake(startX + iconView.bounds.size.width / 2, 20);
        label.center = CGPointMake(startX + iconView.bounds.size.width + 5 +
                                   label.bounds.size.width / 2, 20);
        [glass.contentView addSubview:iconView];
        [glass.contentView addSubview:label];
        LCDesktopCapsuleView = capsule;

        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.frame = LCDesktopOverlayWindow.bounds;
        [button addTarget:self action:@selector(buttonTapped)
            forControlEvents:UIControlEventTouchUpInside];
        [button addTarget:self action:@selector(buttonPressed)
            forControlEvents:UIControlEventTouchDown];
        [button addTarget:self action:@selector(buttonReleased)
            forControlEvents:UIControlEventTouchUpOutside |
                             UIControlEventTouchCancel];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
            initWithTarget:self action:@selector(buttonPanned:)];
        [button addGestureRecognizer:pan];
        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc]
                initWithTarget:self action:@selector(buttonLongPressed:)];
        longPress.minimumPressDuration = 0.5;
        [button addGestureRecognizer:longPress];

        UIViewController *root = [UIViewController new];
        root.view.backgroundColor = UIColor.clearColor;
        [root.view addSubview:capsule];
        [root.view addSubview:button];
        LCDesktopOverlayWindow.rootViewController = root;
        LCDesktopOverlayWindow.hidden = !LCDesktopFloatingButtonEnabled();
        LCDesktopUpdateOverlayVisibility();
    });
}

+ (void)buttonPressed {
    [UIView animateWithDuration:0.15 animations:^{
        LCDesktopCapsuleView.transform = CGAffineTransformMakeScale(0.94, 0.94);
    }];
}

+ (void)buttonReleased {
    [UIView animateWithDuration:0.2 animations:^{
        LCDesktopCapsuleView.transform = CGAffineTransformIdentity;
    }];
}

// Drag to move; on release snap to the nearer screen edge.
+ (void)buttonPanned:(UIPanGestureRecognizer *)pan {
    static CGPoint startCenter;
    UIWindow *window = LCDesktopOverlayWindow;
    if (!window) return;
    CGRect screen = window.windowScene.coordinateSpace.bounds;
    if (pan.state == UIGestureRecognizerStateBegan) {
        startCenter = window.center;
        LCDesktopSuppressTap = NO;
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        CGPoint t = [pan translationInView:window];
        if (hypot(t.x, t.y) > 8) LCDesktopSuppressTap = YES;
        CGFloat x = MIN(MAX(startCenter.x + t.x, 54), screen.size.width - 54);
        CGFloat y = MIN(MAX(startCenter.y + t.y, 90), screen.size.height - 120);
        window.center = CGPointMake(x, y);
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled) {
        [self buttonReleased];
        CGFloat snappedX = window.center.x < screen.size.width / 2
            ? 54 : screen.size.width - 54;
        [UIView animateWithDuration:0.35 delay:0
            usingSpringWithDamping:0.8 initialSpringVelocity:0.5
            options:UIViewAnimationOptionCurveEaseOut animations:^{
                window.center = CGPointMake(snappedX, window.center.y);
            } completion:nil];
    }
}

// Long press: hide the button right away (shake brings it back).
+ (void)buttonLongPressed:(UILongPressGestureRecognizer *)press {
    if (press.state == UIGestureRecognizerStateEnded ||
        press.state == UIGestureRecognizerStateCancelled ||
        press.state == UIGestureRecognizerStateFailed) {
        // If the touch-up never reaches buttonTapped (sheet took
        // over), do not leave the next real tap swallowed. The delay
        // lets a touch-up tap consume the flag first.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LCDesktopSuppressTap = NO;
        });
        return;
    }
    if (press.state != UIGestureRecognizerStateBegan) return;
    LCDesktopSuppressTap = YES;
    [self buttonReleased];
    UIViewController *top = LCDesktopTopViewController();
    if (!top || top.presentedViewController) return;
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:nil message:nil
        preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:@"隐藏悬浮按钮"
        style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            LCDesktopSetFloatingButtonEnabled(NO, YES);
        }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消"
        style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView =
        LCDesktopOverlayWindow;
    sheet.popoverPresentationController.sourceRect =
        LCDesktopOverlayWindow.bounds;
    [top presentViewController:sheet animated:YES completion:nil];
}

+ (void)buttonTapped {
    [self buttonReleased];
    if (LCDesktopSuppressTap) { // it was a drag, not a tap
        LCDesktopSuppressTap = NO;
        return;
    }
    LCDesktopListViewController *list = [LCDesktopListViewController new];
    UINavigationController *nav =
        [[UINavigationController alloc] initWithRootViewController:list];
    [LCDesktopTopViewController() presentViewController:nav animated:YES completion:nil];
}

@end

__attribute__((constructor))
static void LCDesktopModuleInit(void) {
    if (!LCDesktopIsHostProcess()) return; // guest app: no-op
    // Observe install downloads from the start so manual-link installs
    // are captured even before the list is first opened.
    LCDesktopInstallCaptureHooks();
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
        object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *note) { [LCDesktopEntry install]; }];
    // If the app already finished launching (late dlopen), install now.
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateBackground) {
        [LCDesktopEntry install];
    }
}
