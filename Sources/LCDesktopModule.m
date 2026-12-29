// LCDesktopModule.m
// LiveContainer host module （模块）: list installed guest apps, multi-select,
// and generate home-screen Web Clip icons (.mobileconfig) for the selection.
//
// Clean-room implementation using only public iOS APIs plus LiveContainer's
// documented on-disk layout:
//   Documents/Applications/<bundle>.app/{Info.plist,LCAppInfo.plist,LCAppIconLight.png}
//   Documents/Data/Application/<container-folder-name>/
//   <app-group>/LiveContainer/Applications/...   (shared apps, LC2)
// Launch URL: livecontainer://livecontainer-launch?bundle-name=<bundle>.app
//             &container-folder-name=<folder>
// Profile delivery mirrors LiveContainer's own App Clip route:
// SFSafariViewController with a data:application/x-apple-aspen-config;base64 URL.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <SafariServices/SafariServices.h>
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
@property (nonatomic, copy, nullable) NSString *containerFolderName;
@property (nonatomic, copy, nullable) NSString *containerName;
@property (nonatomic, copy) NSString *bundlePath;
@property (nonatomic) BOOL isShared;
@property (nonatomic) BOOL isLocked;
@property (nonatomic, strong, nullable) UIImage *icon;
- (NSString *)launchURLString;
- (NSString *)fastLaunchURLString;
- (NSDictionary *)registryEntry;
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
// Fast-launch URL: route through the generic "LC启动器" shortcut, whose
// Launch App (App Intent) action starts the guest without the Web Clip
// Safari hop. The whole launch URL rides in the text input.
- (NSString *)fastLaunchURLString {
    return [NSString stringWithFormat:
        @"shortcuts://run-shortcut?name=%@&input=text&text=%@",
        LCDesktopPercentEncode(@"LC启动器"),
        LCDesktopPercentEncode([self launchURLString])];
}
- (NSDictionary *)registryEntry {
    NSMutableDictionary *entry = [@{
        @"name": self.name ?: @"",
        @"bundle_name": self.bundleName ?: @"",
        @"bundle_identifier": self.bundleIdentifier ?: @"",
        @"launch_url": [self launchURLString],
        @"shared": @(self.isShared),
    } mutableCopy];
    if (self.containerFolderName) entry[@"container_folder_name"] = self.containerFolderName;
    if (self.containerName) entry[@"container_name"] = self.containerName;
    NSData *png = self.icon ? UIImagePNGRepresentation(self.icon) : nil;
    if (png) entry[@"icon_png_base64"] = [png base64EncodedStringWithOptions:0];
    return entry;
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

// Registry export: Shortcuts can read this from LiveContainer's Documents
// folder via Files if profile install ever fails.
static void LCDesktopWriteRegistry(NSArray<LCDesktopApp *> *apps) {
    NSMutableArray *entries = [NSMutableArray array];
    for (LCDesktopApp *app in apps) [entries addObject:[app registryEntry]];
    NSData *json = [NSJSONSerialization dataWithJSONObject:entries
        options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    NSString *path = [LCDesktopDocumentsPath()
        stringByAppendingPathComponent:@"lc-desktop-registry.json"];
    [json writeToFile:path atomically:YES];
}

#pragma mark - Profile building

// Web Clip icons render at 180x180 on modern iPhones; shipping the raw
// (often 1024px) icon bloats the profile and slows install. Center-crop
// to a 180x180 PNG.
static NSData *LCDesktopIconPNG180(UIImage *icon) {
    if (!icon) return nil;
    CGSize target = CGSizeMake(180, 180);
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
    UIImage *resized = [renderer
        imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            CGSize src = icon.size;
            if (src.width <= 0 || src.height <= 0) return;
            CGFloat scale = MAX(target.width / src.width,
                                target.height / src.height);
            CGSize draw = CGSizeMake(src.width * scale, src.height * scale);
            CGRect rect = CGRectMake((target.width - draw.width) / 2,
                                     (target.height - draw.height) / 2,
                                     draw.width, draw.height);
            [icon drawInRect:rect];
        }];
    return UIImagePNGRepresentation(resized);
}

static NSDictionary *LCDesktopBuildProfile(NSArray<LCDesktopApp *> *selected,
                                           BOOL fastLaunch) {
    NSMutableArray *payloads = [NSMutableArray array];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (LCDesktopApp *app in selected) {
        [names addObject:app.name];
        NSString *ident = [NSString stringWithFormat:@"com.muse.lcdesktop.%@",
                           app.bundleName];
        if (app.containerFolderName.length > 0) {
            ident = [ident stringByAppendingFormat:@".%@", app.containerFolderName];
        }
        NSMutableDictionary *payload = [@{
            @"FullScreen": @YES,
            @"IgnoreManifestScope": @YES,
            @"IsRemovable": @YES,
            @"Label": app.name,
            @"PayloadDescription": [NSString stringWithFormat:
                @"Web Clip for launching %@ (%@) in LiveContainer",
                app.name, app.bundleName],
            @"PayloadDisplayName": app.name,
            @"PayloadIdentifier": ident,
            @"PayloadType": @"com.apple.webClip.managed",
            @"PayloadUUID": NSUUID.UUID.UUIDString,
            @"PayloadVersion": @1,
            @"Precomposed": @YES,
            @"URL": fastLaunch ? [app fastLaunchURLString]
                               : [app launchURLString],
        } mutableCopy];
        NSData *png = LCDesktopIconPNG180(app.icon);
        if (png) payload[@"Icon"] = png;
        [payloads addObject:payload];
    }
    return @{
        @"ConsentText": @{@"default": [NSString stringWithFormat:
            @"This profile installs home-screen icons that open %@ in LiveContainer",
            [names componentsJoinedByString:@", "]]},
        @"PayloadContent": payloads,
        @"PayloadDescription": @"Home-screen icons for LiveContainer guest apps",
        @"PayloadDisplayName": @"LiveContainer 桌面图标",
        @"PayloadIdentifier": @"com.muse.lcdesktop.profile",
        @"PayloadOrganization": @"LC Desktop Module",
        @"PayloadRemovalDisallowed": @NO,
        @"PayloadType": @"Configuration",
        @"PayloadUUID": NSUUID.UUID.UUIDString,
        @"PayloadVersion": @1,
    };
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

#pragma mark - UI

@interface LCDesktopListViewController : UITableViewController
@property (nonatomic, strong) NSArray<LCDesktopApp *> *apps;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *selectedRows;
@property (nonatomic, strong) UIBarButtonItem *selectAllItem;
@property (nonatomic, strong) UIBarButtonItem *generateItem;
@property (nonatomic) BOOL fastLaunch;
@property (nonatomic, strong) UIDocumentInteractionController *docController;
@property (nonatomic) BOOL generatingShortcut;
@end

@implementation LCDesktopListViewController

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"添加到桌面";
    // Fast launch defaults ON; remember the user's choice.
    id savedFast = [NSUserDefaults.standardUserDefaults
        objectForKey:@"LCDesktopFastLaunch"];
    self.fastLaunch = savedFast ? [savedFast boolValue] : YES;
    self.apps = LCDesktopScanApps();
    LCDesktopWriteRegistry(self.apps);
    self.selectedRows = [NSMutableSet set];
    self.navigationController.navigationBar.prefersLargeTitles = YES;
    self.navigationItem.largeTitleDisplayMode =
        UINavigationItemLargeTitleDisplayModeAlways;
    self.tableView.rowHeight = 56;
    self.tableView.separatorInset = UIEdgeInsetsMake(0, 68, 0, 0);

    // Hint: one profile carries every selected icon, so batch-selecting
    // avoids installing a profile per app.
    UILabel *hint = [UILabel new];
    hint.text = @"勾选多个 App 批量生成图标（一个描述文件）；"
                @"左滑或长按单个 App 可生成快捷指令。";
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
    self.selectAllItem = [[UIBarButtonItem alloc]
        initWithTitle:@"全选" style:UIBarButtonItemStylePlain
        target:self action:@selector(selectAllTapped)];
    self.navigationItem.rightBarButtonItem = self.selectAllItem;
    self.generateItem = [[UIBarButtonItem alloc] initWithTitle:@"生成桌面图标"
        style:UIBarButtonItemStyleDone target:self action:@selector(generateTapped)];
    self.toolbarItems = @[
        [[UIBarButtonItem alloc] initWithTitle:@"导出清单"
            style:UIBarButtonItemStylePlain target:self action:@selector(exportTapped)],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
            target:nil action:nil],
        self.generateItem,
    ];
    [self updateSelectionUI];
}

