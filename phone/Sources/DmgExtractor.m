// Streaming read-only macOS .dmg extractor (UDIF koly/mish + Raw/GPT + HFS+ Catalog & Extents B-Tree).
// Supports UDZO (zlib), UDBZ (bzip2), ULFO (LZFSE), ULMO (LZMA), UDRO (raw) without decompressing full image to disk.
#import <Foundation/Foundation.h>
#include <zlib.h>
#include <bzlib.h>
#include <compression.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdio.h>
#include <string.h>

static BOOL DFail(NSError **e, NSString *s) {
    if (e) *e = [NSError errorWithDomain:@"DMGExtractor" code:1 userInfo:@{NSLocalizedDescriptionKey: s}];
    return NO;
}
static uint16_t D16(const uint8_t *p) { return (uint16_t)p[0] << 8 | p[1]; }
static uint32_t D32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
static uint64_t D64(const uint8_t *p) { return (uint64_t)D32(p) << 32 | D32(p + 4); }
static uint64_t L64(const uint8_t *p) {
    uint64_t v = 0;
    for (int i = 0; i < 8; i++) v |= (uint64_t)p[i] << (i * 8);
    return v;
}

typedef struct {
    uint32_t type;
    uint64_t sectorStart;
    uint64_t sectorCount;
    uint64_t compOffset;
    uint64_t compLength;
} DMGChunk;

@interface DMGPartitionReader : NSObject {
    FILE *_file;
    uint64_t _dataOffset;
    uint64_t _rawBaseOffset;
    uint64_t _rawLength;
    BOOL _isRaw;
    DMGChunk *_chunks;
    NSUInteger _chunkCount;
    NSInteger _cachedIdx;
    NSMutableData *_cacheData;
    NSMutableData *_compBuf;
}
- (instancetype)initRawWithFile:(FILE *)f offset:(uint64_t)off length:(uint64_t)len;
- (instancetype)initWithFile:(FILE *)f mish:(NSData *)mish;
- (BOOL)readAt:(uint64_t)offset length:(size_t)length into:(uint8_t *)dst;
@end

@implementation DMGPartitionReader
- (instancetype)initRawWithFile:(FILE *)f offset:(uint64_t)off length:(uint64_t)len {
    if ((self = [super init])) {
        _file = f; _rawBaseOffset = off; _rawLength = len; _isRaw = YES; _cachedIdx = -1;
    }
    return self;
}
- (instancetype)initWithFile:(FILE *)f mish:(NSData *)mish {
    if ((self = [super init])) {
        if (mish.length < 204 || memcmp(mish.bytes, "mish", 4) != 0) return nil;
        const uint8_t *b = mish.bytes;
        _file = f;
        _dataOffset = D64(b + 24);
        uint32_t count = D32(b + 200);
        if (count == 0 || 204ULL + (uint64_t)count * 40ULL > mish.length) return nil;
        _chunks = calloc(count, sizeof(DMGChunk));
        if (!_chunks) return nil;
        NSUInteger valid = 0;
        for (uint32_t i = 0; i < count; i++) {
            const uint8_t *e = b + 204 + i * 40;
            uint32_t type = D32(e);
            if (type == 0xFFFFFFFFU) break;
            if (type == 0x7FFFFFFEU) continue; // comment
            uint64_t sc = D64(e + 16);
            if (sc == 0) continue;
            _chunks[valid].type = type;
            _chunks[valid].sectorStart = D64(e + 8);
            _chunks[valid].sectorCount = sc;
            _chunks[valid].compOffset = D64(e + 24);
            _chunks[valid].compLength = D64(e + 32);
            valid++;
        }
        _chunkCount = valid;
        _cachedIdx = -1;
        _cacheData = [NSMutableData new];
        _compBuf = [NSMutableData new];
    }
    return self;
}
- (void)dealloc { if (_chunks) free(_chunks); }

- (NSInteger)findChunkForSector:(uint64_t)sector {
    NSInteger lo = 0, hi = (NSInteger)_chunkCount - 1;
    while (lo <= hi) {
        NSInteger mid = lo + (hi - lo) / 2;
        uint64_t s = _chunks[mid].sectorStart;
        uint64_t e = s + _chunks[mid].sectorCount;
        if (sector < s) hi = mid - 1;
        else if (sector >= e) lo = mid + 1;
        else return mid;
    }
    return -1;
}

