#include <stdarg.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>

int prctl(int option, ...) {
  unsigned long a[4];
  va_list args;
  if (option == PR_SET_DUMPABLE) return 0;
  va_start(args, option);
  for (int i = 0; i < 4; i++) a[i] = va_arg(args, unsigned long);
  va_end(args);
  return syscall(SYS_prctl, option, a[0], a[1], a[2], a[3]);
}
