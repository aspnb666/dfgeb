//
//  HDVFS.m
//  Hotd0gFM
//

#import "HDVFS.h"
#import "Hotd0gShim.h"

#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <limits.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <unistd.h>

NSString *const HDVFSErrorDomain = @"com.hotd0gfm.vfs";

#pragma mark - helpers

static NSString *HDPath(NSString *path)
{
    if (!path) return @"";
    NSString *p = [path stringByStandardizingPath];
    if ([p isEqualToString:@"/var"]) return @"/private/var";
    if ([p hasPrefix:@"/var/"]) return [@"/private" stringByAppendingString:p];
    return p;
}

static BOOL HDPathUnder(NSString *path, NSString *root)
{
    if (!path.length || !root.length) return NO;
    if ([path isEqualToString:root]) return YES;
    NSString *prefix = [root hasSuffix:@"/"] ? root : [root stringByAppendingString:@"/"];
    return [path hasPrefix:prefix];
}

static NSError *HDError(int code, NSString *fmt, ...)
{
    va_list args;
    va_start(args, fmt);
    NSString *message = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    return [NSError errorWithDomain:HDVFSErrorDomain code:code
                           userInfo:@{ NSLocalizedDescriptionKey: message ?: @"unknown" }];
}

static NSError *HDPosixError(NSString *path, int err)
{
    return HDError(err ? err : EIO, @"%@ 失败：%s (errno=%d)", path, strerror(err), err);
}

/// 目录真的可以枚举，或者文件真的可以打开，才算授权成功。
static BOOL HDProbePath(NSString *path)
{
    const char *c = path.fileSystemRepresentation;
    struct stat st;
    if (lstat(c, &st) != 0) return NO;

    if (S_ISDIR(st.st_mode)) {
        int fd = open(c, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (fd < 0) return NO;
        DIR *d = fdopendir(fd);
        if (d) {
            struct dirent *e = readdir(d);
            (void)e;
            closedir(d);
        } else {
            close(fd);
        }
        return YES;
    }

    int fd = open(c, O_RDONLY);
    if (fd >= 0) {
        close(fd);
        return YES;
    }
    if (errno == EACCES || errno == EPERM) {
        // 没有读取权限的文件（例如 root:wheel 0600）依旧算作可管理，
        // 只要父目录能枚举即可。
        NSString *parent = [path stringByDeletingLastPathComponent];
        int dfd = open(parent.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (dfd >= 0) {
            close(dfd);
            return YES;
        }
    }
    return NO;
}

static BOOL HDWriteProbe(NSString *path)
{
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0) return NO;
    if (S_ISDIR(st.st_mode)) return access(path.fileSystemRepresentation, W_OK) == 0;
    return access(path.fileSystemRepresentation, W_OK) == 0;
}

static NSString *HDModeString(unsigned int mode, BOOL isDir, BOOL isLink)
{
    char s[11];
    s[0] = isLink ? 'l' : (isDir ? 'd' : '-');
    const char *rwx = "rwxrwxrwx";
    for (int i = 0; i < 9; i++) {
        s[i + 1] = (mode & (1 << (8 - i))) ? rwx[i] : '-';
    }
    s[10] = 0;
    // setuid / setgid / sticky
    if (mode & S_ISUID) s[3] = (s[3] == 'x') ? 's' : 'S';
    if (mode & S_ISGID) s[6] = (s[6] == 'x') ? 's' : 'S';
    if (mode & S_ISVTX) s[9] = (s[9] == 'x') ? 't' : 'T';
    return @(s);
}



/// 递归删除，不使用 NSFileManager（避免它自作主张走 XPC / 拒绝某些容器路径）。
static int HDRemoveTree(const char *path)
{
    struct stat st;
    if (lstat(path, &st) != 0) return errno;

    if (!S_ISDIR(st.st_mode)) {
        if (unlink(path) != 0) return errno;
        return 0;
    }

    int fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd >= 0) {
        DIR *d = fdopendir(fd);
        if (d) {
            struct dirent *e;
            int saved = 0;
            while ((e = readdir(d)) != NULL) {
                if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
                struct stat cst;
                if (fstatat(dirfd(d), e->d_name, &cst, AT_SYMLINK_NOFOLLOW) != 0) continue;
                if (S_ISDIR(cst.st_mode)) {
                    char *sub = NULL;
                    if (asprintf(&sub, "%s/%s", path, e->d_name) < 0) continue;
                    int r = HDRemoveTree(sub);
                    free(sub);
                    if (r && !saved) saved = r;
                } else {
                    if (unlinkat(dirfd(d), e->d_name, 0) != 0 && !saved) saved = errno;
                }
            }
            closedir(d);
            if (saved) return saved;
        } else {
            close(fd);
        }
    }

    if (rmdir(path) != 0) return errno;
    return 0;
}