- (BOOL)loadChunk:(NSInteger)idx {
    if (idx == _cachedIdx) return YES;
    DMGChunk c = _chunks[idx];
    uint64_t outBytes = c.sectorCount * 512ULL;
    if (outBytes > 128ULL * 1024 * 1024) return NO;
    if (c.type == 0x00000000U || c.type == 0x00000002U) {
        _cacheData.length = (NSUInteger)outBytes;
        memset(_cacheData.mutableBytes, 0, (size_t)outBytes);
        _cachedIdx = idx;
        return YES;
    }
    if (c.compLength > 128ULL * 1024 * 1024) return NO;
    if (fseeko(_file, (off_t)(_dataOffset + c.compOffset), SEEK_SET) != 0) return NO;
    if (c.type == 0x00000001U) { // Raw
        if (c.compLength < outBytes) return NO;
        _cacheData.length = (NSUInteger)outBytes;
        if (fread(_cacheData.mutableBytes, 1, (size_t)outBytes, _file) != (size_t)outBytes) return NO;
        _cachedIdx = idx;
        return YES;
    }
    _compBuf.length = (NSUInteger)c.compLength;
    if (fread(_compBuf.mutableBytes, 1, (size_t)c.compLength, _file) != (size_t)c.compLength) return NO;
    _cacheData.length = (NSUInteger)outBytes;

    if (c.type == 0x80000005U) { // Zlib
        uLongf dstLen = (uLongf)outBytes;
        if (uncompress(_cacheData.mutableBytes, &dstLen, _compBuf.bytes, (uLong)c.compLength) != Z_OK || dstLen != outBytes) return NO;
    } else if (c.type == 0x80000006U) { // Bzip2
        unsigned int dstLen = (unsigned int)outBytes;
        if (BZ2_bzBuffToBuffDecompress(_cacheData.mutableBytes, &dstLen, _compBuf.mutableBytes, (unsigned int)c.compLength, 0, 0) != BZ_OK || dstLen != outBytes) return NO;
    } else if (c.type == 0x80000007U || c.type == 0x80000008U) { // LZFSE / LZMA
        compression_algorithm algo = (c.type == 0x80000007U) ? COMPRESSION_LZFSE : COMPRESSION_LZMA;
        size_t got = compression_decode_buffer(_cacheData.mutableBytes, (size_t)outBytes, _compBuf.bytes, (size_t)c.compLength, NULL, algo);
        if (got != (size_t)outBytes) return NO;
    } else {
        return NO;
    }
    _cachedIdx = idx;
    return YES;
}

- (BOOL)readAt:(uint64_t)offset length:(size_t)length into:(uint8_t *)dst {
    if (!length) return YES;
    if (_isRaw) {
        if (offset > _rawLength || length > _rawLength - offset) return NO;
        if (fseeko(_file, (off_t)(_rawBaseOffset + offset), SEEK_SET) != 0) return NO;
        return fread(dst, 1, length, _file) == length;
    }
    size_t done = 0;
    while (done < length) {
        uint64_t cur = offset + done;
        uint64_t sec = cur / 512ULL;
        NSInteger idx = [self findChunkForSector:sec];
        if (idx < 0) {
            // Unmapped gap -> zero fill up to next sector boundary
            size_t step = (size_t)MIN((uint64_t)(length - done), 512ULL - (cur % 512ULL));
            memset(dst + done, 0, step);
            done += step;
            continue;
        }
        if (![self loadChunk:idx]) return NO;
        uint64_t chunkBase = _chunks[idx].sectorStart * 512ULL;
        uint64_t chunkSize = _chunks[idx].sectorCount * 512ULL;
        uint64_t inChunk = cur - chunkBase;
        size_t avail = (size_t)(chunkSize - inChunk);
        size_t take = MIN(length - done, avail);
        memcpy(dst + done, (const uint8_t *)_cacheData.bytes + inChunk, take);
        done += take;
    }
    return YES;
}
@end

typedef struct {
    uint32_t startBlock;
    uint32_t blockCount;
} HFSExtent;

