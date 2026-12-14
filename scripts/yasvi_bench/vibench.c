/*
 * vibench: run one editor session with its keys read from a file, on YasOS,
 * and report what it cost.  Built by scripts/yasvi_bench.py with the cross
 * tcc and put in the image's romfs.
 *
 *   vibench NAME KEYS OUT PROGRAM [ARGS...]
 *
 * stdin is KEYS, stdout and stderr go to OUT.  Prints one line
 *
 *   VB NAME rc=R ns=N used_before=U peak=P
 *
 * where ns is CLOCK_MONOTONIC across vfork..waitpid (under the board model
 * the kernel clock is the modeled RP2350 clock, so this is board time), and
 * peak is the process pool's high-water mark during the run (/proc/mempeak:
 * reading it clears the mark down to the current occupancy, so the first read
 * starts the window).  Then the child's own /proc/PID/maps lines (its image
 * sections), read while it runs:
 *
 *   VBMAP <maps line>
 */
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* The used bytes and the peak come from one read (the read clears the peak). */
static void mempeak(long* used, long* peak) {
  char buf[128];
  *used = *peak = -1;
  int fd = open("/proc/mempeak", O_RDONLY);
  if (fd < 0) {
    return;
  }
  int n = (int)read(fd, buf, sizeof(buf) - 1);
  close(fd);
  if (n <= 0) {
    return;
  }
  buf[n] = 0;
  const char* p = strstr(buf, "process_peak_bytes ");
  if (p) {
    *peak = atol(p + 19);
  }
  p = strstr(buf, "process_used_bytes ");
  if (p) {
    *used = atol(p + 19);
  }
}

static long long now_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (long long)ts.tv_sec * 1000000000LL + ts.tv_nsec;
}

/* The child's maps, once its image is mapped: lines naming the program. */
static char maps_text[4096];
static int maps_len;

static void grab_maps(pid_t pid, const char* name) {
  char path[32];
  snprintf(path, sizeof(path), "/proc/%d/maps", (int)pid);
  for (int tries = 0; tries < 200; ++tries) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
      return;
    }
    int n = (int)read(fd, maps_text, sizeof(maps_text) - 1);
    close(fd);
    if (n > 0) {
      maps_text[n] = 0;
      if (strstr(maps_text, name) != NULL || strstr(maps_text, "libncurses") != NULL) {
        maps_len = n;
        return;
      }
    }
    struct timespec pause = {0, 1000000};
    nanosleep(&pause, NULL);
  }
}

int main(int argc, char** argv) {
  if (argc < 5) {
    fprintf(stderr, "usage: vibench NAME KEYS OUT PROGRAM [ARGS...]\n");
    return 2;
  }
  const char* name = argv[1];
  const char* keys = argv[2];
  const char* out = argv[3];
  const char* base = strrchr(argv[4], '/');
  base = base ? base + 1 : argv[4];

  long used_before, ignored;
  mempeak(&used_before, &ignored); /* starts the window */
  long long t0 = now_ns();
  pid_t pid = vfork();
  if (pid == 0) {
    int in = open(keys, O_RDONLY);
    int o = open(out, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (in < 0 || o < 0) {
      _exit(126);
    }
    dup2(in, 0);
    dup2(o, 1);
    dup2(o, 2);
    execv(argv[4], &argv[4]);
    _exit(127);
  }
  if (pid < 0) {
    perror("vfork");
    return 1;
  }
  grab_maps(pid, base);
  int status = 0;
  waitpid(pid, &status, 0);
  long long t1 = now_ns();
  long used_after, peak;
  mempeak(&used_after, &peak);

  printf("VB %s rc=%d ns=%lld used_before=%ld peak=%ld used_after=%ld\n", name,
         WIFEXITED(status) ? WEXITSTATUS(status) : -1, t1 - t0, used_before, peak,
         used_after);
  for (char* line = strtok(maps_text, "\n"); line != NULL && maps_len > 0;
       line = strtok(NULL, "\n")) {
    /* The program (named by its module, not its file) and libncurses: libc
     * and libm are shared with everything else that runs. */
    if (strncmp(line, "libc.so", 7) != 0 && strncmp(line, "libm.so", 7) != 0) {
      printf("VBMAP %s\n", line);
    }
  }
  return 0;
}