- (void)updateSelectionUI {
    NSUInteger count = self.selectedRows.count;
    self.generateItem.title = count > 0
        ? [NSString stringWithFormat:@"生成桌面图标（%lu）", (unsigned long)count]
        : @"生成桌面图标";
    self.generateItem.enabled = count > 0;
    BOOL allSelected = self.apps.count > 0 && count == self.apps.count;
    self.selectAllItem.title = allSelected ? @"取消全选" : @"全选";
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setToolbarHidden:NO animated:animated];
}

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)selectAllTapped {
    BOOL allSelected = self.selectedRows.count == self.apps.count;
    [self.selectedRows removeAllObjects];
    if (!allSelected) {
        for (NSUInteger i = 0; i < self.apps.count; i++) {
            [self.selectedRows addObject:@(i)];
        }
    }
    [self.tableView reloadData];
    [self updateSelectionUI];
}

- (NSArray<LCDesktopApp *> *)selectedApps {
    NSMutableArray *selected = [NSMutableArray array];
    for (NSNumber *row in self.selectedRows) {
        [selected addObject:self.apps[row.unsignedIntegerValue]];
    }
    return selected;
}

- (void)generateTapped {
    NSArray<LCDesktopApp *> *selected = [self selectedApps];
    if (selected.count == 0) {
        [self showAlert:@"先选择至少一个 App"];
        return;
    }
    NSDictionary *profile = LCDesktopBuildProfile(selected, self.fastLaunch);
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:profile
        format:NSPropertyListXMLFormat_v1_0 options:0 error:&error];
    if (!data) {
        [self showAlert:[NSString stringWithFormat:@"生成失败：%@", error]];
        return;
    }
    // Same delivery LiveContainer uses for App Clip profiles: Safari
    // downloads the profile, user installs it in Settings.
    NSString *urlString = [NSString stringWithFormat:
        @"data:application/x-apple-aspen-config;base64,%@",
        [data base64EncodedStringWithOptions:0]];
    NSURL *url = [NSURL URLWithString:urlString];
    SFSafariViewController *safari =
        [[SFSafariViewController alloc] initWithURL:url];
    [self presentViewController:safari animated:YES completion:nil];
}