static int HDCopyTree(const char *src, const char *dst)
{
    struct stat st;
    if (lstat(src, &st) != 0) return errno;

    if (S_ISLNK(st.st_mode)) {
        char buf[PATH_MAX];
        ssize_t n = readlink(src, buf, sizeof(buf) - 1);
        if (n < 0) return errno;
        buf[n] = 0;
        unlink(dst);
        if (symlink(buf, dst) != 0) return errno;
        return 0;
    }

    if (S_ISDIR(st.st_mode)) {
        if (mkdir(dst, st.st_mode & 07777) != 0 && errno != EEXIST) return errno;
        DIR *d = opendir(src);
        if (!d) return errno;
        struct dirent *e;
        int saved = 0;
        while ((e = readdir(d)) != NULL) {
            if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
            char *s = NULL, *t = NULL;
            if (asprintf(&s, "%s/%s", src, e->d_name) < 0) continue;
            if (asprintf(&t, "%s/%s", dst, e->d_name) < 0) { free(s); continue; }
            int r = HDCopyTree(s, t);
            free(s); free(t);
            if (r && !saved) saved = r;
        }
        closedir(d);
        chmod(dst, st.st_mode & 07777);
        return saved;
    }

    int in = open(src, O_RDONLY);
    if (in < 0) return errno;
    int out = open(dst, O_WRONLY | O_CREAT | O_TRUNC, st.st_mode & 07777);
    if (out < 0) {
        int err = errno;
        close(in);
        return err;
    }
    char *buf = malloc(256 * 1024);
    if (!buf) { close(in); close(out); return ENOMEM; }
    int result = 0;
    ssize_t n;
    while ((n = read(in, buf, 256 * 1024)) > 0) {
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(out, buf + off, (size_t)(n - off));
            if (w <= 0) { result = errno ? errno : EIO; break; }
            off += w;
        }
        if (result) break;
    }
    if (n < 0 && !result) result = errno;
    free(buf);
    close(in);
    if (fsync(out) != 0 && !result) result = errno;
    close(out);
    if (!result) {
        struct timeval tv[2];
        tv[0].tv_sec = st.st_atimespec.tv_sec;
        tv[0].tv_usec = (__darwin_suseconds_t)(st.st_atimespec.tv_nsec / 1000);
        tv[1].tv_sec = st.st_mtimespec.tv_sec;
        tv[1].tv_usec = (__darwin_suseconds_t)(st.st_mtimespec.tv_nsec / 1000);
        utimes(dst, tv);
    }
    return result;
}

#pragma mark - HDFileInfo

@implementation HDFileInfo

- (NSString *)modeString
{
    return HDModeString(self.posixMode, self.isDirectory, self.isSymlink);
}

- (NSString *)typeDescription
{
    if (self.isSymlink) return @"符号链接";
    if (self.isDirectory) return @"文件夹";
    NSString *ext = self.name.pathExtension.lowercaseString;
    if (!ext.length) return @"文件";
    static NSDictionary *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @{
            @"txt": @"文本", @"md": @"Markdown", @"json": @"JSON", @"plist": @"Plist",
            @"xml": @"XML", @"html": @"HTML", @"htm": @"HTML", @"css": @"CSS",
            @"js": @"JavaScript", @"ts": @"TypeScript", @"swift": @"Swift",
            @"m": @"Objective-C", @"mm": @"Objective-C++", @"h": @"头文件",
            @"c": @"C 源码", @"cpp": @"C++ 源码", @"py": @"Python", @"sh": @"Shell",
            @"png": @"PNG 图片", @"jpg": @"JPEG 图片", @"jpeg": @"JPEG 图片",
            @"heic": @"HEIC 图片", @"gif": @"GIF 图片", @"webp": @"WebP 图片",
            @"mp4": @"视频", @"mov": @"视频", @"m4v": @"视频",
            @"mp3": @"音频", @"m4a": @"音频", @"wav": @"音频", @"caf": @"音频",
            @"zip": @"Zip 归档", @"ipa": @"iOS 应用包", @"deb": @"Debian 包",
            @"dylib": @"动态库", @"framework": @"Framework", @"app": @"应用包",
            @"db": @"SQLite 数据库", @"sqlite": @"SQLite 数据库",
            @"log": @"日志", @"pdf": @"PDF 文档", @"ttf": @"字体", @"otf": @"字体",
        };
    });
    NSString *n = names[ext];
    return n ?: [NSString stringWithFormat:@"%@ 文件", ext.uppercaseString];
}