typedef struct {
    uint64_t logicalSize;
    uint32_t totalBlocks;
    HFSExtent extents[8];
} HFSFork;

static void ParseFork(const uint8_t *p, HFSFork *out) {
    out->logicalSize = D64(p);
    out->totalBlocks = D32(p + 12);
    for (int i = 0; i < 8; i++) {
        out->extents[i].startBlock = D32(p + 16 + i * 8);
        out->extents[i].blockCount = D32(p + 20 + i * 8);
    }
}

static BOOL ReadForkBytes(DMGPartitionReader *reader, uint32_t blockSize, uint32_t fileID, const HFSFork *fork,
                          NSDictionary<NSString *, NSData *> *overflow, uint64_t fileOff, size_t len, uint8_t *dst) {
    if (!len) return YES;
    if (fileOff > fork->logicalSize || len > fork->logicalSize - fileOff) return NO;
    size_t done = 0;
    while (done < len) {
        uint64_t pos = fileOff + done;
        uint32_t blkIdx = (uint32_t)(pos / blockSize);
        uint32_t inBlk = (uint32_t)(pos % blockSize);
        // Find extent covering blkIdx
        uint32_t walked = 0;
        BOOL found = NO;
        HFSExtent hit = {0, 0};
        uint32_t hitOffsetBlk = 0;
        for (int i = 0; i < 8; i++) {
            if (!fork->extents[i].blockCount) break;
            if (blkIdx < walked + fork->extents[i].blockCount) {
                hit = fork->extents[i]; hitOffsetBlk = blkIdx - walked; found = YES; break;
            }
            walked += fork->extents[i].blockCount;
        }
        while (!found && overflow) {
            NSString *key = [NSString stringWithFormat:@"%u:%u", fileID, walked];
            NSData *rec = overflow[key];
            if (!rec || rec.length < 64) break;
            const uint8_t *eb = rec.bytes;
            BOOL progressed = NO;
            for (int i = 0; i < 8; i++) {
                uint32_t sb = D32(eb + i * 8), bc = D32(eb + i * 8 + 4);
                if (!bc) break;
                progressed = YES;
                if (blkIdx < walked + bc) {
                    hit.startBlock = sb; hit.blockCount = bc; hitOffsetBlk = blkIdx - walked; found = YES; break;
                }
                walked += bc;
            }
            if (!progressed) break;
        }
        if (!found) return NO;
        uint64_t diskOff = ((uint64_t)(hit.startBlock + hitOffsetBlk)) * blockSize + inBlk;
        uint64_t avail = ((uint64_t)(hit.blockCount - hitOffsetBlk)) * blockSize - inBlk;
        size_t take = (size_t)MIN((uint64_t)(len - done), avail);
        if (![reader readAt:diskOff length:take into:dst + done]) return NO;
        done += take;
    }
    return YES;
}

static NSString *DecodeUTF16BE(const uint8_t *p, uint16_t chars) {
    if (!chars) return @"";
    return [[NSString alloc] initWithBytes:p length:(NSUInteger)chars * 2 encoding:NSUTF16BigEndianStringEncoding];
}

static BOOL ProbeHFS(DMGPartitionReader *r, BOOL *isAPFS) {
    uint8_t buf[64];
    if ([r readAt:0 length:64 into:buf] && memcmp(buf + 32, "NXSB", 4) == 0) {
        if (isAPFS) *isAPFS = YES;
        return NO;
    }
    if ([r readAt:1024 length:4 into:buf]) {
        uint16_t sig = D16(buf);
        if (sig == 0x482B || sig == 0x4858) return YES; // 'H+' or 'HX'
    }
    return NO;
}