- (void)exportTapped {
    NSString *path = [LCDesktopDocumentsPath()
        stringByAppendingPathComponent:@"lc-desktop-registry.json"];
    NSURL *url = [NSURL fileURLWithPath:path];
    UIActivityViewController *share = [[UIActivityViewController alloc]
        initWithActivityItems:@[url] applicationActivities:nil];
    share.popoverPresentationController.barButtonItem = self.toolbarItems.firstObject;
    [self presentViewController:share animated:YES completion:nil];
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
        alertControllerWithTitle:@"桌面图标" message:message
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

- (void)fastLaunchSwitchChanged:(UISwitch *)sender {
    self.fastLaunch = sender.isOn;
    [NSUserDefaults.standardUserDefaults setBool:sender.isOn
                                          forKey:@"LCDesktopFastLaunch"];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 1 : (NSInteger)self.apps.count;
}

- (NSString *)tableView:(UITableView *)tableView
    titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"快速启动经「LC启动器」快捷指令直接启动 App，不绕 Safari；"
               @"需先导入该快捷指令。关闭则图标直连 LiveContainer。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        UITableViewCell *cell =
            [tableView dequeueReusableCellWithIdentifier:@"fastLaunch"];
        if (!cell) {
            cell = [[UITableViewCell alloc]
                initWithStyle:UITableViewCellStyleSubtitle
              reuseIdentifier:@"fastLaunch"];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            UISwitch *toggle = [UISwitch new];
            [toggle addTarget:self
                       action:@selector(fastLaunchSwitchChanged:)
             forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
        }
        cell.textLabel.text = @"快速启动";
        cell.textLabel.font = [UIFont systemFontOfSize:16];
        cell.detailTextLabel.text = @"经「LC启动器」快捷指令打开";
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        ((UISwitch *)cell.accessoryView).on = self.fastLaunch;
        return cell;
    }
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"app"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"app"];
    }
    LCDesktopApp *app = self.apps[(NSUInteger)indexPath.row];
    cell.textLabel.text = app.name;
    cell.textLabel.font = [UIFont systemFontOfSize:16];
    NSMutableArray<NSString *> *detail = [NSMutableArray array];
    if (app.containerName.length > 0) [detail addObject:app.containerName];
    [detail addObject:app.isShared ? @"共享" : @"私有"];
    if (app.isLocked) [detail addObject:@"已锁定"];
    cell.detailTextLabel.text = [detail componentsJoinedByString:@" · "];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.imageView.image = [self roundedIcon:app.icon];
    cell.tintColor = UIColor.systemBlueColor;
    cell.accessoryType = [self.selectedRows containsObject:@(indexPath.row)]
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 0) return;
    NSNumber *row = @(indexPath.row);
    if ([self.selectedRows containsObject:row]) {
        [self.selectedRows removeObject:row];
    } else {
        [self.selectedRows addObject:row];
    }
    [tableView reloadRowsAtIndexPaths:@[indexPath]
                     withRowAnimation:UITableViewRowAnimationNone];
    [self updateSelectionUI];
}