- (NSDictionary *)dictionaryRepresentation
{
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"name"] = self.name ?: @"";
    d[@"path"] = self.path ?: @"";
    d[@"isDirectory"] = @(self.isDirectory);
    d[@"isSymlink"] = @(self.isSymlink);
    d[@"size"] = @(self.size);
    d[@"modifiedAt"] = @(self.modifiedAt);
    d[@"mode"] = [self modeString];
    d[@"type"] = [self typeDescription];
    if (self.linkTarget.length) d[@"linkTarget"] = self.linkTarget;
    if (self.bundleIdentifier.length) d[@"bundleIdentifier"] = self.bundleIdentifier;
    return d;
}

@end

#pragma mark - HDVFS

@interface HDVFS ()
{
    NSMutableArray<NSString *> *_roots;
    NSRecursiveLock *_lock;
    NSMutableArray<NSString *> *_log;
    NSMutableDictionary<NSString *, NSNumber *> *_failed;
}

- (void)appendLog:(NSString *)line;
- (NSString *)routeName:(HDGrantRoute)route;
- (HDGrantRoute)grantPath:(NSString *)path;
- (unsigned long long)sizeOfDirectory:(NSString *)path allocated:(BOOL)allocated;

@end

@implementation HDVFS

+ (HDVFS *)shared
{
    static HDVFS *vfs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ vfs = [HDVFS new]; });
    return vfs;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _roots = [NSMutableArray array];
        _lock = [NSRecursiveLock new];
        _log = [NSMutableArray array];
        _failed = [NSMutableDictionary dictionary];
        __weak HDVFS *weakSelf = self;
        hd_set_logger(^(NSString *line) {
            NSString *copy = [line copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                [weakSelf appendLog:copy];
            });
        });
    }
    return self;
}

- (void)appendLog:(NSString *)line
{
    [_lock lock];
    [_log addObject:line ?: @""];
    if (_log.count > 4000) [_log removeObjectsInRange:NSMakeRange(0, _log.count - 4000)];
    [_lock unlock];
    void (^logger)(NSString *) = self.logger;
    if (logger) logger(line);
}

- (NSString *)diagnosticsReport
{
    NSMutableString *s = [NSMutableString string];
    NSDictionary *ident = hd_identity();
    [s appendString:@"== 设备 ==\n"];
    for (NSString *k in @[@"machine", @"os", @"build", @"bundleID", @"pid", @"uid"])
        [s appendFormat:@"%@: %@\n", k, ident[k] ?: @"?"];

    [s appendString:@"\n== XPC ==\n"];
    NSDictionary *conn = hd_connect();
    for (NSString *k in @[@"ok", @"protocolReal", @"control", @"error"])
        if (conn[k]) [s appendFormat:@"%@: %@\n", k, conn[k]];

    [s appendString:@"\n== 已授权根 ==\n"];
    NSArray<NSString *> *roots = [self grantedRoots];
    if (!roots.count) [s appendString:@"（无）\n"];
    for (NSString *r in roots) {
        [s appendFormat:@"%@  可写=%@\n", r, HDWriteProbe(r) ? @"是" : @"否"];
    }

    [s appendString:@"\n== 路由探测 ==\n"];
    NSArray *probes = @[
        @"/private/var/mobile/Containers",
        @"/private/var/mobile/Media",
        @"/private/var/mobile/Library",
        @"/private/var/mobile/Containers/Data/Application",
    ];
    for (NSString *p in probes) {
        HDGrantRoute route = HDGrantRouteNone;
        BOOL ok = [self ensureAccess:p route:&route];
        [s appendFormat:@"%@ -> %@ (%@)\n", p, ok ? @"可访问" : @"失败",
                    [self routeName:route]];
    }

    [s appendString:@"\n== 日志尾 ==\n"];
    [_lock lock];
    NSUInteger start = _log.count > 60 ? _log.count - 60 : 0;
    for (NSUInteger i = start; i < _log.count; i++) [s appendFormat:@"%@\n", _log[i]];
    [_lock unlock];
    return s;
}

