/*
 * agos-image-write: Omarchy-style parallel squashfs-zstd direct block writer.
 *
 * Adapted for agOS from omacom-io/omarchy-iso's omarchy-image-write architecture:
 *   - `seal <image.sfs>` walks the squashfs 4.0 single-file inode block list,
 *     computes the XXH64 digest of every compressed block, and appends a small
 *     footer ("AGOSBLK1") past bytes_used (so the kernel still mounts it too).
 *   - `write <image.sfs> <target>` verifies the footer and every block's XXH64,
 *     decompresses zstd blocks across all CPU cores in parallel, and pwrite()s
 *     directly onto the target partition (O_DIRECT on block devices). Sparse
 *     squashfs blocks (csize == 0) are written from a shared aligned zero buffer
 *     so dirty disks never retain stale sectors inside XFS metadata or logs.
 *
 * Build: gcc -O2 -Wall -Wextra -pthread image-write.c -lzstd -lxxhash -o agos-image-write
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fs.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <xxhash.h>
#include <zstd.h>

#define SQUASHFS_MAGIC         0x73717368u
#define SQUASHFS_ZSTD          6u
#define SQUASHFS_SUPER_SIZE    96u
#define SQUASHFS_META_SIZE     8192u
#define SQUASHFS_META_STORED   (1u << 15)
#define SQUASHFS_BLOCK_STORED  (1u << 24)
#define SQUASHFS_INVALID_FRAG  0xffffffffu
#define SQUASHFS_REG_TYPE      2u
#define SQUASHFS_LREG_TYPE     9u
#define SQUASHFS_DIR_TYPE      1u
#define SQUASHFS_LDIR_TYPE     8u

#define SEAL_MAGIC             0x314b4c42534f4741ULL /* "AGOSBLK1" */
#define ALIGN                  4096u
#define MAX_THREADS            16u

struct frame {
    uint64_t src;
    uint64_t dst;
    uint32_t csize;
    uint32_t dsize;
    int stored;
    uint64_t sum;
};

struct sfs_info {
    uint32_t block_size;
    uint64_t bytes_used;
    uint64_t inode_table_start;
    uint64_t dir_table_start;
    uint64_t root_inode_ref;
    uint64_t file_size;
    size_t nframes;
    struct frame *frames;
};

