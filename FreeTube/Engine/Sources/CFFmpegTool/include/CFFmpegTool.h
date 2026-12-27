#ifndef CFFMPEGTOOL_H
#define CFFMPEGTOOL_H

/// The ffmpeg command-line tool as a function (see scripts/build-ffmpeg.sh).
/// Not re-entrant: run one call at a time.
int ft_ffmpeg(int argc, char **argv);

#endif