- (NSString *)routeName:(HDGrantRoute)route
{
    switch (route) {
        case HDGrantRouteCached: return @"缓存";
        case HDGrantRoutePhotos: return @"hotd0g/photos 穿越";
        case HDGrantRouteBookmark: return @"hotd0g/bookmark";
        case HDGrantRouteLocalStorage: return @"LocalStorage fid";
        default: return @"无";
    }
}

#pragma mark 授权

- (NSArray<NSString *> *)defaultRoots
{
    return @[
        @"/private/var/mobile/Containers",
        @"/private/var/mobile/Containers/Data/Application",
        @"/private/var/mobile/Media",
        @"/private/var/mobile/Library",
        @"/private/var/mobile",
    ];
}

- (NSArray<NSString *> *)grantedRoots
{
    [_lock lock];
    NSArray *copy = [_roots copy];
    [_lock unlock];
    return copy;
}

- (void)resetGrants
{
    [_lock lock];
    [_roots removeAllObjects];
    [_failed removeAllObjects];
    [_lock unlock];
    [self appendLog:@"已清空授权缓存（进程内的 sandbox extension 仍然有效）"];
}

- (BOOL)isCovered:(NSString *)path
{
    NSString *canonical = HDPath(path);
    [_lock lock];
    BOOL covered = NO;
    for (NSString *root in _roots) {
        if (HDPathUnder(canonical, root)) { covered = YES; break; }
    }
    [_lock unlock];
    return covered;
}

- (HDGrantRoute)grantPath:(NSString *)path
{
    NSString *canonical = HDPath(path);
    struct stat st;
    BOOL exists = lstat(canonical.fileSystemRepresentation, &st) == 0;

    // 1. PhotosFileProvider 路径穿越：Containers 与 Media 一次授权整棵子树。
    if ([canonical hasPrefix:@"/private/var/mobile/Containers"] ||
        [canonical hasPrefix:@"/private/var/mobile/Media"]) {
        NSDictionary *r = hd_photos_grant(canonical);
        if ([r[@"ok"] boolValue] && HDProbePath(canonical)) {
            [self appendLog:[NSString stringWithFormat:@"grant ✓ photos %@", canonical]];
            return HDGrantRoutePhotos;
        }
        [self appendLog:[NSString stringWithFormat:@"grant ✗ photos %@ %@", canonical,
                         r[@"error"] ?: r[@"detail"] ?: @""]];
    }

    // 2. siriactionsd 解析路径 bookmark（要求路径本身可 lstat）。
    if (exists) {
        NSDictionary *r = hd_grant(canonical);
        if ([r[@"ok"] boolValue] && HDProbePath(canonical)) {
            [self appendLog:[NSString stringWithFormat:@"grant ✓ bookmark %@ token=%@",
                             canonical, r[@"tokenClass"] ?: @"?"]];
            return HDGrantRouteBookmark;
        }
        [self appendLog:[NSString stringWithFormat:@"grant ✗ bookmark %@ %@", canonical,
                         r[@"error"] ?: @"?"]];
    }

    // 3. LocalStorage fid=<inode>：无法 stat 的路径走 inode 反查。
    NSDictionary *fid = hd_fid_grant(canonical);
    if ([fid[@"ok"] boolValue] && HDProbePath(canonical)) {
        [self appendLog:[NSString stringWithFormat:@"grant ✓ fid %@ ino=%@", canonical, fid[@"ino"] ?: @"?"]];
        return HDGrantRouteLocalStorage;
    }
    [self appendLog:[NSString stringWithFormat:@"grant ✗ fid %@ %@", canonical,
                     fid[@"detail"] ?: @"?"]];

    return HDGrantRouteNone;
}

