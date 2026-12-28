#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <linux/fs.h>
#include <libgen.h>

static uint32_t crc32_table[256];
static void crc32_init(void) {
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
        crc32_table[i] = c;
    }
}
static uint32_t crc32_calc(const void *buf, size_t len) {
    const uint8_t *p = buf;
    uint32_t c = 0xFFFFFFFFu;
    for (size_t i = 0; i < len; i++) c = crc32_table[(c ^ p[i]) & 0xFF] ^ (c >> 8);
    return c ^ 0xFFFFFFFFu;
}
static uint32_t le32(const uint8_t *p) { return (uint32_t)p[0] | ((uint32_t)p[1]<<8) | ((uint32_t)p[2]<<16) | ((uint32_t)p[3]<<24); }
static uint64_t le64(const uint8_t *p) { return (uint64_t)le32(p) | ((uint64_t)le32(p+4)<<32); }
static void put32(uint8_t *p, uint32_t v) { p[0]=v; p[1]=v>>8; p[2]=v>>16; p[3]=v>>24; }
static void put64(uint8_t *p, uint64_t v) { put32(p, (uint32_t)v); put32(p+4, (uint32_t)(v>>32)); }
static int pread_full(int fd, void *buf, size_t len, off_t off) {
    uint8_t *p = buf;
    while (len) {
        ssize_t n = pread(fd, p, len, off);
        if (n < 0) { if (errno == EINTR) continue; return -1; }
        if (n == 0) return -1;
        p += n; off += n; len -= (size_t)n;
    }
    return 0;
}
static int pwrite_full(int fd, const void *buf, size_t len, off_t off) {
    const uint8_t *p = buf;
    while (len) {
        ssize_t n = pwrite(fd, p, len, off);
        if (n < 0) { if (errno == EINTR) continue; return -1; }
        if (n == 0) return -1;
        p += n; off += n; len -= (size_t)n;
    }
    return 0;
}

