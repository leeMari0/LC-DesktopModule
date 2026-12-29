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
// bundleName, version, buildVersion, launchURL, installURL, sourceURL,
// origin (source-match / manual / captured / unknown), firstSeen,
// lastSeen (ISO-8601), installed (bool), isShared (bool).
// Uninstalled apps keep their record with installed=false.
//
// installURL provenance, most trustworthy first: captured (the actual
// download URL observed in-process at install time) and manual (user
// pasted it) are never overwritten by source-match (inferred by matching
// bundle id + version against the user's added AltStore sources).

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
    return @"未记录";
}

@interface LCDesktopLedger : NSObject
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *records;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *pending;
+ (instancetype)sharedLedger;
- (void)loadIfNeeded;
- (void)save;
- (void)syncWithApps:(NSArray<LCDesktopApp *> *)apps;
- (NSMutableDictionary *)recordForBundleName:(NSString *)bundleName;
- (NSArray<NSMutableDictionary *> *)uninstalledRecords;
- (void)recordPendingURLString:(NSString *)urlString;
- (void)applyManualInstallURL:(NSString *)urlString
                    forRecord:(NSMutableDictionary *)record;
- (void)associatePendingURLString:(NSString *)urlString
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
            [self.records addObject:[record mutableCopy]];
        }
    }
    for (NSDictionary *entry in root[@"pending"] ?: @[]) {
        if ([entry isKindOfClass:NSDictionary.class] &&
            [entry[@"url"] isKindOfClass:NSString.class]) {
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

// Upsert the scanned apps into the ledger. New bundles and version
// changes adopt the most recent captured download URL (origin=captured).
// The very first sync never adopts: every pre-existing app looks "new"
// then, and a stray pending URL would land on the wrong app. It stays
// in pending for manual association from the detail page instead.
- (void)syncWithApps:(NSArray<LCDesktopApp *> *)apps {
    [self loadIfNeeded];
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
            if (donor && [donor[@"installURL"] length] > 0) {
                record[@"installURL"] = donor[@"installURL"];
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

        BOOL carriedLink = isNew && [record[@"installURL"] length] > 0 &&
            ([record[@"origin"] isEqualToString:@"manual"] ||
             [record[@"origin"] isEqualToString:@"captured"]);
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
            NSMutableDictionary *pending = [self latestPendingSince:earliest];
            if (pending) {
                record[@"installURL"] = pending[@"url"];
                record[@"origin"] = @"captured";
                [self.pending removeObject:pending];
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

- (void)applyManualInstallURL:(NSString *)urlString
                    forRecord:(NSMutableDictionary *)record {
    [self loadIfNeeded];
    NSString *trimmed = [urlString
        stringByTrimmingCharactersInSet:
            NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
    record[@"installURL"] = trimmed;
    record[@"origin"] = trimmed.length > 0 ? @"manual" : @"unknown";
    if (trimmed.length == 0) record[@"sourceURL"] = @"";
    [self save];
}

- (void)associatePendingURLString:(NSString *)urlString
                        forRecord:(NSMutableDictionary *)record {
    [self loadIfNeeded];
    record[@"installURL"] = urlString ?: @"";
    record[@"origin"] = @"captured";
    NSMutableArray *kept = [NSMutableArray array];
    for (NSMutableDictionary *entry in self.pending) {
        if (![entry[@"url"] isEqualToString:urlString]) [kept addObject:entry];
    }
    self.pending = kept;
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
                [origin isEqualToString:@"captured"]) continue;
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
                userInfo:@{NSLocalizedDescriptionKey: @"台账文件格式不对"}];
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
            record[@"installed"] = @NO; // next sync re-marks what exists
            [self.records addObject:record];
            continue;
        }
        BOOL existingStrong =
            [existing[@"origin"] isEqualToString:@"manual"] ||
            [existing[@"origin"] isEqualToString:@"captured"];
        if (!existingStrong && [incoming[@"installURL"] length] > 0) {
            existing[@"installURL"] = incoming[@"installURL"];
            existing[@"sourceURL"] = incoming[@"sourceURL"] ?: @"";
            existing[@"origin"] = incoming[@"origin"] ?: @"unknown";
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
            SEL original = NSSelectorFromString(name);
            SEL swizzled = NSSelectorFromString(
                [@"lcd_" stringByAppendingString:name]);
            Method originalMethod =
                class_getInstanceMethod(NSURLSession.class, original);
            Method swizzledMethod =
                class_getInstanceMethod(NSURLSession.class, swizzled);
            if (originalMethod && swizzledMethod) {
                method_exchangeImplementations(originalMethod, swizzledMethod);
            }
        }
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
    NSString *sourceURL = record[@"sourceURL"] ?: @"";
    NSMutableArray *info = [NSMutableArray array];
    NSString *version = record[@"version"] ?: @"";
    if ([record[@"buildVersion"] length] > 0) {
        version = [NSString stringWithFormat:@"%@ (%@)",
                   version, record[@"buildVersion"]];
    }
    [info addObject:@{@"title": @"版本", @"value": version}];
    [info addObject:@{@"title": @"Bundle ID",
                      @"value": record[@"bundleIdentifier"] ?: @""}];
    BOOL installed = [record[@"installed"] boolValue];
    [info addObject:@{@"title": @"状态",
                      @"value": installed
                          ? ([record[@"isShared"] boolValue]
                                 ? @"已安装 · 共享" : @"已安装 · 私有")
                          : @"已卸载（记录保留）"}];
    if ([record[@"firstSeen"] length] > 0) {
        [info addObject:@{@"title": @"首次记录",
                          @"value": [self shortDate:record[@"firstSeen"]]}];
    }
    if ([record[@"lastSeen"] length] > 0) {
        [info addObject:@{@"title": @"最近确认",
                          @"value": [self shortDate:record[@"lastSeen"]]}];
    }

    NSMutableArray *link = [NSMutableArray array];
    [link addObject:@{@"title": @"安装链接",
                      @"value": installURL.length > 0 ? installURL : @"未记录",
                      @"multiline": @YES}];
    [link addObject:@{@"title": @"链接来源",
                      @"value": LCDesktopOriginLabel(record[@"origin"])}];
    if (sourceURL.length > 0) {
        [link addObject:@{@"title": @"源地址", @"value": sourceURL,
                          @"multiline": @YES}];
    }

    NSMutableArray *actions = [NSMutableArray array];
    if (self.app) {
        [actions addObject:@{@"title": @"生成快捷指令",
                             @"action": @"shortcut", @"icon": @"bolt.fill"}];
    }
    if (installURL.length > 0) {
        [actions addObject:@{@"title": @"复制安装链接",
                             @"action": @"copyInstall", @"icon": @"doc.on.doc"}];
        NSString *scheme = [NSURL URLWithString:installURL].scheme.lowercaseString;
        if ([scheme isEqualToString:@"http"] ||
            [scheme isEqualToString:@"https"] ||
            [scheme isEqualToString:@"itms-services"]) {
            [actions addObject:@{@"title": @"打开安装链接（重新安装）",
                                 @"action": @"openInstall",
                                 @"icon": @"arrow.down.app"}];
        }
    }
    [actions addObject:@{@"title": installURL.length > 0
                             ? @"编辑安装链接" : @"补录安装链接",
                         @"action": @"editInstall", @"icon": @"pencil"}];
    if (LCDesktopLedger.sharedLedger.pending.count > 0) {
        [actions addObject:@{@"title": @"从捕获记录选择链接",
                             @"action": @"pickPending",
                             @"icon": @"clock.arrow.circlepath"}];
    }
    if ([record[@"launchURL"] length] > 0) {
        [actions addObject:@{@"title": @"复制启动 URL",
                             @"action": @"copyLaunch", @"icon": @"link"}];
    }
    return @[info, link, actions];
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

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return (NSInteger)[self sections].count;
}

- (NSString *)tableView:(UITableView *)tableView
    titleForHeaderInSection:(NSInteger)section {
    return @[@"应用信息", @"安装台账", @"操作"][(NSUInteger)section];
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
    BOOL multiline = [row[@"multiline"] boolValue];
    NSString *identifier = multiline ? @"detailMultiline"
        : (isAction ? @"detailAction" : @"detailValue");
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc]
            initWithStyle:multiline ? UITableViewCellStyleSubtitle
                                    : UITableViewCellStyleValue1
            reuseIdentifier:identifier];
    }
    cell.textLabel.text = row[@"title"];
    cell.textLabel.font = [UIFont systemFontOfSize:16];
    if (isAction) {
        cell.detailTextLabel.text = nil;
        cell.imageView.image = [UIImage systemImageNamed:row[@"icon"]];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else if (multiline) {
        cell.detailTextLabel.text = row[@"value"];
        cell.detailTextLabel.numberOfLines = 0;
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.imageView.image = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        cell.detailTextLabel.text = row[@"value"];
        cell.detailTextLabel.numberOfLines = 1;
        cell.imageView.image = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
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
    if ([action isEqualToString:@"shortcut"]) {
        if (self.app && self.onGenerateShortcut) {
            self.onGenerateShortcut(self.app);
        }
    } else if ([action isEqualToString:@"copyInstall"]) {
        [self copyText:self.record[@"installURL"] label:@"安装链接"];
    } else if ([action isEqualToString:@"copyLaunch"]) {
        [self copyText:self.record[@"launchURL"] label:@"启动 URL"];
    } else if ([action isEqualToString:@"openInstall"]) {
        NSURL *url = [NSURL URLWithString:self.record[@"installURL"] ?: @""];
        if (url) {
            [UIApplication.sharedApplication openURL:url options:@{}
                completionHandler:nil];
        }
    } else if ([action isEqualToString:@"editInstall"]) {
        [self editInstallURL];
    } else if ([action isEqualToString:@"pickPending"]) {
        [self pickPendingURL];
    }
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

- (void)pickPendingURL {
    NSArray<NSMutableDictionary *> *pending =
        LCDesktopLedger.sharedLedger.pending;
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"捕获到的下载链接"
        message:@"选一条关联到这个 App（安装时在 LiveContainer 里"
                @"观察到的下载地址）。"
        preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    // Newest first.
    for (NSDictionary *entry in pending.reverseObjectEnumerator) {
        NSString *url = entry[@"url"] ?: @"";
        NSString *title = [NSString stringWithFormat:@"%@  %@",
            [self shortDate:entry[@"time"]], url];
        [sheet addAction:[UIAlertAction actionWithTitle:title
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *act) {
                typeof(self) self = weakSelf;
                if (!self) return;
                [LCDesktopLedger.sharedLedger
                    associatePendingURLString:url forRecord:self.record];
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
    self.title = @"桌面与台账";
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
    self.navigationController.navigationBar.prefersLargeTitles = YES;
    self.navigationItem.largeTitleDisplayMode =
        UINavigationItemLargeTitleDisplayModeAlways;
    self.tableView.rowHeight = 56;
    self.tableView.separatorInset = UIEdgeInsetsMake(0, 68, 0, 0);

    UILabel *hint = [UILabel new];
    hint.text = @"点 App 查看安装台账（安装链接、来源）；"
                @"左滑或长按可直接生成快捷指令，加到桌面后打开。";
    hint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    hint.textColor = UIColor.secondaryLabelColor;
    hint.numberOfLines = 0;
    CGFloat width = self.tableView.bounds.size.width;
    if (width <= 0) width = UIScreen.mainScreen.bounds.size.width;
    CGSize fit = [hint sizeThatFits:CGSizeMake(width - 64, CGFLOAT_MAX)];
    hint.frame = CGRectMake(32, 12, width - 64, fit.height);
    UIView *header = [[UIView alloc]
        initWithFrame:CGRectMake(0, 0, width, fit.height + 20)];
    [header addSubview:hint];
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
}

// Share the ledger JSON (backup / move to a new phone). Import is not
// wired up in v1; the format is versioned for it.
- (void)exportLedgerTapped {
    NSURL *fileURL = [LCDesktopLedger.sharedLedger exportFileURL];
    if (!fileURL) {
        [self showAlert:@"台账导出失败"];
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
            ? @"已记录链接" : @"未记录链接"];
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
        ? @"已记录链接" : @"未记录链接"];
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
        title:@"台账"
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
            [items addObject:[UIAction actionWithTitle:@"查看台账"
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

// Guest-running detection for hiding the floating button. Two signals,
// either one hides (prefer hiding over showing inside a guest app):
// 1. Host guard flips: in-process guest launch overwrites mainBundle and
//    sets lcGuestAppId, so LCDesktopIsHostProcess() turns false.
// 2. Multitask guest: the guest runs in a LiveProcess extension while this
//    host process stays alive, so the guard stays true -- but the guest UI
//    is hosted by an AppSceneViewController (DecoratedAppSceneViewController
//    in windowed mode) inside our own window hierarchy. If one is visible
//    on screen, a guest app is in front. When the guest is docked/closed
//    and the LC UI is back, no visible AppScene VC remains and the button
//    reappears.
static BOOL LCDesktopVCIsVisibleGuestScene(UIViewController *vc) {
    if (!vc) return NO;
    NSString *className = NSStringFromClass(vc.class);
    if ([className containsString:@"AppSceneViewController"] &&
        vc.view.window && !vc.view.hidden && vc.view.alpha > 0.01) {
        CGRect inWindow = [vc.view convertRect:vc.view.bounds toView:nil];
        if (CGRectIntersectsRect(inWindow, vc.view.window.bounds)) {
            return YES;
        }
    }
    if (LCDesktopVCIsVisibleGuestScene(vc.presentedViewController)) return YES;
    for (UIViewController *child in vc.childViewControllers) {
        if (LCDesktopVCIsVisibleGuestScene(child)) return YES;
    }
    return NO;
}

static BOOL LCDesktopGuestAppInFront(void) {
    if (!LCDesktopIsHostProcess()) return YES;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] ||
            scene.activationState != UISceneActivationStateForegroundActive) {
            continue;
        }
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window == LCDesktopOverlayWindow || window.hidden) continue;
            if (LCDesktopVCIsVisibleGuestScene(window.rootViewController)) {
                return YES;
            }
        }
    }
    return NO;
}

static NSTimer *LCDesktopVisibilityTimer = nil;

static void LCDesktopUpdateOverlayVisibility(void) {
    if (!LCDesktopOverlayWindow) return;
    BOOL hide = LCDesktopGuestAppInFront();
    if (LCDesktopOverlayWindow.hidden != hide) {
        LCDesktopOverlayWindow.hidden = hide;
    }
}

@interface LCDesktopEntry : NSObject
+ (void)install;
@end

static UIView *LCDesktopCapsuleView = nil;
static BOOL LCDesktopSuppressTap = NO;

@implementation LCDesktopEntry

+ (void)install {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (LCDesktopOverlayWindow) return;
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

        UIViewController *root = [UIViewController new];
        root.view.backgroundColor = UIColor.clearColor;
        [root.view addSubview:capsule];
        [root.view addSubview:button];
        LCDesktopOverlayWindow.rootViewController = root;
        LCDesktopOverlayWindow.hidden = NO;
        // Poll for guest-app-in-front and hide/show accordingly. Cheap:
        // two runtime probes plus a bounded VC walk, twice a second.
        LCDesktopUpdateOverlayVisibility();
        if (!LCDesktopVisibilityTimer) {
            LCDesktopVisibilityTimer = [NSTimer
                scheduledTimerWithTimeInterval:0.5 repeats:YES
                block:^(NSTimer *timer) {
                    LCDesktopUpdateOverlayVisibility();
                }];
            [NSRunLoop.mainRunLoop addTimer:LCDesktopVisibilityTimer
                                    forMode:NSRunLoopCommonModes];
        }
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