- (BOOL)ensureAccess:(NSString *)path
{
    return [self ensureAccess:path route:NULL];
}

- (BOOL)ensureAccess:(NSString *)path route:(HDGrantRoute *)routeOut
{
    if (!path.length) return NO;
    NSString *canonical = HDPath(path);

    [_lock lock];
    if ([self isCovered:canonical] && HDProbePath(canonical)) {
        [_lock unlock];
        if (routeOut) *routeOut = HDGrantRouteCached;
        return YES;
    }
    // 45 秒内不再重复请求同一个失败路径，避免不可读目录反复走 8 秒 XPC 超时。
    NSNumber *failedAt = _failed[canonical];
    if (failedAt && (CFAbsoluteTimeGetCurrent() - failedAt.doubleValue) < 45.0) {
        [_lock unlock];
        return NO;
    }
    [_lock unlock];

    // 由深到浅尝试：目标自身、再逐级父目录（最多 5 层）。
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSString *cursor = canonical;
    for (int i = 0; i < 6 && cursor.length > 1; i++) {
        [candidates addObject:cursor];
        cursor = [cursor stringByDeletingLastPathComponent];
    }

    for (NSString *candidate in candidates) {
        HDGrantRoute route = [self grantPath:candidate];
        if (route != HDGrantRouteNone) {
            [_lock lock];
            BOOL known = NO;
            for (NSString *r in _roots) if ([r isEqualToString:candidate]) known = YES;
            if (!known) [_roots addObject:candidate];
            [_lock unlock];
            if (HDProbePath(canonical)) {
                [_lock lock];
                [_failed removeObjectForKey:canonical];
                [_lock unlock];
                if (routeOut) *routeOut = route;
                return YES;
            }
        }
    }
    [_lock lock];
    _failed[canonical] = @(CFAbsoluteTimeGetCurrent());
    [_lock unlock];
    return NO;
}

#pragma mark 浏览

- (BOOL)fileExistsAtPath:(NSString *)path
{
    struct stat st;
    return lstat(HDPath(path).fileSystemRepresentation, &st) == 0;
}

- (HDFileInfo *)infoAtPath:(NSString *)path error:(NSError **)error
{
    NSString *canonical = HDPath(path);
    if (![self ensureAccess:canonical]) {
        if (error) *error = HDError(EPERM, @"没有访问 %@ 的权限（三条 hotd0g 路由均失败）", canonical);
        return nil;
    }
    struct stat st;
    if (lstat(canonical.fileSystemRepresentation, &st) != 0) {
        if (error) *error = HDPosixError(canonical, errno);
        return nil;
    }
    HDFileInfo *info = [HDFileInfo new];
    info.name = canonical.lastPathComponent;
    info.path = canonical;
    info.isDirectory = S_ISDIR(st.st_mode);
    info.isSymlink = S_ISLNK(st.st_mode);
    info.isExecutable = (st.st_mode & S_IXUSR) != 0;
    info.size = (unsigned long long)st.st_size;
    info.blocks = (unsigned long long)st.st_blocks;
    info.modifiedAt = (double)st.st_mtimespec.tv_sec + st.st_mtimespec.tv_nsec / 1e9;
    info.createdAt = (double)st.st_birthtimespec.tv_sec + st.st_birthtimespec.tv_nsec / 1e9;
    info.posixMode = st.st_mode & 07777;
    info.uid = st.st_uid;
    info.gid = st.st_gid;
    info.inode = (unsigned long long)st.st_ino;
    info.itemCount = ULLONG_MAX;

    if (info.isSymlink) {
        char buf[PATH_MAX];
        ssize_t n = readlink(canonical.fileSystemRepresentation, buf, sizeof(buf) - 1);
        if (n > 0) { buf[n] = 0; info.linkTarget = @(buf); }
    }
    return info;
}