int main(int argc, char **argv) {
    int dry = 0;
    const char *dev = NULL;
    int partno = 4;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--dry-run")) dry = 1;
        else if (!strcmp(argv[i], "-p") && i + 1 < argc) partno = atoi(argv[++i]);
        else dev = argv[i];
    }
    if (!dev) { fprintf(stderr, "usage: %s [--dry-run] [-p N] /dev/sdX\n", argv[0]); return 2; }
    crc32_init();
    int fd = open(dev, O_RDWR | O_SYNC);
    if (fd < 0) { perror("open"); return 1; }
    uint64_t bytes = 0;
    if (ioctl(fd, BLKGETSIZE64, &bytes) != 0) {
        struct stat st;
        if (fstat(fd, &st) != 0) { perror("fstat"); return 1; }
        bytes = (uint64_t)st.st_size;
    }
    if (bytes < 4096) { fprintf(stderr, "device too small\n"); return 1; }
    uint64_t total = bytes / 512;
    uint8_t hdr[512], zero[512];
    memset(zero, 0, sizeof(zero));
    if (pread_full(fd, hdr, 512, 512) != 0) { perror("read primary header"); return 1; }
    if (memcmp(hdr, "EFI PART", 8) != 0) { fprintf(stderr, "not GPT primary header\n"); return 1; }
    uint32_t hsz = le32(hdr + 12);
    if (hsz < 92 || hsz > 512) { fprintf(stderr, "bad header size %u\n", hsz); return 1; }
    uint32_t hcrc = le32(hdr + 16);
    uint8_t tmp[512]; memcpy(tmp, hdr, 512); put32(tmp + 16, 0);
    if (crc32_calc(tmp, hsz) != hcrc) { fprintf(stderr, "primary header CRC mismatch\n"); return 1; }
    uint64_t old_bak = le64(hdr + 32);
    uint64_t first = le64(hdr + 40), old_last = le64(hdr + 48);
    uint64_t ent_lba = le64(hdr + 72);
    uint32_t num = le32(hdr + 80), esz = le32(hdr + 84), ecrc = le32(hdr + 88);
    if (num == 0 || esz < 128 || esz % 8 || num > 4096) { fprintf(stderr, "bad entry geometry\n"); return 1; }
    size_t ent_bytes = (size_t)num * esz;
    uint32_t ent_sectors = (uint32_t)((ent_bytes + 511) / 512);
    uint8_t *ents = calloc(1, ent_bytes);
    if (!ents) { fprintf(stderr, "oom\n"); return 1; }
    if (pread_full(fd, ents, ent_bytes, (off_t)ent_lba * 512) != 0) { perror("read entries"); return 1; }
    if (crc32_calc(ents, ent_bytes) != ecrc) { fprintf(stderr, "primary entries CRC mismatch\n"); return 1; }
    if (partno < 1 || (uint32_t)partno > num) { fprintf(stderr, "invalid partition %d\n", partno); return 1; }
    uint8_t *pe = ents + (size_t)(partno - 1) * esz;
    uint64_t start = le64(pe + 32), end = le64(pe + 40);
    int type_zero = 1;
    for (int i = 0; i < 16; i++) if (pe[i]) { type_zero = 0; break; }
    if (type_zero) { fprintf(stderr, "partition %d is empty\n", partno); return 1; }
    if (start >= total || end < start) { fprintf(stderr, "partition geometry invalid\n"); return 1; }
    // Physical disk end usable range: backup header at total-1, backup entries before it.
    uint64_t new_bak = total - 1;
    uint64_t new_last = new_bak - ent_sectors - 1; // last usable LBA (backup entries occupy [new_bak-ent_sectors, new_bak-1])
    if (new_last <= start) { fprintf(stderr, "disk too small\n"); return 1; }
    // 4K alignment: start must be 8-sector aligned, and partition end+1 must be 8-sector aligned.
    if (start % 8 != 0) { fprintf(stderr, "partition start %llu is not 4K aligned\n", (unsigned long long)start); return 1; }
    uint64_t new_end = ((new_last + 1) / 8) * 8 - 1;
    if (new_end < end) { fprintf(stderr, "refuse to shrink partition (end=%llu new=%llu)\n", (unsigned long long)end, (unsigned long long)new_end); return 1; }
    uint64_t new_size = new_end - start + 1;
    printf("device=%s total_sectors=%llu (%.2f GiB)\n", dev, (unsigned long long)total, (double)bytes / (1024.0*1024.0*1024.0));
    printf("old GPT: backup_lba=%llu last_usable=%llu\n", (unsigned long long)old_bak, (unsigned long long)old_last);
    printf("new GPT: backup_lba=%llu last_usable=%llu entries_lba=%llu\n", (unsigned long long)new_bak, (unsigned long long)new_last, (unsigned long long)(new_bak - ent_sectors));
    printf("part%d: start=%llu old_end=%llu new_end=%llu sectors=%llu bytes=%llu (%.2f GiB)\n",
           partno, (unsigned long long)start, (unsigned long long)end, (unsigned long long)new_end,
           (unsigned long long)new_size, (unsigned long long)(new_size * 512), (double)(new_size * 512) / (1024.0*1024.0*1024.0));
    printf("alignment: start%%8=%llu, (new_end+1)%%8=%llu (4K aligned)\n",
           (unsigned long long)(start % 8), (unsigned long long)((new_end + 1) % 8));
    if (dry) { printf("dry-run: no changes written\n"); return 0; }
    if (old_bak == new_bak && new_end == end) { printf("already at maximum\n"); return 0; }

    // Update partition entry end
    put64(pe + 40, new_end);
    uint32_t new_ecrc = crc32_calc(ents, ent_bytes);
    // Build new primary header
    uint8_t ph[512]; memcpy(ph, hdr, 512);
    put32(ph + 16, 0);
    put64(ph + 24, 1);
    put64(ph + 32, new_bak);
    put64(ph + 40, first);
    put64(ph + 48, new_last);
    put64(ph + 72, 2);
    put32(ph + 88, new_ecrc);
    put32(ph + 16, crc32_calc(ph, hsz));
    // Build new backup header
    uint8_t bh[512]; memset(bh, 0, sizeof(bh));
    memcpy(bh, ph, 92);
    put32(bh + 16, 0);
    put64(bh + 24, new_bak);
    put64(bh + 32, 1);
    put64(bh + 72, new_bak - ent_sectors);
    put32(bh + 88, new_ecrc);
    put32(bh + 16, crc32_calc(bh, hsz));

    // Write new backup entries and backup header first
    uint64_t new_bak_ent_lba = new_bak - ent_sectors;
    if (pwrite_full(fd, ents, ent_bytes, (off_t)new_bak_ent_lba * 512) != 0) { perror("write backup entries"); return 1; }
    if (pwrite_full(fd, bh, 512, (off_t)new_bak * 512) != 0) { perror("write backup header"); return 1; }
    // Write new primary entries and header
    if (pwrite_full(fd, ents, ent_bytes, (off_t)ent_lba * 512) != 0) { perror("write primary entries"); return 1; }
    if (pwrite_full(fd, ph, 512, 512) != 0) { perror("write primary header"); return 1; }
    // Clear stale old backup GPT if it was elsewhere and validates
    if (old_bak != new_bak && old_bak >= 34 && old_bak < total) {
        uint8_t oh[512];
        if (pread_full(fd, oh, 512, (off_t)old_bak * 512) == 0 && memcmp(oh, "EFI PART", 8) == 0) {
            uint64_t old_bak_ent_lba = old_bak - ent_sectors;
            for (uint32_t s = 0; s < ent_sectors; s++) {
                if (pwrite_full(fd, zero, 512, (off_t)(old_bak_ent_lba + s) * 512) != 0) { perror("clear old backup entries"); return 1; }
            }
            if (pwrite_full(fd, zero, 512, (off_t)old_bak * 512) != 0) { perror("clear old backup header"); return 1; }
            printf("cleared stale old backup GPT at lba=%llu\n", (unsigned long long)old_bak);
        }
    }
    if (fsync(fd) != 0) { perror("fsync"); return 1; }
    close(fd);
    printf("OK: GPT updated\n");
    return 0;
}
