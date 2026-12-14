//
//  HDZip.m
//  Hotd0gFM
//

#import "HDZip.h"
#import "HDVFS.h"

#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <string.h>
#import <sys/stat.h>
#import <time.h>
#import <unistd.h>
#import <zlib.h>

@implementation HDZipEntry
@end

#pragma mark - little endian helpers

static void put16(NSMutableData *d, uint16_t v)
{
    uint8_t b[2] = { (uint8_t)(v & 0xff), (uint8_t)((v >> 8) & 0xff) };
    [d appendBytes:b length:2];
}

static void put32(NSMutableData *d, uint32_t v)
{
    uint8_t b[4] = { (uint8_t)(v & 0xff), (uint8_t)((v >> 8) & 0xff),
                     (uint8_t)((v >> 16) & 0xff), (uint8_t)((v >> 24) & 0xff) };
    [d appendBytes:b length:4];
}

static uint16_t get16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }

static uint32_t get32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static void dosTime(time_t t, uint16_t *outTime, uint16_t *outDate)
{
    struct tm tmv;
    localtime_r(&t, &tmv);
    *outTime = (uint16_t)((tmv.tm_hour << 11) | (tmv.tm_min << 5) | (tmv.tm_sec / 2));
    *outDate = (uint16_t)(((tmv.tm_year - 80) << 9) | ((tmv.tm_mon + 1) << 5) | tmv.tm_mday);
}

static BOOL writeAll(int fd, const void *bytes, size_t len)
{
    const uint8_t *p = bytes;
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, p + off, len - off);
        if (n <= 0) return NO;
        off += (size_t)n;
    }
    return YES;
}

#pragma mark - writer

@interface HDZipWriter : NSObject
@property (nonatomic) int fd;
@property (nonatomic) uint64_t offset;
@property (nonatomic) uint32_t count;
@property (nonatomic, strong) NSMutableData *central;
@end

@implementation HDZipWriter
@end