- (NSArray<HDFileInfo *> *)listDirectory:(NSString *)path error:(NSError **)error
{
    NSString *canonical = HDPath(path);
    if (![self ensureAccess:canonical]) {
        if (error) *error = HDError(EPERM, @"没有访问 %@ 的权限", canonical);
        return @[];
    }

    int fd = open(canonical.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) {
        if (error) *error = HDPosixError(canonical, errno);
        return @[];
    }
    DIR *dir = fdopendir(fd);
    if (!dir) {
        int err = errno;
        close(fd);
        if (error) *error = HDPosixError(canonical, err);
        return @[];
    }

    NSMutableArray<HDFileInfo *> *items = [NSMutableArray array];
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        struct stat st;
        if (fstatat(dirfd(dir), entry->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) continue;

        HDFileInfo *info = [HDFileInfo new];
        info.name = @(entry->d_name);
        info.path = [canonical stringByAppendingPathComponent:info.name];
        info.isDirectory = S_ISDIR(st.st_mode);
        info.isSymlink = S_ISLNK(st.st_mode);
        info.isExecutable = (st.st_mode & S_IXUSR) != 0;
        info.size = (unsigned long long)st.st_size;
        info.blocks = (unsigned long long)st.st_blocks;
        info.modifiedAt = (double)st.st_mtimespec.tv_sec + st.st_mtimespec.tv_nsec / 1e9;
        info.createdAt = (double)st.st_birthtimespec.tv_sec + st.st_birthtimespec.tv_nsec / 1e9;
        info.posixMode = st.st_mode & 07777;
        info.uid = st.st_uid;
        info.gid = st.st_gid;
        info.inode = (unsigned long long)st.st_ino;
        info.itemCount = ULLONG_MAX;
        [items addObject:info];
    }
    closedir(dir);

    // 容器 UUID 目录 -> bundle id（App Data 视图用）。
    BOOL underAppContainers = HDPathUnder(canonical, @"/private/var/mobile/Containers/Data/Application");
    for (HDFileInfo *info in items) {
        if (info.isSymlink) {
            char buf[PATH_MAX];
            ssize_t n = readlink(info.path.fileSystemRepresentation, buf, sizeof(buf) - 1);
            if (n > 0) { buf[n] = 0; info.linkTarget = @(buf); }
        }
        if (underAppContainers && info.isDirectory) {
            NSString *meta = [info.path stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
            NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:meta];
            NSString *ident = plist[@"MCMMetadataIdentifier"];
            if ([ident isKindOfClass:[NSString class]]) info.bundleIdentifier = ident;
        }
    }

    [items sortUsingComparator:^NSComparisonResult(HDFileInfo *a, HDFileInfo *b) {
        if (a.isDirectory != b.isDirectory) return a.isDirectory ? NSOrderedAscending : NSOrderedDescending;
        return [a.name localizedStandardCompare:b.name];
    }];
    return items;
}

- (NSArray<HDFileInfo *> *)searchUnder:(NSString *)root
                                 query:(NSString *)query
                            maxResults:(NSUInteger)maxResults
                             maxDepth:(NSUInteger)maxDepth
{
    if (!query.length) return @[];
    NSString *start = HDPath(root);
    if (![self ensureAccess:start]) return @[];

    NSMutableArray<HDFileInfo *> *results = [NSMutableArray array];
    NSMutableArray<NSArray *> *queue = [NSMutableArray arrayWithObject:@[start, @0]];
    NSUInteger cursor = 0;
    NSString *needle = query.lowercaseString;

    while (cursor < queue.count && results.count < maxResults) {
        NSArray *node = queue[cursor++];
        NSString *dirPath = node[0];
        NSUInteger depth = [node[1] unsignedIntegerValue];
        NSArray<HDFileInfo *> *entries = [self listDirectory:dirPath error:NULL];
        for (HDFileInfo *e in entries) {
            if ([e.name.lowercaseString containsString:needle]) {
                [results addObject:e];
                if (results.count >= maxResults) break;
            }
            if (e.isDirectory && !e.isSymlink && depth < maxDepth)
                [queue addObject:@[e.path, @(depth + 1)]];
        }
    }
    return results;
}

#pragma mark 读写

