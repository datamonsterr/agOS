// For setup/test-boot.py: the folder $FULL_DIR has space for $FULL_BYTES. A real small partition needs root.
#define _GNU_SOURCE
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static long used(const char *dir) {
  long sum = 0;
  DIR *d = opendir(dir);
  for (struct dirent *e; d && (e = readdir(d));) {
    char path[4096];
    struct stat s;
    if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
    snprintf(path, sizeof path, "%s/%s", dir, e->d_name);
    if (lstat(path, &s) == 0) sum += S_ISDIR(s.st_mode) ? used(path) : s.st_size;
  }
  if (d) closedir(d);
  return sum;
}

ssize_t write(int fd, const void *data, size_t size) {
  static ssize_t (*real)(int, const void *, size_t);
  char link[64], path[4096] = "";
  const char *dir = getenv("FULL_DIR");
  if (!real) real = dlsym(RTLD_NEXT, "write");
  snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
  if (dir && readlink(link, path, sizeof path - 1) > 0 && !strncmp(path, dir, strlen(dir)) &&
      used(dir) + (long)size > atol(getenv("FULL_BYTES"))) {
    errno = ENOSPC;
    return -1;
  }
  return real(fd, data, size);
}