/// 返回 0 表示成功。
static int zipAddEntry(HDZipWriter *w, const char *fsPath, NSString *entryName,
                       unsigned int mode, BOOL isDir)
{
    NSData *nameData = [entryName dataUsingEncoding:NSUTF8StringEncoding];
    if (!nameData.length) return EINVAL;
    if (nameData.length > 0xff00) return ENAMETOOLONG;
    uint16_t nameLen = (uint16_t)nameData.length;

    struct stat st;
    if (lstat(fsPath, &st) != 0) return errno;

    uint16_t dtime = 0, ddate = 0;
    dosTime(st.st_mtime, &dtime, &ddate);

    uint32_t crc = 0;
    uint64_t usize = 0, csize = 0;
    uint16_t method = 0;

    uint64_t localOffset = w.offset;

    // 本地文件头（使用 data descriptor：CRC/大小先留 0，写完数据后补）
    NSMutableData *header = [NSMutableData data];
    put32(header, 0x04034b50);
    put16(header, 20);
    put16(header, 0x0808);            // bit 11 = UTF-8 名, bit 3 = data descriptor
    put16(header, 0);                 // method 占位，稍后回填
    put16(header, dtime);
    put16(header, ddate);
    put32(header, 0);
    put32(header, 0);
    put32(header, 0);
    put16(header, nameLen);
    put16(header, 0);
    [header appendData:nameData];

    if (!writeAll(w.fd, header.bytes, header.length)) return EIO;
    w.offset += header.length;
    uint64_t headerOffset = localOffset;

    if (isDir) {
        // 目录条目：无数据，method store
        method = 0;
        if (lseek(w.fd, (off_t)(headerOffset + 8), SEEK_SET) < 0) return errno;
        uint8_t m[2] = { 0, 0 };
        if (!writeAll(w.fd, m, 2)) return EIO;
        if (lseek(w.fd, (off_t)w.offset, SEEK_SET) < 0) return errno;
    } else {
        int in = open(fsPath, O_RDONLY);
        if (in < 0) return errno;

        uint8_t *inBuf = malloc(128 * 1024);
        uint8_t *outBuf = malloc(128 * 1024);
        z_stream zs;
        memset(&zs, 0, sizeof(zs));
        BOOL deflateOK = deflateInit2(&zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8,
                                      Z_DEFAULT_STRATEGY) == Z_OK;
        method = deflateOK ? 8 : 0;
        if (!deflateOK) {
            free(inBuf);
            free(outBuf);
            close(in);
            return EIO;
        }

        for (;;) {
            ssize_t n = read(in, inBuf, 128 * 1024);
            if (n < 0) {
                int err = errno;
                deflateEnd(&zs);
                free(inBuf); free(outBuf); close(in);
                return err;
            }
            if (n == 0) break;
            crc = (uint32_t)crc32(crc, inBuf, (uInt)n);
            usize += (uint64_t)n;

            zs.next_in = inBuf;
            zs.avail_in = (uInt)n;
            int flush = Z_NO_FLUSH;
            do {
                zs.next_out = outBuf;
                zs.avail_out = 128 * 1024;
                if (deflate(&zs, flush) == Z_STREAM_ERROR) {
                    deflateEnd(&zs);
                    free(inBuf); free(outBuf); close(in);
                    return EIO;
                }
                size_t produced = 128 * 1024 - zs.avail_out;
                if (produced) {
                    if (!writeAll(w.fd, outBuf, produced)) {
                        deflateEnd(&zs);
                        free(inBuf); free(outBuf); close(in);
                        return EIO;
                    }
                    w.offset += produced;
                    csize += produced;
                }
            } while (zs.avail_out == 0);
        }

        for (;;) {
            zs.next_in = NULL;
            zs.avail_in = 0;
            zs.next_out = outBuf;
            zs.avail_out = 128 * 1024;
            int r = deflate(&zs, Z_FINISH);
            size_t produced = 128 * 1024 - zs.avail_out;
            if (produced) {
                if (!writeAll(w.fd, outBuf, produced)) {
                    deflateEnd(&zs);
                    free(inBuf); free(outBuf); close(in);
                    return EIO;
                }
                w.offset += produced;
                csize += produced;
            }
            if (r == Z_STREAM_END) break;
            if (r != Z_OK) {
                deflateEnd(&zs);
                free(inBuf); free(outBuf); close(in);
                return EIO;
            }
        }
        deflateEnd(&zs);
        free(inBuf);
        free(outBuf);
        close(in);

        // 回填 method
        if (lseek(w.fd, (off_t)(headerOffset + 8), SEEK_SET) < 0) return errno;
        uint8_t m[2] = { (uint8_t)(method & 0xff), (uint8_t)((method >> 8) & 0xff) };
        if (!writeAll(w.fd, m, 2)) return EIO;
        if (lseek(w.fd, (off_t)w.offset, SEEK_SET) < 0) return errno;

        // data descriptor
        NSMutableData *desc = [NSMutableData data];
        put32(desc, 0x08074b50);
        put32(desc, crc);
        put32(desc, (uint32_t)MIN(csize, (uint64_t)0xffffffff));
        put32(desc, (uint32_t)MIN(usize, (uint64_t)0xffffffff));
        if (!writeAll(w.fd, desc.bytes, desc.length)) return EIO;
        w.offset += desc.length;
    }

    // 中央目录条目
    NSMutableData *cd = w.central;
    put32(cd, 0x02014b50);
    put16(cd, 0x031E);                // made by unix, version 3.0
    put16(cd, 20);
    put16(cd, 0x0808);
    put16(cd, method);
    put16(cd, dtime);
    put16(cd, ddate);
    put32(cd, crc);
    put32(cd, (uint32_t)MIN(csize, (uint64_t)0xffffffff));
    put32(cd, (uint32_t)MIN(usize, (uint64_t)0xffffffff));
    put16(cd, nameLen);
    put16(cd, 0);                     // extra
    put16(cd, 0);                     // comment
    put16(cd, 0);                     // disk
    put16(cd, 0);                     // internal attrs
    put32(cd, (uint32_t)((mode & 0xffff) << 16));
    put32(cd, (uint32_t)localOffset);
    [cd appendData:nameData];

    w.count += 1;
    return 0;
}