- (NSData *)readFile:(NSString *)path maxBytes:(NSUInteger)maxBytes error:(NSError **)error
{
    NSString *canonical = HDPath(path);
    if (![self ensureAccess:canonical]) {
        if (error) *error = HDError(EPERM, @"没有访问 %@ 的权限", canonical);
        return nil;
    }
    int fd = open(canonical.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) {
        if (error) *error = HDPosixError(canonical, errno);
        return nil;
    }
    struct stat st;
    if (fstat(fd, &st) != 0) {
        int err = errno;
        close(fd);
        if (error) *error = HDPosixError(canonical, err);
        return nil;
    }
    unsigned long long total = (unsigned long long)st.st_size;
    if (maxBytes && total > maxBytes) total = maxBytes;

    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)total];
    uint8_t *buf = data.mutableBytes;
    unsigned long long readTotal = 0;
    while (readTotal < total) {
        ssize_t n = pread(fd, buf + readTotal, (size_t)(total - readTotal), (off_t)readTotal);
        if (n <= 0) break;
        readTotal += (unsigned long long)n;
    }
    close(fd);
    [data setLength:(NSUInteger)readTotal];
    return data;
}

- (BOOL)writeData:(NSData *)data toPath:(NSString *)path error:(NSError **)error
{
    NSString *canonical = HDPath(path);
    if (![self ensureAccess:canonical]) {
        if (error) *error = HDError(EPERM, @"没有写入 %@ 的权限", canonical);
        return NO;
    }
    int fd = open(canonical.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) {
        if (error) *error = HDPosixError(canonical, errno);
        return NO;
    }
    const uint8_t *bytes = data.bytes;
    NSUInteger off = 0;
    while (off < data.length) {
        ssize_t n = write(fd, bytes + off, data.length - off);
        if (n <= 0) {
            int err = errno ? errno : EIO;
            close(fd);
            if (error) *error = HDPosixError(canonical, err);
            return NO;
        }
        off += (NSUInteger)n;
    }
    fsync(fd);
    close(fd);
    return YES;
}

- (BOOL)appendData:(NSData *)data toPath:(NSString *)path error:(NSError **)error
{
    NSString *canonical = HDPath(path);
    if (![self ensureAccess:canonical]) {
        if (error) *error = HDError(EPERM, @"没有写入 %@ 的权限", canonical);
        return NO;
    }
    int fd = open(canonical.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) {
        if (error) *error = HDPosixError(canonical, errno);
        return NO;
    }
    ssize_t n = write(fd, data.bytes, data.length);
    int err = n < 0 ? errno : 0;
    close(fd);
    if (err) {
        if (error) *error = HDPosixError(canonical, err);
        return NO;
    }
    return YES;
}

#pragma mark 操作

- (BOOL)createDirectoryAtPath:(NSString *)path error:(NSError **)error
{
    NSString *canonical = HDPath(path);
    if (![self ensureAccess:canonical]) {
        if (error) *error = HDError(EPERM, @"没有在 %@ 创建的权限", canonical);
        return NO;
    }
    if (mkdir(canonical.fileSystemRepresentation, 0755) != 0) {
        if (error) *error = HDPosixError(canonical, errno);
        return NO;
    }
    return YES;
}

- (BOOL)createFileAtPath:(NSString *)path contents:(NSData *)contents error:(NSError **)error
{
    if (![self ensureAccess:path]) {
        if (error) *error = HDError(EPERM, @"没有在 %@ 创建的权限", path);
        return NO;
    }
    return [self writeData:contents ?: [NSData data] toPath:path error:error];
}

- (BOOL)removeItemAtPath:(NSString *)path error:(NSError **)error
{
    NSString *canonical = HDPath(path);
    if (![self ensureAccess:[canonical stringByDeletingLastPathComponent]]) {
        if (error) *error = HDError(EPERM, @"没有删除 %@ 的权限", canonical);
        return NO;
    }
    int err = HDRemoveTree(canonical.fileSystemRepresentation);
    if (err) {
        if (error) *error = HDPosixError(canonical, err);
        return NO;
    }
    return YES;
}

- (BOOL)copyItemAtPath:(NSString *)source toPath:(NSString *)destination error:(NSError **)error
{
    NSString *src = HDPath(source);
    NSString *dst = HDPath(destination);
    if (![self ensureAccess:src]) {
        if (error) *error = HDError(EPERM, @"没有读取 %@ 的权限", src);
        return NO;
    }
    if (![self ensureAccess:[dst stringByDeletingLastPathComponent]]) {
        if (error) *error = HDError(EPERM, @"没有写入 %@ 的权限", dst);
        return NO;
    }
    int err = HDCopyTree(src.fileSystemRepresentation, dst.fileSystemRepresentation);
    if (err) {
        if (error) *error = HDPosixError(dst, err);
        return NO;
    }
    return YES;
}

