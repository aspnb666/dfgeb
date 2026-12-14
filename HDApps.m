//
//  HDApps.m
//  Hotd0gFM
//

#import "HDApps.h"
#import "HDVFS.h"

#import <dlfcn.h>

@implementation HDAppEntry
@end

@implementation HDApps

+ (void)loadLaunchServices
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *paths[] = {
            "/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices",
            "/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices",
            "/System/Library/Frameworks/UIKit.framework/UIKit",
        };
        for (int i = 0; i < 3; i++) dlopen(paths[i], RTLD_NOW);
    });
}

+ (NSString *)localizedNameForBundle:(NSString *)bundleID
{
    if (!bundleID.length) return nil;
    [self loadLaunchServices];
    Class proxy = NSClassFromString(@"LSApplicationProxy");
    if (!proxy) return nil;
    SEL sel = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (![proxy respondsToSelector:sel]) return nil;
    id app = [proxy performSelector:sel withObject:bundleID];
    if (!app) return nil;
    @try {
        id name = [app valueForKey:@"localizedName"];
        if ([name isKindOfClass:[NSString class]] && [name length]) return name;
    } @catch (NSException *e) {
        return nil;
    }
    return nil;
}

+ (NSArray<HDAppEntry *> *)entriesInDirectory:(NSString *)root type:(NSString *)kind
{
    if (![[HDVFS shared] ensureAccess:root]) return @[];
    NSArray<HDFileInfo *> *children = [[HDVFS shared] listDirectory:root error:NULL];
    NSMutableArray<HDAppEntry *> *result = [NSMutableArray array];
    for (HDFileInfo *info in children) {
        if (!info.isDirectory) continue;
        NSString *metaPath = [info.path stringByAppendingPathComponent:
                              @".com.apple.mobile_container_manager.metadata.plist"];
        NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:metaPath];
        NSString *ident = plist[@"MCMMetadataIdentifier"];
        if (![ident isKindOfClass:[NSString class]]) ident = info.name;

        HDAppEntry *entry = [HDAppEntry new];
        entry.bundleIdentifier = ident;
        entry.containerPath = info.path;
        entry.displayName = [self localizedNameForBundle:ident] ?: ident;
        entry.dataSize = 0;
        if ([kind isEqualToString:@"app"]) {
            // bundle 容器路径：/private/var/containers/Bundle/Application/<UUID>/<Name>.app
            NSString *bundleRoot = @"/private/var/containers/Bundle/Application";
            if ([[HDVFS shared] ensureAccess:bundleRoot]) {
                NSArray<HDFileInfo *> *bundles = [[HDVFS shared] listDirectory:bundleRoot error:NULL];
                for (HDFileInfo *b in bundles) {
                    if (!b.isDirectory) continue;
                    NSString *inner = [b.path stringByAppendingPathComponent:
                                       [ident stringByAppendingString:@".app"]];
                    if ([[HDVFS shared] fileExistsAtPath:inner] &&
                        [[HDVFS shared] ensureAccess:inner]) {
                        entry.bundlePath = inner;
                        break;
                    }
                }
            }
        }
        [result addObject:entry];
    }
    [result sortUsingComparator:^NSComparisonResult(HDAppEntry *a, HDAppEntry *b) {
        return [a.displayName localizedStandardCompare:b.displayName];
    }];
    return result;
}

+ (NSArray<HDAppEntry *> *)dataContainers
{
    return [self entriesInDirectory:@"/private/var/mobile/Containers/Data/Application" type:@"app"];
}

+ (NSArray<HDAppEntry *> *)appGroups
{
    return [self entriesInDirectory:@"/private/var/mobile/Containers/Shared/AppGroup" type:@"group"];
}

@end