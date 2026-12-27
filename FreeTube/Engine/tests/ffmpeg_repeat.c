// Runs the shipped ffmpeg function many times in one process, with failures in between.
#include "CFFmpegTool.h"
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#define RUN(want_ok, ...) do { char *a[] = {"ffmpeg","-nostdin","-y","-hide_banner","-loglevel","error",__VA_ARGS__,NULL}; \
    int n = 0; while (a[n]) n++; int r = ft_ffmpeg(n, a); \
    if ((r == 0) != want_ok) { printf("FAIL line %d exit %d\n", __LINE__, r); return 1; } runs++; } while (0)
int main(void) {
    int runs = 0;
    for (int i = 0; i < 25; i++) {
        RUN(1, "-i","v.mp4","-i","a.m4a","-c","copy","-map","0:v:0","-map","1:a:0","-movflags","+faststart","mux.mp4");
        RUN(0, "-i","missing.mp4","-c","copy","x.mp4");
        RUN(1, "-i","seg.ts","-c","copy","-bsf:a","aac_adtstoasc","-movflags","+faststart","remux.mp4");
        RUN(0, "-i","v.mp4","-c:v","no_such_codec","x.mp4");
        if (i % 5 == 0) RUN(1, "-i","a.m4a","-vn","-c:a","libmp3lame","-b:a","192k","out.mp3");
    }
    printf("PASS %d ffmpeg runs in one process\n", runs);
    return 0;
}