- (BOOL)moveItemAtPath:(NSString *)source toPath:(NSString *)destination error:(NSError **)error
{
    NSString *src = HDPath(source);
    NSString *dst = HDPath(destination);
    if (![self ensureAccess:src] || ![self ensureAccess:[dst stringByDeletingLastPathComponent]]) {
        if (error) *error = HDError(EPERM, @"移动 %@ 的权限不足", src);
        return NO;
    }
    if (rename(src.fileSystemRepresentation, dst.fileSystemRepresentation) == 0) return YES;
    if (errno != EXDEV) {
        if (error) *error = HDPosixError(dst, errno);
        return NO;
    }
    NSError *copyError = nil;
    if (![self copyItemAtPath:src toPath:dst error:&copyError]) {
        if (error) *error = copyError;
        return NO;
    }
    return [self removeItemAtPath:src error:error];
}

- (BOOL)renameItemAtPath:(NSString *)path toName:(NSString *)newName error:(NSError **)error
{
    if (!newName.length || [newName containsString:@"/"]) {
        if (error) *error = HDError(EINVAL, @"非法名称：%@", newName);
        return NO;
    }
    NSString *src = HDPath(path);
    NSString *dst = [[src stringByDeletingLastPathComponent] stringByAppendingPathComponent:newName];
    return [self moveItemAtPath:src toPath:dst error:error];
}

- (BOOL)setMode:(unsigned int)mode atPath:(NSString *)path error:(NSError **)error
{
    NSString *canonical = HDPath(path);
    if (![self ensureAccess:canonical]) {
        if (error) *error = HDError(EPERM, @"没有修改 %@ 权限的权限", canonical);
        return NO;
    }
    if (chmod(canonical.fileSystemRepresentation, mode & 07777) != 0) {
        if (error) *error = HDPosixError(canonical, errno);
        return NO;
    }
    return YES;
}

- (BOOL)setModificationDate:(NSDate *)date atPath:(NSString *)path error:(NSError **)error
{
    NSString *canonical = HDPath(path);
    if (![self ensureAccess:canonical]) {
        if (error) *error = HDError(EPERM, @"没有修改 %@ 的权限", canonical);
        return NO;
    }
    struct timeval tv[2];
    tv[0].tv_sec = (time_t)date.timeIntervalSince1970;
    tv[0].tv_usec = 0;
    tv[1] = tv[0];
    if (utimes(canonical.fileSystemRepresentation, tv) != 0) {
        if (error) *error = HDPosixError(canonical, errno);
        return NO;
    }
    return YES;
}

#pragma mark 统计

- (unsigned long long)sizeOfDirectory:(NSString *)path allocated:(BOOL)allocated
{
    NSString *start = HDPath(path);
    if (![self ensureAccess:start]) return 0;

    unsigned long long total = 0;
    NSMutableArray<NSString *> *stack = [NSMutableArray arrayWithObject:start];
    while (stack.count) {
        NSString *dir = [stack lastObject];
        [stack removeLastObject];
        int fd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (fd < 0) continue;
        DIR *d = fdopendir(fd);
        if (!d) { close(fd); continue; }
        struct dirent *e;
        while ((e = readdir(d)) != NULL) {
            if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
            struct stat st;
            if (fstatat(dirfd(d), e->d_name, &st, AT_SYMLINK_NOFOLLOW) != 0) continue;
            if (S_ISDIR(st.st_mode)) {
                [stack addObject:[dir stringByAppendingPathComponent:@(e->d_name)]];
            } else if (S_ISREG(st.st_mode)) {
                total += allocated ? (unsigned long long)st.st_blocks * 512ULL
                                   : (unsigned long long)st.st_size;
            }
        }
        closedir(d);
    }
    return total;
}

- (unsigned long long)logicalSizeOfDirectory:(NSString *)path
{
    return [self sizeOfDirectory:path allocated:NO];
}

- (unsigned long long)allocatedSizeOfDirectory:(NSString *)path
{
    return [self sizeOfDirectory:path allocated:YES];
}

@end