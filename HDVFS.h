//
//  HDVFS.h
//  Hotd0gFM
//
//  hotd0g 沙盒逃逸之上的文件系统抽象层。
//  所有路径访问都会先确保拥有对应的 sandbox extension，然后才走 POSIX 调用。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString *const HDVFSErrorDomain;

/// 授权来源，用于界面展示与诊断。
typedef NS_ENUM(NSInteger, HDGrantRoute) {
    HDGrantRouteNone = 0,
    HDGrantRouteCached,        // 已被先前授权覆盖，未发新请求
    HDGrantRoutePhotos,        // PhotosFileProvider 路径穿越
    HDGrantRouteBookmark,      // siriactionsd 解析路径 bookmark
    HDGrantRouteLocalStorage,  // LocalStorage fid=<inode>
};

/// 单个文件的元信息。
@interface HDFileInfo : NSObject

@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *path;
@property (nonatomic) BOOL isDirectory;
@property (nonatomic) BOOL isSymlink;
@property (nonatomic) BOOL isExecutable;
@property (nonatomic) unsigned long long size;        // 字节
@property (nonatomic) unsigned long long blocks;      // 512B 块
@property (nonatomic) double modifiedAt;              // unix 时间戳
@property (nonatomic) double createdAt;
@property (nonatomic) unsigned int posixMode;
@property (nonatomic) unsigned int uid;
@property (nonatomic) unsigned int gid;
@property (nonatomic) unsigned long long inode;
@property (nonatomic) unsigned long long itemCount;   // 目录直接子项数，未知为 ULLONG_MAX
@property (nonatomic, copy, nullable) NSString *linkTarget;
@property (nonatomic, copy, nullable) NSString *bundleIdentifier;

- (NSString *)modeString;      // 例如 drwxr-xr-x
- (NSString *)typeDescription;
- (NSDictionary *)dictionaryRepresentation;

@end

/// hotd0g 之上的设备级文件系统。
@interface HDVFS : NSObject

@property (class, readonly, strong) HDVFS *shared;

/// 每一行诊断日志都会回调，UI 的诊断页直接消费。
@property (nonatomic, copy, nullable) void (^logger)(NSString *line);

#pragma mark - 授权

/// 三个可用的根。缺省只列出存在且授权成功的。
- (NSArray<NSString *> *)defaultRoots;

/// 确保 access 到 path：已被缓存覆盖则直接返回；否则按 hotd0g / 父目录顺序尝试。
- (BOOL)ensureAccess:(NSString *)path;
- (BOOL)ensureAccess:(NSString *)path route:(nullable HDGrantRoute *)routeOut;

/// path 是否已被已授权根覆盖（不实际访问磁盘）。
- (BOOL)isCovered:(NSString *)path;
- (NSArray<NSString *> *)grantedRoots;
- (void)resetGrants;

/// 连接状态、系统版本、每条路由的探测结果。
- (NSString *)diagnosticsReport;

#pragma mark - 浏览

- (NSArray<HDFileInfo *> *)listDirectory:(NSString *)path error:(NSError **)error;
- (HDFileInfo *)infoAtPath:(NSString *)path error:(NSError **)error;
- (BOOL)fileExistsAtPath:(NSString *)path;
- (NSArray<HDFileInfo *> *)searchUnder:(NSString *)root
                                 query:(NSString *)query
                            maxResults:(NSUInteger)maxResults
                             maxDepth:(NSUInteger)maxDepth;

#pragma mark - 读写

- (NSData *)readFile:(NSString *)path maxBytes:(NSUInteger)maxBytes error:(NSError **)error;
- (BOOL)writeData:(NSData *)data toPath:(NSString *)path error:(NSError **)error;
- (BOOL)appendData:(NSData *)data toPath:(NSString *)path error:(NSError **)error;

#pragma mark - 操作

- (BOOL)createDirectoryAtPath:(NSString *)path error:(NSError **)error;
- (BOOL)createFileAtPath:(NSString *)path contents:(nullable NSData *)contents error:(NSError **)error;
- (BOOL)removeItemAtPath:(NSString *)path error:(NSError **)error;
- (BOOL)copyItemAtPath:(NSString *)source toPath:(NSString *)destination error:(NSError **)error;
- (BOOL)moveItemAtPath:(NSString *)source toPath:(NSString *)destination error:(NSError **)error;
- (BOOL)renameItemAtPath:(NSString *)path toName:(NSString *)newName error:(NSError **)error;
- (BOOL)setMode:(unsigned int)mode atPath:(NSString *)path error:(NSError **)error;
- (BOOL)setModificationDate:(NSDate *)date atPath:(NSString *)path error:(NSError **)error;

/// 递归统计逻辑大小与占用空间。
- (unsigned long long)logicalSizeOfDirectory:(NSString *)path;
- (unsigned long long)allocatedSizeOfDirectory:(NSString *)path;

@end

NS_ASSUME_NONNULL_END