static int zipWalk(HDZipWriter *w, NSString *path, NSString *baseDir, NSString *prefix,
                   void (^progress)(NSString *))
{
    NSString *name = prefix;
    if (!name.length) name = path.lastPathComponent;
    if (!baseDir.length) baseDir = path.stringByDeletingLastPathComponent;

    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) return errno;

    BOOL isDir = S_ISDIR(st.st_mode);
    NSString *entry = isDir ? [name stringByAppendingString:@"/"] : name;

    int err = zipAddEntry(w, path.fileSystemRepresentation, entry, st.st_mode & 07777, isDir);
    if (err) return err;
    if (progress) progress(entry);

    if (!isDir) return 0;

    DIR *d = opendir(path.fileSystemRepresentation);
    if (!d) return errno;
    struct dirent *e;
    while ((e = readdir(d)) != NULL) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        NSString *child = [path stringByAppendingPathComponent:@(e->d_name)];
        NSString *childName = [name stringByAppendingPathComponent:@(e->d_name)];
        int r = zipWalk(w, child, baseDir, childName, progress);
        if (r) { closedir(d); return r; }
    }
    closedir(d);
    return 0;
}

@implementation HDZip

+ (BOOL)createArchiveAtPath:(NSString *)archivePath
                       paths:(NSArray<NSString *> *)paths
                  relativeTo:(NSString *)baseDir
                       error:(NSError **)error
                    progress:(void (^)(NSString *))progress
{
    if (!paths.count) {
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EINVAL
                                            userInfo:@{ NSLocalizedDescriptionKey: @"没有选择任何项目" }];
        return NO;
    }
    NSString *dest = archivePath;
    if (![[HDVFS shared] ensureAccess:[dest stringByDeletingLastPathComponent]]) {
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EPERM
                                            userInfo:@{ NSLocalizedDescriptionKey: @"目标目录不可写" }];
        return NO;
    }

    HDZipWriter *w = [HDZipWriter new];
    w.central = [NSMutableData data];
    w.fd = open(dest.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (w.fd < 0) {
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:errno
                                            userInfo:@{ NSLocalizedDescriptionKey:
                                                            [NSString stringWithFormat:@"无法创建 %@: %s", dest, strerror(errno)] }];
        return NO;
    }

    for (NSString *path in paths) {
        if (![[HDVFS shared] ensureAccess:path]) {
            close(w.fd);
            if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EPERM
                                                userInfo:@{ NSLocalizedDescriptionKey:
                                                                [NSString stringWithFormat:@"无权读取 %@", path] }];
            return NO;
        }
        NSString *name = nil;
        if (baseDir.length && [path hasPrefix:baseDir]) {
            name = [[path substringFromIndex:baseDir.length] stringByTrimmingCharactersInSet:
                    [NSCharacterSet characterSetWithCharactersInString:@"/"]];
        }
        int err = zipWalk(w, path, baseDir, name ?: @"", progress);
        if (err) {
            close(w.fd);
            if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:err
                                                userInfo:@{ NSLocalizedDescriptionKey:
                                                                [NSString stringWithFormat:@"打包 %@ 失败: %s", path, strerror(err)] }];
            return NO;
        }
    }

    uint64_t cdOffset = w.offset;
    if (!writeAll(w.fd, w.central.bytes, w.central.length)) {
        close(w.fd);
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EIO
                                            userInfo:@{ NSLocalizedDescriptionKey: @"写入中央目录失败" }];
        return NO;
    }

    NSMutableData *eocd = [NSMutableData data];
    put32(eocd, 0x06054b50);
    put16(eocd, 0);
    put16(eocd, 0);
    put16(eocd, (uint16_t)MIN(w.count, (uint32_t)0xfffe));
    put16(eocd, (uint16_t)MIN(w.count, (uint32_t)0xfffe));
    put32(eocd, (uint32_t)MIN(w.central.length, (NSUInteger)0xffffffff));
    put32(eocd, (uint32_t)MIN(cdOffset, (uint64_t)0xffffffff));
    put16(eocd, 0);
    BOOL ok = writeAll(w.fd, eocd.bytes, eocd.length);
    fsync(w.fd);
    close(w.fd);
    if (!ok && error) {
        *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EIO
                                 userInfo:@{ NSLocalizedDescriptionKey: @"写入 EOCD 失败" }];
    }
    return ok;
}

