#include "CFFmpegTool.h"

extern int freetube_ffmpeg_main(int argc, char **argv);

int ft_ffmpeg(int argc, char **argv) { return freetube_ffmpeg_main(argc, argv); }
