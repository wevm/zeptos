// A workspace and the filesystem that its tools run on.
#ifndef ZEPTOS_WORKSPACE_H
#define ZEPTOS_WORKSPACE_H

#include "shim.h"

// The functions of a native host, with the contract that src/workspace/wasm.zig states for the imports
// `zw_fs_*`. Each takes the context that the host set last on the workspace whose call asks, so calls of
// several workspaces can run at once. No lock is held while one runs.
typedef struct {
  int32_t (*real_path)(void *ctx, const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
  int32_t (*stat)(void *ctx, const uint8_t *path, uint32_t len, uint32_t follow, uint8_t *out, uint32_t cap);
  int32_t (*read_link)(void *ctx, const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
  int32_t (*read)(void *ctx, const uint8_t *path, uint32_t len, uint64_t offset, uint32_t max, uint8_t *out, uint32_t cap);
  int32_t (*list)(void *ctx, const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
  int32_t (*make_path)(void *ctx, const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
  int32_t (*write_atomic)(void *ctx, const uint8_t *path, uint32_t len, const uint8_t *data, uint32_t data_len, uint8_t *out, uint32_t cap);
  int32_t (*remove)(void *ctx, const uint8_t *path, uint32_t len, uint8_t *out, uint32_t cap);
} zw_files;

// One thread at a time uses a workspace.
typedef struct zw_workspace {
  uint64_t box;
  const zw_files *files;
  void *ctx;
} zw_workspace;

// `zw_open` for a native host that passes its own functions. `files` must outlive the workspace.
zw_workspace *zw_open_on(const uint8_t *root, uint32_t len, const zw_files *files);

// Sets what the functions of `w` receive, until the next call of this function.
void zw_set_context(zw_workspace *w, void *ctx);

#endif