static DMGPartitionReader *OpenHFSPartition(FILE *f, uint64_t fileSize, BOOL *sawAPFS, NSError **error) {
    // 1. Check UDIF koly trailer (last 512 bytes)
    if (fileSize >= 512) {
        uint8_t koly[512];
        if (fseeko(f, (off_t)(fileSize - 512), SEEK_SET) == 0 && fread(koly, 1, 512, f) == 512 && memcmp(koly, "koly", 4) == 0) {
            uint64_t xmlOff = D64(koly + 216), xmlLen = D64(koly + 224);
            if (xmlLen > 0 && xmlLen <= 32ULL * 1024 * 1024 && xmlOff + xmlLen <= fileSize) {
                NSMutableData *xml = [NSMutableData dataWithLength:(NSUInteger)xmlLen];
                if (fseeko(f, (off_t)xmlOff, SEEK_SET) == 0 && fread(xml.mutableBytes, 1, (size_t)xmlLen, f) == (size_t)xmlLen) {
                    NSDictionary *plist = [NSPropertyListSerialization propertyListWithData:xml options:0 format:nil error:nil];
                    NSArray *blkx = [plist isKindOfClass:NSDictionary.class] ? plist[@"resource-fork"][@"blkx"] : nil;
                    for (NSDictionary *part in blkx) {
                        NSData *mish = part[@"Data"];
                        if (![mish isKindOfClass:NSData.class]) continue;
                        DMGPartitionReader *r = [[DMGPartitionReader alloc] initWithFile:f mish:mish];
                        if (r && ProbeHFS(r, sawAPFS)) return r;
                    }
                }
            }
            if (*sawAPFS) {
                DFail(error, @"This .dmg uses an APFS filesystem, which cannot be mounted on iOS. Convert to HFS+ .dmg on Mac/PC or extract the .app folder first.");
                return nil;
            }
            DFail(error, @"Could not find an HFS+ partition inside this UDIF .dmg.");
            return nil;
        }
    }
    // 2. Fallback: raw HFS+ image or GPT disk image
    DMGPartitionReader *raw = [[DMGPartitionReader alloc] initRawWithFile:f offset:0 length:fileSize];
    if (ProbeHFS(raw, sawAPFS)) return raw;
    // Check GPT header at LBA 1 (offset 512)
    uint8_t gpt[92];
    if (fileSize >= 16384 && fseeko(f, 512, SEEK_SET) == 0 && fread(gpt, 1, 92, f) == 92 && memcmp(gpt, "EFI PART", 8) == 0) {
        uint64_t partLBA = L64(gpt + 72);
        uint32_t partCount = (uint32_t)(gpt[80] | (gpt[81] << 8) | (gpt[82] << 16) | (gpt[83] << 24));
        uint32_t entrySize = (uint32_t)(gpt[84] | (gpt[85] << 8) | (gpt[86] << 16) | (gpt[87] << 24));
        if (entrySize >= 128 && partCount <= 128 && partLBA * 512ULL + (uint64_t)partCount * entrySize <= fileSize) {
            for (uint32_t i = 0; i < partCount; i++) {
                uint8_t ent[128];
                if (fseeko(f, (off_t)(partLBA * 512ULL + (uint64_t)i * entrySize), SEEK_SET) != 0) break;
                if (fread(ent, 1, 128, f) != 128) break;
                uint64_t firstLBA = L64(ent + 32), lastLBA = L64(ent + 40);
                if (!firstLBA || lastLBA < firstLBA) continue;
                uint64_t pOff = firstLBA * 512ULL, pLen = (lastLBA - firstLBA + 1) * 512ULL;
                if (pOff + pLen > fileSize) continue;
                DMGPartitionReader *pr = [[DMGPartitionReader alloc] initRawWithFile:f offset:pOff length:pLen];
                if (ProbeHFS(pr, sawAPFS)) return pr;
            }
        }
    }
    if (*sawAPFS) {
        DFail(error, @"This .dmg uses an APFS filesystem, which cannot be mounted on iOS. Convert to HFS+ .dmg or extract the .app folder first.");
        return nil;
    }
    DFail(error, @"Unsupported .dmg format (expected UDIF or raw HFS+ macOS disk image).");
    return nil;
}

