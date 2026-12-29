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
#import <SafariServices/SafariServices.h>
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
- (NSDictionary *)registryEntry;
@end

@implementation LCDesktopApp
- (NSString *)launchURLString {
    NSString *url = [NSString stringWithFormat:
        @"livecontainer://livecontainer-launch?bundle-name=%@", self.bundleName];
    if (self.containerFolderName.length > 0) {
        url = [url stringByAppendingFormat:@"&container-folder-name=%@",
               self.containerFolderName];
    }
    return url;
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

static NSDictionary *LCDesktopBuildProfile(NSArray<LCDesktopApp *> *selected) {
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
            @"Precomposed": @NO,
            @"URL": [app launchURLString],
        } mutableCopy];
        NSData *png = app.icon ? UIImagePNGRepresentation(app.icon) : nil;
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

#pragma mark - UI

@interface LCDesktopListViewController : UITableViewController
@property (nonatomic, strong) NSArray<LCDesktopApp *> *apps;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *selectedRows;
@end

@implementation LCDesktopListViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"添加到桌面";
    self.apps = LCDesktopScanApps();
    LCDesktopWriteRegistry(self.apps);
    self.selectedRows = [NSMutableSet set];
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc]
        initWithBarButtonSystemItem:UIBarButtonSystemItemClose
        target:self action:@selector(closeTapped)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"全选" style:UIBarButtonItemStylePlain
        target:self action:@selector(selectAllTapped)];
    self.toolbarItems = @[
        [[UIBarButtonItem alloc] initWithTitle:@"导出清单"
            style:UIBarButtonItemStylePlain target:self action:@selector(exportTapped)],
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
            target:nil action:nil],
        [[UIBarButtonItem alloc] initWithTitle:@"生成桌面图标"
            style:UIBarButtonItemStyleDone target:self action:@selector(generateTapped)],
    ];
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
    NSDictionary *profile = LCDesktopBuildProfile(selected);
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

- (void)showAlert:(NSString *)message {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"桌面图标" message:message
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好"
        style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark UITableView

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.apps.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"app"];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"app"];
    }
    LCDesktopApp *app = self.apps[(NSUInteger)indexPath.row];
    cell.textLabel.text = app.name;
    NSMutableArray<NSString *> *detail = [NSMutableArray array];
    if (app.containerName.length > 0) [detail addObject:app.containerName];
    [detail addObject:app.isShared ? @"共享" : @"私有"];
    if (app.isLocked) [detail addObject:@"已锁定"];
    cell.detailTextLabel.text = [detail componentsJoinedByString:@" · "];
    cell.imageView.image = app.icon;
    cell.accessoryType = [self.selectedRows containsObject:@(indexPath.row)]
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSNumber *row = @(indexPath.row);
    if ([self.selectedRows containsObject:row]) {
        [self.selectedRows removeObject:row];
    } else {
        [self.selectedRows addObject:row];
    }
    [tableView reloadRowsAtIndexPaths:@[indexPath]
                     withRowAnimation:UITableViewRowAnimationNone];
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

@interface LCDesktopEntry : NSObject
+ (void)install;
@end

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
        LCDesktopOverlayWindow = [[UIWindow alloc] initWithWindowScene:scene];
        LCDesktopOverlayWindow.frame = CGRectMake(bounds.size.width - 76,
                                                  bounds.size.height - 180, 60, 60);
        LCDesktopOverlayWindow.windowLevel = UIWindowLevelAlert + 1;
        LCDesktopOverlayWindow.backgroundColor = UIColor.clearColor;
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        button.frame = LCDesktopOverlayWindow.bounds;
        button.backgroundColor = [UIColor.systemBlueColor colorWithAlphaComponent:0.9];
        button.layer.cornerRadius = 30;
        button.tintColor = UIColor.whiteColor;
        [button setTitle:@"桌面" forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont boldSystemFontOfSize:15];
        [button addTarget:self action:@selector(buttonTapped)
            forControlEvents:UIControlEventTouchUpInside];
        UIViewController *root = [UIViewController new];
        root.view.backgroundColor = UIColor.clearColor;
        [root.view addSubview:button];
        LCDesktopOverlayWindow.rootViewController = root;
        LCDesktopOverlayWindow.hidden = NO;
    });
}

+ (void)buttonTapped {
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