static uint16_t rd16(const uint8_t *p) {
    uint16_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static uint32_t rd32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static uint64_t rd64(const uint8_t *p) {
    uint64_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static void die(const char *fmt, ...) {
    va_list ap;
    fputs("agos-image-write: ", stderr);
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    exit(1);
}

static void pread_all(int fd, void *buf, size_t n, uint64_t off) {
    uint8_t *p = buf;
    while (n > 0) {
        ssize_t r = pread(fd, p, n, (off_t)off);
        if (r < 0) {
            if (errno == EINTR) continue;
            die("read failed at offset %llu: %s", (unsigned long long)off, strerror(errno));
        }
        if (r == 0) die("unexpected EOF at offset %llu", (unsigned long long)off);
        p += (size_t)r;
        off += (uint64_t)r;
        n -= (size_t)r;
    }
}

static int pwrite_all(int fd, const void *buf, size_t n, uint64_t off) {
    const uint8_t *p = buf;
    while (n > 0) {
        ssize_t w = pwrite(fd, p, n, (off_t)off);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        p += (size_t)w;
        off += (uint64_t)w;
        n -= (size_t)w;
    }
    return 0;
}

struct meta_reader {
    int fd;
    uint64_t table_start;
    uint64_t block_off;
    uint32_t pos;
    uint32_t len;
    uint8_t buf[SQUASHFS_META_SIZE];
};

static void meta_load(struct meta_reader *m, uint64_t block_off, uint32_t inner_off) {
    uint8_t hdr[2];
    pread_all(m->fd, hdr, 2, m->table_start + block_off);
    uint16_t raw = rd16(hdr);
    uint32_t csize = raw & 0x7fffu;
    int stored = (raw & SQUASHFS_META_STORED) != 0;
    if (csize == 0 || csize > SQUASHFS_META_SIZE) die("invalid metadata block size %u", csize);
    if (stored) {
        pread_all(m->fd, m->buf, csize, m->table_start + block_off + 2);
        m->len = csize;
    } else {
        uint8_t cbuf[SQUASHFS_META_SIZE];
        pread_all(m->fd, cbuf, csize, m->table_start + block_off + 2);
        size_t res = ZSTD_decompress(m->buf, sizeof(m->buf), cbuf, csize);
        if (ZSTD_isError(res)) die("metadata zstd decode failed: %s", ZSTD_getErrorName(res));
        m->len = (uint32_t)res;
    }
    if (inner_off > m->len) die("metadata offset %u exceeds block length %u", inner_off, m->len);
    m->block_off = block_off + 2 + csize;
    m->pos = inner_off;
}

static void meta_read(struct meta_reader *m, void *dst, size_t n) {
    uint8_t *out = dst;
    while (n > 0) {
        if (m->pos == m->len) meta_load(m, m->block_off, 0);
        size_t avail = m->len - m->pos;
        size_t take = n < avail ? n : avail;
        memcpy(out, m->buf + m->pos, take);
        m->pos += (uint32_t)take;
        out += take;
        n -= take;
    }
}

static void parse_squashfs(int fd, struct sfs_info *info) {
    uint8_t sb[SQUASHFS_SUPER_SIZE];
    pread_all(fd, sb, sizeof(sb), 0);
    if (rd32(sb + 0) != SQUASHFS_MAGIC) die("not a squashfs image");
    uint16_t major = rd16(sb + 28), minor = rd16(sb + 30);
    if (major != 4 || minor != 0) die("unsupported squashfs version %u.%u", major, minor);
    if (rd16(sb + 20) != SQUASHFS_ZSTD) die("expected zstd-compressed squashfs");
    info->block_size = rd32(sb + 12);
    if (info->block_size == 0 || (info->block_size & (ALIGN - 1)) != 0 || info->block_size > (16u << 20))
        die("unsupported squashfs block size %u", info->block_size);
    info->root_inode_ref = rd64(sb + 32);
    info->bytes_used = rd64(sb + 40);
    info->inode_table_start = rd64(sb + 64);
    info->dir_table_start = rd64(sb + 72);

    /* Read root directory inode. */
    struct meta_reader im = {.fd = fd, .table_start = info->inode_table_start};
    meta_load(&im, info->root_inode_ref >> 16, (uint32_t)(info->root_inode_ref & 0xffffu));
    uint8_t base[16];
    meta_read(&im, base, sizeof(base));
    uint16_t rtype = rd16(base + 0);
    uint32_t dir_block = 0, dir_off = 0, dir_size = 0;
    if (rtype == SQUASHFS_DIR_TYPE) {
        uint8_t d[16];
        meta_read(&im, d, sizeof(d));
        dir_block = rd32(d + 0);
        dir_size = rd16(d + 8);
        dir_off = rd16(d + 10);
    } else if (rtype == SQUASHFS_LDIR_TYPE) {
        uint8_t d[24];
        meta_read(&im, d, sizeof(d));
        dir_size = rd32(d + 4);
        dir_block = rd32(d + 8);
        dir_off = rd16(d + 18);
    } else {
        die("root inode is not a directory (type %u)", rtype);
    }
    if (dir_size < 3) die("root directory is empty");

    /* Read first (and only) entry from root directory table. */
    struct meta_reader dm = {.fd = fd, .table_start = info->dir_table_start};
    meta_load(&dm, dir_block, dir_off);
    uint8_t dhdr[12];
    meta_read(&dm, dhdr, sizeof(dhdr));
    uint32_t count = rd32(dhdr + 0) + 1;
    uint32_t start_block = rd32(dhdr + 4);
    if (count != 1) die("expected single file in root image squashfs, found %u entries", count);
    uint8_t ent[8];
    meta_read(&dm, ent, sizeof(ent));
    uint16_t ent_off = rd16(ent + 0);
    uint16_t ent_type = rd16(ent + 4);
    if (ent_type != SQUASHFS_REG_TYPE && ent_type != SQUASHFS_LREG_TYPE)
        die("root entry is not a regular file (type %u)", ent_type);

    /* Read the regular file's inode and block size table. */
    meta_load(&im, start_block, ent_off);
    meta_read(&im, base, sizeof(base));
    uint16_t ftype = rd16(base + 0);
    uint64_t blocks_start = 0, fsize = 0;
    uint32_t frag = SQUASHFS_INVALID_FRAG;
    if (ftype == SQUASHFS_REG_TYPE) {
        uint8_t r[16];
        meta_read(&im, r, sizeof(r));
        blocks_start = rd32(r + 0);
        frag = rd32(r + 4);
        fsize = rd32(r + 12);
    } else if (ftype == SQUASHFS_LREG_TYPE) {
        uint8_t r[40];
        meta_read(&im, r, sizeof(r));
        blocks_start = rd64(r + 0);
        fsize = rd64(r + 8);
        frag = rd32(r + 28);
    } else {
        die("unexpected file inode type %u", ftype);
    }
    if (frag != SQUASHFS_INVALID_FRAG) die("squashfs image must be built with -no-fragments");
    if (fsize == 0 || (fsize & (ALIGN - 1)) != 0) die("image size %llu is not 4K-aligned", (unsigned long long)fsize);

    size_t nframes = (size_t)((fsize + info->block_size - 1) / info->block_size);
    struct frame *frames = calloc(nframes, sizeof(*frames));
    if (!frames) die("out of memory");
    uint64_t src = blocks_start, dst = 0;
    for (size_t i = 0; i < nframes; i++) {
        uint8_t raw[4];
        meta_read(&im, raw, 4);
        uint32_t v = rd32(raw);
        uint32_t csize = v & 0x00ffffffu;
        int stored = (v & SQUASHFS_BLOCK_STORED) != 0;
        uint32_t dsize = (fsize - dst) < info->block_size ? (uint32_t)(fsize - dst) : info->block_size;
        frames[i].src = src;
        frames[i].dst = dst;
        frames[i].csize = csize;
        frames[i].dsize = dsize;
        frames[i].stored = stored;
        src += csize;
        dst += dsize;
    }
    info->file_size = fsize;
    info->nframes = nframes;
    info->frames = frames;
}

static uint64_t seal_offset(const struct sfs_info *info) {
    return (info->bytes_used + ALIGN - 1) & ~((uint64_t)ALIGN - 1);
}

static int cmd_seal(const char *path) {
    int fd = open(path, O_RDWR);
    if (fd < 0) die("cannot open %s: %s", path, strerror(errno));
    struct sfs_info info = {0};
    parse_squashfs(fd, &info);

    uint64_t *sums = calloc(info.nframes, sizeof(uint64_t));
    uint8_t *buf = malloc(info.block_size);
    if (!sums || !buf) die("out of memory");

    for (size_t i = 0; i < info.nframes; i++) {
        if (info.frames[i].csize == 0) {
            sums[i] = 0;
            continue;
        }
        if (info.frames[i].csize > info.block_size) die("compressed frame %zu exceeds block size", i);
        pread_all(fd, buf, info.frames[i].csize, info.frames[i].src);
        sums[i] = XXH64(buf, info.frames[i].csize, 0);
    }

    uint64_t off = seal_offset(&info);
    struct stat st;
    if (fstat(fd, &st) < 0) die("fstat failed: %s", strerror(errno));
    if ((uint64_t)st.st_size < off) {
        size_t pad = (size_t)(off - (uint64_t)st.st_size);
        uint8_t zeros[ALIGN] = {0};
        if (pwrite_all(fd, zeros, pad, (uint64_t)st.st_size) < 0) die("padding write failed");
    }
    uint64_t tail[2] = {(uint64_t)info.nframes, SEAL_MAGIC};
    if (pwrite_all(fd, sums, info.nframes * sizeof(uint64_t), off) < 0 ||
        pwrite_all(fd, tail, sizeof(tail), off + info.nframes * sizeof(uint64_t)) < 0)
        die("failed to write seal footer");
    if (fsync(fd) < 0) die("fsync failed: %s", strerror(errno));
    close(fd);
    free(buf);
    free(sums);
    free(info.frames);
    return 0;
}

static int g_src_fd = -1;
static int g_dst_fd = -1;
static int g_is_blk = 0;
static struct sfs_info g_info;
static uint8_t *g_zeros;
static atomic_size_t g_next;
static atomic_size_t g_done;
static atomic_int g_failed;
static atomic_int g_zeroout_ok;

static void *worker(void *arg) {
    (void)arg;
    ZSTD_DCtx *dctx = ZSTD_createDCtx();
    uint8_t *cbuf = NULL, *dbuf = NULL;
    if (!dctx || posix_memalign((void **)&cbuf, ALIGN, g_info.block_size) != 0 ||
        posix_memalign((void **)&dbuf, ALIGN, g_info.block_size) != 0) {
        atomic_store(&g_failed, 1);
        goto out;
    }

    for (;;) {
        if (atomic_load(&g_failed)) break;
        size_t i = atomic_fetch_add(&g_next, 1);
        if (i >= g_info.nframes) break;
        struct frame *f = &g_info.frames[i];
        const void *out = g_zeros;
        if (f->csize > 0) {
            if (f->csize > g_info.block_size) {
                fprintf(stderr, "agos-image-write: frame %zu compressed size overflow\n", i);
                atomic_store(&g_failed, 1);
                break;
            }
            ssize_t r = 0;
            size_t got = 0;
            while (got < f->csize) {
                r = pread(g_src_fd, cbuf + got, f->csize - got, (off_t)(f->src + got));
                if (r < 0 && errno == EINTR) continue;
                if (r <= 0) {
                    fprintf(stderr, "agos-image-write: read error on frame %zu\n", i);
                    atomic_store(&g_failed, 1);
                    goto out;
                }
                got += (size_t)r;
            }
            if (XXH64(cbuf, f->csize, 0) != f->sum) {
                fprintf(stderr, "agos-image-write: checksum mismatch on frame %zu (corrupt stick media)\n", i);
                atomic_store(&g_failed, 1);
                break;
            }
            if (f->stored) {
                if (f->csize != f->dsize) {
                    fprintf(stderr, "agos-image-write: stored frame %zu size mismatch\n", i);
                    atomic_store(&g_failed, 1);
                    break;
                }
                out = cbuf;
            } else {
                size_t res = ZSTD_decompressDCtx(dctx, dbuf, f->dsize, cbuf, f->csize);
                if (ZSTD_isError(res) || res != f->dsize) {
                    fprintf(stderr, "agos-image-write: zstd error on frame %zu: %s\n",
                            i, ZSTD_isError(res) ? ZSTD_getErrorName(res) : "short output");
                    atomic_store(&g_failed, 1);
                    break;
                }
                out = dbuf;
            }
        }
        if (f->csize == 0 && g_is_blk && atomic_load(&g_zeroout_ok)) {
            uint64_t range[2] = {f->dst, f->dsize};
            if (ioctl(g_dst_fd, BLKZEROOUT, range) == 0) {
                atomic_fetch_add(&g_done, 1);
                continue;
            }
            if (errno == EOPNOTSUPP || errno == ENOTTY || errno == EINVAL)
                atomic_store(&g_zeroout_ok, 0);
        }
        int err = pwrite_all(g_dst_fd, out, f->dsize, f->dst);
        if (err < 0) {
            fprintf(stderr, "agos-image-write: write error at offset %llu: %s\n",
                    (unsigned long long)f->dst, strerror(-err));
            atomic_store(&g_failed, 1);
            break;
        }
        atomic_fetch_add(&g_done, 1);
    }

out:
    free(dbuf);
    free(cbuf);
    if (dctx) ZSTD_freeDCtx(dctx);
    return NULL;
}

static int cmd_write(const char *img_path, const char *dst_path) {
    g_src_fd = open(img_path, O_RDONLY);
    if (g_src_fd < 0) die("cannot open %s: %s", img_path, strerror(errno));
    parse_squashfs(g_src_fd, &g_info);

    /* Verify seal footer and load per-block XXH64 checksums. */
    uint64_t off = seal_offset(&g_info);
    struct stat sst;
    if (fstat(g_src_fd, &sst) < 0) die("fstat %s failed: %s", img_path, strerror(errno));
    uint64_t expected_end = off + g_info.nframes * sizeof(uint64_t) + 2 * sizeof(uint64_t);
    if ((uint64_t)sst.st_size < expected_end) die("image %s is not sealed", img_path);
    uint64_t tail[2];
    pread_all(g_src_fd, tail, sizeof(tail), off + g_info.nframes * sizeof(uint64_t));
    if (tail[1] != SEAL_MAGIC || tail[0] != (uint64_t)g_info.nframes)
        die("image %s has invalid seal header", img_path);
    uint64_t *sums = malloc(g_info.nframes * sizeof(uint64_t));
    if (!sums) die("out of memory");
    pread_all(g_src_fd, sums, g_info.nframes * sizeof(uint64_t), off);
    for (size_t i = 0; i < g_info.nframes; i++) g_info.frames[i].sum = sums[i];
    free(sums);

    struct stat dst_st;
    if (stat(dst_path, &dst_st) < 0) die("cannot stat %s: %s", dst_path, strerror(errno));
    g_is_blk = S_ISBLK(dst_st.st_mode);
    int flags = O_WRONLY | (g_is_blk ? O_DIRECT : 0);
    g_dst_fd = open(dst_path, flags);
    if (g_dst_fd < 0 && g_is_blk) g_dst_fd = open(dst_path, O_WRONLY);
    if (g_dst_fd < 0) die("cannot open %s for writing: %s", dst_path, strerror(errno));

    uint64_t dst_size = 0;
    if (g_is_blk) {
        if (ioctl(g_dst_fd, BLKGETSIZE64, &dst_size) < 0)
            die("BLKGETSIZE64 failed on %s: %s", dst_path, strerror(errno));
    } else {
        dst_size = (uint64_t)dst_st.st_size;
        if (dst_size < g_info.file_size) {
            if (ftruncate(g_dst_fd, (off_t)g_info.file_size) < 0)
                die("ftruncate failed on %s: %s", dst_path, strerror(errno));
            dst_size = g_info.file_size;
        }
    }
    if (dst_size < g_info.file_size)
        die("target %s (%llu bytes) is smaller than image (%llu bytes)",
            dst_path, (unsigned long long)dst_size, (unsigned long long)g_info.file_size);

    if (posix_memalign((void **)&g_zeros, ALIGN, g_info.block_size) != 0) die("out of memory");
    memset(g_zeros, 0, g_info.block_size);

    long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
    unsigned nthreads = ncpu > 1 ? (unsigned)ncpu : 1u;
    if (nthreads > MAX_THREADS) nthreads = MAX_THREADS;
    if (nthreads > g_info.nframes) nthreads = (unsigned)g_info.nframes;

    atomic_init(&g_next, 0);
    atomic_init(&g_done, 0);
    atomic_init(&g_failed, 0);
    atomic_init(&g_zeroout_ok, 1);

    pthread_t tids[MAX_THREADS];
    for (unsigned t = 0; t < nthreads; t++) {
        if (pthread_create(&tids[t], NULL, worker, NULL) != 0)
            die("pthread_create failed: %s", strerror(errno));
    }

    int last_pct = -1;
    while (atomic_load(&g_done) < g_info.nframes && !atomic_load(&g_failed)) {
        size_t done = atomic_load(&g_done);
        int pct = (int)((done * 100u) / g_info.nframes);
        if (pct != last_pct) {
            printf("progress %d Writing agOS image\n", pct);
            fflush(stdout);
            last_pct = pct;
        }
        usleep(100000);
    }

    for (unsigned t = 0; t < nthreads; t++) pthread_join(tids[t], NULL);
    if (atomic_load(&g_failed)) die("aborted while writing %s", dst_path);
    if (fsync(g_dst_fd) < 0) die("fsync %s failed: %s", dst_path, strerror(errno));
    printf("progress 100 Wrote agOS image\n");
    fflush(stdout);

    close(g_dst_fd);
    close(g_src_fd);
    free(g_zeros);
    free(g_info.frames);
    return 0;
}

int main(int argc, char **argv) {
    if (argc == 3 && strcmp(argv[1], "seal") == 0) return cmd_seal(argv[2]);
    if (argc == 4 && strcmp(argv[1], "write") == 0) return cmd_write(argv[2], argv[3]);
    fputs("usage: agos-image-write seal IMAGE.sfs | write IMAGE.sfs TARGET\n", stderr);
    return 2;
}