BOOL PXExtractDMG(NSURL *input, NSURL *destination, void(^progress)(NSString *), NSDictionary **report, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *source = input.URLByResolvingSymlinksInPath.path;
    NSString *target = destination.URLByResolvingSymlinksInPath.path;
    if ([target isEqual:source] || [fm fileExistsAtPath:target]) return DFail(error, @"Choose a new extraction folder.");

    FILE *f = fopen(source.fileSystemRepresentation, "rb");
    if (!f) return DFail(error, @"Cannot open selected .dmg file.");
    fseeko(f, 0, SEEK_END);
    off_t fsize = ftello(f);
    if (fsize < 2048) { fclose(f); return DFail(error, @"Truncated .dmg file."); }

    if (progress) progress(@"Inspecting .dmg partition table…");
    BOOL sawAPFS = NO;
    DMGPartitionReader *reader = OpenHFSPartition(f, (uint64_t)fsize, &sawAPFS, error);
    if (!reader) { fclose(f); return NO; }

    // Read HFS+ Volume Header (512 bytes at offset 1024)
    uint8_t vh[512];
    if (![reader readAt:1024 length:512 into:vh]) { fclose(f); return DFail(error, @"Failed to read HFS+ volume header."); }
    uint32_t blockSize = D32(vh + 40);
    if (blockSize < 512 || (blockSize & (blockSize - 1)) != 0 || blockSize > 65536) {
        fclose(f); return DFail(error, @"Invalid HFS+ allocation block size.");
    }
    HFSFork extFork, catFork;
    ParseFork(vh + 112, &extFork);
    ParseFork(vh + 192, &catFork);

    // Parse Extents Overflow B-Tree (for large fragmented files)
    NSMutableDictionary<NSString *, NSData *> *overflow = [NSMutableDictionary new];
    if (extFork.logicalSize >= 512) {
        uint8_t hdr[512];
        if (ReadForkBytes(reader, blockSize, 3, &extFork, nil, 0, 512, hdr)) {
            uint16_t nodeSize = D16(hdr + 32);
            uint32_t leaf = D32(hdr + 24);
            if (nodeSize >= 512 && nodeSize <= 32768 && leaf > 0) {
                NSMutableData *nodeBuf = [NSMutableData dataWithLength:nodeSize];
                NSUInteger visited = 0;
                while (leaf > 0 && visited++ < 200000) {
                    if (!ReadForkBytes(reader, blockSize, 3, &extFork, nil, (uint64_t)leaf * nodeSize, nodeSize, nodeBuf.mutableBytes)) break;
                    const uint8_t *nb = nodeBuf.bytes;
                    uint32_t nextLeaf = D32(nb);
                    uint8_t kind = nb[8];
                    uint16_t nrec = D16(nb + 10);
                    if (kind == 0xFF) {
                        for (uint16_t i = 0; i < nrec; i++) {
                            uint16_t roff = D16(nb + nodeSize - 2 * (i + 1));
                            if (roff + 76 > nodeSize) continue;
                            uint16_t klen = D16(nb + roff);
                            uint8_t forkType = nb[roff + 2];
                            if (forkType != 0) continue; // data fork only
                            uint32_t fid = D32(nb + roff + 4);
                            uint32_t sblk = D32(nb + roff + 8);
                            NSUInteger dataOff = roff + 2 + klen;
                            if (dataOff + 64 <= nodeSize) {
                                overflow[[NSString stringWithFormat:@"%u:%u", fid, sblk]] = [NSData dataWithBytes:nb + dataOff length:64];
                            }
                        }
                    }
                    leaf = nextLeaf;
                }
            }
        }
    }

    // Parse Catalog B-Tree
    if (progress) progress(@"Reading HFS+ catalog…");
    uint8_t catHdr[512];
    if (!ReadForkBytes(reader, blockSize, 4, &catFork, overflow, 0, 512, catHdr)) {
        fclose(f); return DFail(error, @"Failed to read HFS+ catalog header.");
    }
    uint16_t catNodeSize = D16(catHdr + 32);
    uint32_t leaf = D32(catHdr + 24);
    if (catNodeSize < 512 || catNodeSize > 65536 || leaf == 0) {
        fclose(f); return DFail(error, @"Invalid HFS+ catalog B-Tree.");
    }

    NSMutableDictionary<NSNumber *, NSDictionary *> *folders = [NSMutableDictionary new];
    NSMutableArray<NSDictionary *> *files = [NSMutableArray new];
    NSMutableData *nodeBuf = [NSMutableData dataWithLength:catNodeSize];
    NSUInteger visited = 0;
    while (leaf > 0 && visited++ < 500000) {
        @autoreleasepool {
            if (!ReadForkBytes(reader, blockSize, 4, &catFork, overflow, (uint64_t)leaf * catNodeSize, catNodeSize, nodeBuf.mutableBytes)) {
                fclose(f); return DFail(error, @"Failed reading HFS+ catalog leaf node.");
            }
            const uint8_t *nb = nodeBuf.bytes;
            uint32_t nextLeaf = D32(nb);
            if (nb[8] == 0xFF) {
                uint16_t nrec = D16(nb + 10);
                for (uint16_t i = 0; i < nrec; i++) {
                    uint16_t roff = D16(nb + catNodeSize - 2 * (i + 1));
                    if (roff + 10 > catNodeSize) continue;
                    uint16_t klen = D16(nb + roff);
                    if (roff + 2 + klen + 2 > catNodeSize) continue;
                    uint32_t parentID = D32(nb + roff + 2);
                    uint16_t nameLen = D16(nb + roff + 6);
                    if (8 + (NSUInteger)nameLen * 2 > 2 + klen) continue;
                    NSString *name = DecodeUTF16BE(nb + roff + 8, nameLen);
                    if (!name.length) continue;
                    NSUInteger dOff = roff + 2 + klen;
                    uint16_t recType = D16(nb + dOff);
                    if (recType == 0x0001 && dOff + 12 <= catNodeSize) {
                        uint32_t fid = D32(nb + dOff + 8);
                        folders[@(fid)] = @{@"parent": @(parentID), @"name": name};
                    } else if (recType == 0x0002 && dOff + 168 <= catNodeSize) {
                        uint32_t fid = D32(nb + dOff + 8);
                        uint16_t mode = D16(nb + dOff + 42);
                        if ((mode & S_IFMT) == S_IFLNK) continue; // skip symlinks safely
                        NSData *forkRaw = [NSData dataWithBytes:nb + dOff + 88 length:80];
                        [files addObject:@{@"id": @(fid), @"parent": @(parentID), @"name": name, @"mode": @(mode), @"fork": forkRaw}];
                    }
                }
            }
            leaf = nextLeaf;
        }
    }

    // Locate Hollow Knight Silksong.app or Hollow Knight.app folder ID
    NSNumber *appFolderID = nil;
    NSString *appName = nil;
    for (NSNumber *fid in folders) {
        NSString *n = folders[fid][@"name"];
        if ([n isEqual:@"Hollow Knight Silksong.app"] || [n isEqual:@"Hollow Knight.app"]) {
            appFolderID = fid; appName = n; break;
        }
    }
    if (!appFolderID) {
        fclose(f);
        return DFail(error, @"No Hollow Knight Silksong.app or Hollow Knight.app found inside this .dmg.");
    }
    BOOL isSk = [appName containsString:@"Silksong"];

    // Build relative path resolver for items inside appFolderID
    NSMutableDictionary<NSNumber *, NSString *> *pathCache = [NSMutableDictionary new];
    pathCache[appFolderID] = appName;
    NSString *(^resolveDir)(NSNumber *) = ^NSString *(NSNumber *dirID) {
        if (pathCache[dirID]) return pathCache[dirID];
        NSMutableArray<NSString *> *parts = [NSMutableArray new];
        NSNumber *cur = dirID;
        NSUInteger depth = 0;
        while (cur && depth++ < 64) {
            if ([cur isEqual:appFolderID]) {
                NSString *rel = appName;
                for (NSString *seg in parts.reverseObjectEnumerator) rel = [rel stringByAppendingPathComponent:seg];
                pathCache[dirID] = rel;
                return rel;
            }
            if (cur.unsignedIntValue <= 2) return nil;
            NSDictionary *info = folders[cur];
            if (!info) return nil;
            [parts addObject:info[@"name"]];
            cur = info[@"parent"];
        }
        return nil;
    };

    // Estimate total size and check free space
    uint64_t expectedBytes = 0;
    NSMutableArray<NSDictionary *> *selectedFiles = [NSMutableArray new];
    for (NSDictionary *item in files) {
        NSString *dirRel = resolveDir(item[@"parent"]);
        if (!dirRel) continue;
        NSString *rel = [dirRel stringByAppendingPathComponent:item[@"name"]];
        if ([rel.pathComponents containsObject:@".."]) continue;
        HFSFork fk; ParseFork([item[@"fork"] bytes], &fk);
        expectedBytes += fk.logicalSize;
        [selectedFiles addObject:@{@"rel": rel, @"id": item[@"id"], @"mode": item[@"mode"], @"fork": item[@"fork"]}];
    }
    NSDictionary *space = [fm attributesOfFileSystemForPath:target.stringByDeletingLastPathComponent error:nil];
    if (space && [space[NSFileSystemFreeSize] unsignedLongLongValue] < expectedBytes + 512ULL * 1024 * 1024) {
        fclose(f);
        return DFail(error, [NSString stringWithFormat:@"Free at least %.1f GB before extracting this .dmg.", (expectedBytes + 512e6) / 1e9]);
    }

    NSString *temp = [target stringByAppendingFormat:@".%@.partial", NSUUID.UUID.UUIDString];
    if (![fm createDirectoryAtPath:temp withIntermediateDirectories:NO attributes:nil error:error]) { fclose(f); return NO; }

    BOOL okay = YES;
    uint64_t extractedBytes = 0;
    NSUInteger count = 0;
    NSMutableData *ioBuf = [NSMutableData dataWithLength:256 * 1024];

    for (NSDictionary *item in selectedFiles) {
        if (!okay) break;
        @autoreleasepool {
            NSString *outPath = [temp stringByAppendingPathComponent:item[@"rel"]];
            if (![fm createDirectoryAtPath:outPath.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:error]) { okay = NO; break; }
            int fd = open(outPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
            if (fd < 0) { okay = DFail(error, @"Could not create extracted file."); break; }

            HFSFork fk; ParseFork([item[@"fork"] bytes], &fk);
            uint32_t fid = [item[@"id"] unsignedIntValue];
            uint64_t pos = 0;
            while (pos < fk.logicalSize) {
                size_t take = (size_t)MIN((uint64_t)ioBuf.length, fk.logicalSize - pos);
                if (!ReadForkBytes(reader, blockSize, fid, &fk, overflow, pos, take, ioBuf.mutableBytes)) {
                    okay = DFail(error, [@"Failed reading file from .dmg: " stringByAppendingString:item[@"rel"]]);
                    break;
                }
                size_t writtenTotal = 0;
                while (writtenTotal < take) {
                    ssize_t w = write(fd, (const uint8_t *)ioBuf.bytes + writtenTotal, take - writtenTotal);
                    if (w <= 0) { okay = DFail(error, @"Disk write failed during .dmg extraction."); break; }
                    writtenTotal += (size_t)w;
                }
                if (!okay) break;
                pos += take;
            }
            uint16_t mode = [item[@"mode"] unsignedShortValue];
            fchmod(fd, (mode & 0111) ? 0755 : 0644);
            if (close(fd) != 0) okay = NO;
            if (okay) {
                extractedBytes += fk.logicalSize;
                count++;
                if (progress && (count % 20 == 0 || count == selectedFiles.count)) {
                    progress([NSString stringWithFormat:@"Extracting %@ (.dmg): %lu/%lu files · %.1f GB",
                              isSk ? @"Silksong" : @"Hollow Knight",
                              (unsigned long)count, (unsigned long)selectedFiles.count, extractedBytes / 1e9]);
                }
            }
        }
    }
    fclose(f);

    if (okay) {
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[temp stringByAppendingPathComponent:[appName stringByAppendingString:@"/Contents/Info.plist"]]];
        if (![info[@"CFBundleExecutable"] isEqual:isSk ? @"Hollow Knight Silksong" : @"Hollow Knight"]) {
            okay = DFail(error, @"Extracted .app Info.plist verification failed.");
        }
    }
    if (okay) okay = [fm moveItemAtPath:temp toPath:target error:error];
    if (!okay) {
        [fm removeItemAtPath:temp error:nil];
        return NO;
    }
    if (report) {
        *report = @{
            @"format": @"dmg-hfs+",
            @"game": isSk ? @"silksong" : @"hollow-knight",
            @"files": @(count),
            @"bytes": @(extractedBytes),
            @"game_folder": [target stringByAppendingPathComponent:appName]
        };
    }
    return YES;
}
