//
//  HDZip.h
//  Hotd0gFM
//
//  极简 zip 读写（deflate / stored），不依赖第三方库，只依赖系统 libz。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface HDZipEntry : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) unsigned long long size;
@property (nonatomic) unsigned long long compressedSize;
@property (nonatomic) BOOL isDirectory;
@property (nonatomic) unsigned int posixMode;
@end

@interface HDZip : NSObject

/// 把 paths（文件或目录）打包成 zip。relativeTo 用于计算条目名，传 nil 则用父目录。
+ (BOOL)createArchiveAtPath:(NSString *)archivePath
                       paths:(NSArray<NSString *> *)paths
                  relativeTo:(nullable NSString *)baseDir
                       error:(NSError **)error
                    progress:(nullable void (^)(NSString *entryName))progress;

/// 列出条目（仅读中央目录，速度快）。
+ (NSArray<HDZipEntry *> *)listArchiveAtPath:(NSString *)archivePath error:(NSError **)error;

/// 解压到 destination。条目名里的 ../ 会被拒绝。
+ (BOOL)extractArchiveAtPath:(NSString *)archivePath
                toDirectory:(NSString *)destination
                  overwrite:(BOOL)overwrite
                      error:(NSError **)error
                   progress:(nullable void (^)(NSString *entryName, double fraction))progress;

@end

NS_ASSUME_NONNULL_END