//
//  HDApps.h
//  Hotd0gFM
//
//  通过 hotd0g 授权后的 Containers 树枚举已安装 App 的数据容器。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface HDAppEntry : NSObject
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy) NSString *containerPath;
@property (nonatomic, copy) NSString *bundlePath;
@property (nonatomic) unsigned long long dataSize;
@end

@interface HDApps : NSObject

/// 直接读 Containers/Data/Application 下每个容器的 metadata plist。
+ (NSArray<HDAppEntry *> *)dataContainers;
+ (NSArray<HDAppEntry *> *)appGroups;

@end

NS_ASSUME_NONNULL_END