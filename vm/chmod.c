#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

int fchmodat(int dir, const char *path, mode_t mode, int flags) {
  struct stat s;
  if (flags & ~AT_SYMLINK_NOFOLLOW) {
    errno = EINVAL;
    return -1;
  }
  if (flags) {
    if (syscall(SYS_newfstatat, dir, path, &s, AT_SYMLINK_NOFOLLOW) != 0) return -1;
    if (S_ISLNK(s.st_mode)) {
      errno = EOPNOTSUPP;
      return -1;
    }
  }
  return syscall(SYS_fchmodat, dir, path, mode);
}

int lchmod(const char *path, mode_t mode) { return fchmodat(AT_FDCWD, path, mode, AT_SYMLINK_NOFOLLOW); }