+ (NSArray<HDZipEntry *> *)listArchiveAtPath:(NSString *)archivePath error:(NSError **)error
{
    if (![[HDVFS shared] ensureAccess:archivePath]) {
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EPERM
                                            userInfo:@{ NSLocalizedDescriptionKey: @"归档不可读" }];
        return @[];
    }
    int fd = open(archivePath.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) {
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:errno
                                            userInfo:@{ NSLocalizedDescriptionKey: @"无法打开归档" }];
        return @[];
    }
    struct stat st;
    fstat(fd, &st);
    uint64_t fileSize = (uint64_t)st.st_size;

    uint64_t scan = MIN(fileSize, (uint64_t)66560);
    uint8_t *tail = malloc((size_t)scan);
    if (pread(fd, tail, (size_t)scan, (off_t)(fileSize - scan)) < 0) {
        free(tail);
        close(fd);
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EIO
                                            userInfo:@{ NSLocalizedDescriptionKey: @"读取失败" }];
        return @[];
    }
    int64_t eocdPos = -1;
    for (int64_t i = (int64_t)scan - 22; i >= 0; i--) {
        if (get32(tail + i) == 0x06054b50) { eocdPos = i; break; }
    }
    if (eocdPos < 0) {
        free(tail);
        close(fd);
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EINVAL
                                            userInfo:@{ NSLocalizedDescriptionKey: @"不是有效的 zip（找不到 EOCD）" }];
        return @[];
    }
    uint32_t count = get16(tail + eocdPos + 10);
    uint32_t cdSize = get32(tail + eocdPos + 12);
    uint32_t cdOffset = get32(tail + eocdPos + 16);
    free(tail);

    NSMutableData *cd = [NSMutableData dataWithLength:cdSize];
    if (pread(fd, cd.mutableBytes, cdSize, (off_t)cdOffset) < 0) {
        close(fd);
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EIO
                                            userInfo:@{ NSLocalizedDescriptionKey: @"中央目录不可读" }];
        return @[];
    }
    close(fd);

    NSMutableArray<HDZipEntry *> *entries = [NSMutableArray array];
    const uint8_t *p = cd.bytes;
    NSUInteger off = 0;
    for (uint32_t i = 0; i < count && off + 46 <= cd.length; i++) {
        if (get32(p + off) != 0x02014b50) break;
        uint16_t nameLen = get16(p + off + 28);
        uint16_t extraLen = get16(p + off + 30);
        uint16_t commentLen = get16(p + off + 32);
        if (off + 46 + nameLen > cd.length) break;

        HDZipEntry *e = [HDZipEntry new];
        e.compressedSize = get32(p + off + 20);
        e.size = get32(p + off + 24);
        e.posixMode = (get32(p + off + 38) >> 16) & 07777;
        NSString *name = [[NSString alloc] initWithBytes:p + off + 46
                                                 length:nameLen
                                               encoding:NSUTF8StringEncoding];
        if (!name) name = [[NSString alloc] initWithBytes:p + off + 46 length:nameLen
                                                encoding:NSISOLatin1StringEncoding];
        e.name = name ?: @"?";
        e.isDirectory = [e.name hasSuffix:@"/"];
        [entries addObject:e];
        off += 46 + nameLen + extraLen + commentLen;
    }
    return entries;
}

