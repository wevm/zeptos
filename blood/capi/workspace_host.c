// `zw_open` for a host that defines the `zw_fs_*` functions, as the Swift binding does. It has a file of
// its own, so a program that links the library and calls `zw_open_on` alone defines none of them.
#include "workspace.h"

extern int32_t zw_fs_real_path(const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
extern int32_t zw_fs_stat(const uint8_t *path, uint32_t len, uint32_t follow, uint8_t *out, uint32_t cap);
extern int32_t zw_fs_read_link(const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
extern int32_t zw_fs_read(const uint8_t *path, uint32_t len, uint64_t offset, uint32_t max, uint8_t *out, uint32_t cap);
extern int32_t zw_fs_list(const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
extern int32_t zw_fs_make_path(const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
extern int32_t zw_fs_write_atomic(const uint8_t *path, uint32_t len, const uint8_t *data, uint32_t data_len, uint8_t *out, uint32_t cap);
extern int32_t zw_fs_remove(const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);

static int32_t real_path(void *ctx, const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap) { (void)ctx; return zw_fs_real_path(path, len, out, cap); }
static int32_t stat(void *ctx, const uint8_t *path, uint32_t len, uint32_t follow, uint8_t *out, uint32_t cap) { (void)ctx; return zw_fs_stat(path, len, follow, out, cap); }
static int32_t read_link(void *ctx, const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap) { (void)ctx; return zw_fs_read_link(path, len, out, cap); }
static int32_t read_at(void *ctx, const uint8_t *path, uint32_t len, uint64_t offset, uint32_t max, uint8_t *out, uint32_t cap) { (void)ctx; return zw_fs_read(path, len, offset, max, out, cap); }
static int32_t list(void *ctx, const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap) { (void)ctx; return zw_fs_list(path, len, out, cap); }
static int32_t make_path(void *ctx, const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap) { (void)ctx; return zw_fs_make_path(path, len, out, cap); }
static int32_t write_atomic(void *ctx, const uint8_t *path, uint32_t len, const uint8_t *data, uint32_t data_len, uint8_t *out, uint32_t cap) { (void)ctx; return zw_fs_write_atomic(path, len, data, data_len, out, cap); }
static int32_t remove_file(void *ctx, const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap) { (void)ctx; return zw_fs_remove(path, len, out, cap); }

zw_workspace *zw_open(const uint8_t *root, uint32_t len) {
  static const zw_files files = {real_path, stat, read_link, read_at, list, make_path, write_atomic, remove_file};
  return zw_open_on(root, len, &files);
}