// Trailing swipe and long-press both offer the per-app shortcut route.
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) return nil;
    LCDesktopApp *app = self.apps[(NSUInteger)indexPath.row];
    __weak typeof(self) weakSelf = self;
    UIContextualAction *action = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"快捷指令"
        handler:^(UIContextualAction *act, UIView *view,
                  void (^done)(BOOL)) {
            done(YES);
            [weakSelf generateShortcutForApp:app];
        }];
    action.backgroundColor = UIColor.systemIndigoColor;
    action.image = [UIImage systemImageNamed:@"bolt.fill"];
    return [UISwipeActionsConfiguration configurationWithActions:@[action]];
}

- (UIContextMenuConfiguration *)tableView:(UITableView *)tableView
    contextMenuConfigurationForRowAtIndexPath:(NSIndexPath *)indexPath
    point:(CGPoint)point {
    if (indexPath.section == 0) return nil;
    LCDesktopApp *app = self.apps[(NSUInteger)indexPath.row];
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
        previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
            UIAction *make = [UIAction actionWithTitle:@"生成快捷指令"
                image:[UIImage systemImageNamed:@"bolt.fill"]
                identifier:nil handler:^(UIAction *act) {
                    [weakSelf generateShortcutForApp:app];
                }];
            return [UIMenu menuWithTitle:app.name children:@[make]];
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
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidFinishLaunchingNotification
        object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *note) { [LCDesktopEntry install]; }];
    // If the app already finished launching (late dlopen), install now.
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateBackground) {
        [LCDesktopEntry install];
    }
}