+ (BOOL)extractArchiveAtPath:(NSString *)archivePath
                toDirectory:(NSString *)destination
                  overwrite:(BOOL)overwrite
                      error:(NSError **)error
                   progress:(void (^)(NSString *, double))progress
{
    if (![[HDVFS shared] ensureAccess:archivePath] ||
        ![[HDVFS shared] ensureAccess:destination]) {
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EPERM
                                            userInfo:@{ NSLocalizedDescriptionKey: @"归档或目标目录不可访问" }];
        return NO;
    }

    int fd = open(archivePath.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) {
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:errno
                                            userInfo:@{ NSLocalizedDescriptionKey: @"无法打开归档" }];
        return NO;
    }
    struct stat st;
    fstat(fd, &st);
    uint64_t fileSize = (uint64_t)st.st_size;

    uint64_t scan = MIN(fileSize, (uint64_t)66560);
    uint8_t *tail = malloc((size_t)scan);
    ssize_t got = pread(fd, tail, (size_t)scan, (off_t)(fileSize - scan));
    if (got < 0) {
        free(tail);
        close(fd);
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EIO
                                            userInfo:@{ NSLocalizedDescriptionKey: @"读取失败" }];
        return NO;
    }
    int64_t eocdPos = -1;
    for (int64_t i = (int64_t)scan - 22; i >= 0; i--) {
        if (get32(tail + i) == 0x06054b50) { eocdPos = i; break; }
    }
    if (eocdPos < 0) {
        free(tail);
        close(fd);
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EINVAL
                                            userInfo:@{ NSLocalizedDescriptionKey: @"不是有效的 zip" }];
        return NO;
    }
    uint32_t count = get16(tail + eocdPos + 10);
    uint32_t cdSize = get32(tail + eocdPos + 12);
    uint32_t cdOffset = get32(tail + eocdPos + 16);
    free(tail);

    NSMutableData *cd = [NSMutableData dataWithLength:cdSize];
    if (pread(fd, cd.mutableBytes, cdSize, (off_t)cdOffset) < 0) {
        close(fd);
        if (error) *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EIO
                                            userInfo:@{ NSLocalizedDescriptionKey: @"中央目录不可读" }];
        return NO;
    }

    NSError *mkdirError = nil;
    [[HDVFS shared] createDirectoryAtPath:destination error:&mkdirError];

    const uint8_t *p = cd.bytes;
    NSUInteger off = 0;
    BOOL any = NO;

    for (uint32_t i = 0; i < count && off + 46 <= cd.length; i++) {
        if (get32(p + off) != 0x02014b50) break;
        uint16_t flags = get16(p + off + 8);
        uint16_t method = get16(p + off + 10);
        uint32_t csize = get32(p + off + 20);
        uint32_t usize = get32(p + off + 24);
        uint16_t nameLen = get16(p + off + 28);
        uint16_t extraLen = get16(p + off + 30);
        uint16_t commentLen = get16(p + off + 32);
        uint32_t localOffset = get32(p + off + 42);
        unsigned int mode = (get32(p + off + 38) >> 16) & 07777;
        if (off + 46 + nameLen > cd.length) break;

        NSString *name = [[NSString alloc] initWithBytes:p + off + 46 length:nameLen
                                                encoding:NSUTF8StringEncoding];
        if (!name) name = [[NSString alloc] initWithBytes:p + off + 46 length:nameLen
                                                encoding:NSISOLatin1StringEncoding];
        off += 46 + nameLen + extraLen + commentLen;
        if (!name.length) continue;

        // 拒绝穿越与绝对路径
        NSArray *parts = [name componentsSeparatedByString:@"/"];
        BOOL bad = [name hasPrefix:@"/"] || [name containsString:@"\\"];
        for (NSString *part in parts) {
            if ([part isEqualToString:@".."]) bad = YES;
        }
        if (bad) continue;

        NSString *outPath = [destination stringByAppendingPathComponent:name];
        BOOL isDir = [name hasSuffix:@"/"];

        if (isDir) {
            [[HDVFS shared] createDirectoryAtPath:outPath error:NULL];
            if (mode) [[HDVFS shared] setMode:mode atPath:outPath error:NULL];
            any = YES;
            if (progress) progress(name, (double)(i + 1) / (double)MAX(count, (uint32_t)1));
            continue;
        }

        // 本地文件头
        uint8_t lh[30];
        if (pread(fd, lh, 30, (off_t)localOffset) != 30) break;
        if (get32(lh) != 0x04034b50) break;
        uint16_t lNameLen = get16(lh + 26);
        uint16_t lExtraLen = get16(lh + 28);
        off_t dataOff = (off_t)localOffset + 30 + lNameLen + lExtraLen;

        if (!overwrite && access(outPath.fileSystemRepresentation, F_OK) == 0) {
            if (progress) progress(name, (double)(i + 1) / (double)MAX(count, (uint32_t)1));
            continue;
        }

        // 确保父目录存在
        NSString *parent = outPath.stringByDeletingLastPathComponent;
        [[HDVFS shared] createDirectoryAtPath:parent error:NULL];

        int outFd = open(outPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (outFd < 0) continue;

        BOOL ok = YES;
        if (method == 0) {
            uint8_t *buf = malloc(128 * 1024);
            uint32_t left = csize;
            off_t at = dataOff;
            while (left && ok) {
                uint32_t chunk = MIN(left, (uint32_t)(128 * 1024));
                ssize_t n = pread(fd, buf, chunk, at);
                if (n <= 0) { ok = NO; break; }
                if (!writeAll(outFd, buf, (size_t)n)) ok = NO;
                at += n;
                left -= (uint32_t)n;
            }
            free(buf);
        } else if (method == 8) {
            z_stream zs;
            memset(&zs, 0, sizeof(zs));
            if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) ok = NO;
            uint8_t *inBuf = malloc(128 * 1024);
            uint8_t *outBuf = malloc(256 * 1024);
            uint32_t left = csize;
            off_t at = dataOff;
            while (ok && left) {
                uint32_t chunk = MIN(left, (uint32_t)(128 * 1024));
                ssize_t n = pread(fd, inBuf, chunk, at);
                if (n <= 0) { ok = NO; break; }
                at += n;
                left -= (uint32_t)n;
                zs.next_in = inBuf;
                zs.avail_in = (uInt)n;
                while (ok && zs.avail_in > 0) {
                    zs.next_out = outBuf;
                    zs.avail_out = 256 * 1024;
                    int r = inflate(&zs, Z_NO_FLUSH);
                    if (r != Z_OK && r != Z_STREAM_END) { ok = NO; break; }
                    size_t produced = 256 * 1024 - zs.avail_out;
                    if (produced && !writeAll(outFd, outBuf, produced)) ok = NO;
                    if (r == Z_STREAM_END) { zs.avail_in = 0; break; }
                }
            }
            inflateEnd(&zs);
            free(inBuf);
            free(outBuf);
        } else {
            ok = NO; // 不支持的压缩方法（zip64 / bzip2 等）
        }
        close(outFd);
        if (ok && mode) {
            [[HDVFS shared] setMode:mode atPath:outPath error:NULL];
        }
        if (ok) {
            any = YES;
            if (progress) progress(name, (double)(i + 1) / (double)MAX(count, (uint32_t)1));
        }
        (void)flags;
        (void)usize;
    }

    close(fd);
    if (!any && error) {
        *error = [NSError errorWithDomain:@"com.hotd0gfm.zip" code:EINVAL
                                 userInfo:@{ NSLocalizedDescriptionKey: @"没有解出任何条目（格式不支持或全部被拒绝）" }];
        return NO;
    }
    return YES;
}

@end