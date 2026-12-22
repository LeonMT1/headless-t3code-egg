#define _GNU_SOURCE
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/statfs.h>
#include <sys/statvfs.h>
#include <sys/syscall.h>
#include <unistd.h>

__attribute__((constructor)) static void drop_preload(void) {
  if (strcmp(program_invocation_short_name, "t3") == 0) unsetenv("LD_PRELOAD");
}

static void limit(struct statfs *s) {
  const char *path = getenv("T3VM_DISK_FILE");
  unsigned long long total, used, size = s->f_frsize ? s->f_frsize : s->f_bsize;
  int saved = errno, found = 0;
  FILE *f;

  if (s->f_type == 0x01021994 || s->f_blocks == 0 || size == 0) return;
  if ((f = fopen(path ? path : "/run/t3vm/disk", "re"))) {
    found = fscanf(f, "%llu %llu", &total, &used) == 2;
    fclose(f);
  }
  errno = saved;
  if (!found || total == 0) return;
  total = total * 1024 / size;
  used = used * 1024 / size;
  unsigned long long left = total > used ? total - used : 0;
  if (total < s->f_blocks) s->f_blocks = total;
  if (left < s->f_bavail) s->f_bavail = left;
  s->f_bfree = s->f_bavail;
}

int statfs(const char *path, struct statfs *s) {
  int result = syscall(SYS_statfs, path, s);
  if (result == 0) limit(s);
  return result;
}

int statvfs(const char *path, struct statvfs *v) {
  struct statfs s;
  if (statfs(path, &s) != 0) return -1;
  memset(v, 0, sizeof *v);
  v->f_bsize = s.f_bsize;
  v->f_frsize = s.f_frsize ? s.f_frsize : s.f_bsize;
  v->f_blocks = s.f_blocks;
  v->f_bfree = s.f_bfree;
  v->f_bavail = s.f_bavail;
  v->f_files = s.f_files;
  v->f_ffree = v->f_favail = s.f_ffree;
  v->f_namemax = s.f_namelen;
  v->f_flag = s.f_flags & ~0x20;
  return 0;
}

int statfs64(const char *, struct statfs64 *) __attribute__((alias("statfs")));
int statvfs64(const char *, struct statvfs64 *) __attribute__((alias("statvfs")));
