#!/bin/bash
# Builds FFmpeg + LAME into one static library that exposes the ffmpeg tool as a function.
#
#   build-ffmpeg.sh ios  <output folder>   iPhone + simulator (arm64), wrapped in FFmpeg.xcframework
#   build-ffmpeg.sh host <output folder>   same code for this computer, for the tests
set -euo pipefail

FFMPEG_TAG=n9.1
FFMPEG_COMMIT=74e4393595cf2b5857f0da925c4e0dd74ea306e5
LAME_URL=https://archive.ubuntu.com/ubuntu/pool/main/l/lame/lame_3.100.orig.tar.gz
LAME_SHA256=ddfe36cab873794038ae2c1210557ad34857a4b6bdc515785d1da9e175b1da1e
MIN_IOS=17.0

TARGET=$1
mkdir -p "$2"; OUT=$(cd "$2" && pwd)

if [ "$TARGET" = ios ]; then
  bash "$0" iphoneos "$OUT"
  bash "$0" iphonesimulator "$OUT"
  rm -rf "$OUT/FFmpeg.xcframework"
  xcodebuild -create-xcframework -library "$OUT/iphoneos/libFFmpeg.a" \
    -library "$OUT/iphonesimulator/libFFmpeg.a" -output "$OUT/FFmpeg.xcframework"
  rm -rf "$OUT/iphoneos" "$OUT/iphonesimulator" "$OUT"/ffmpeg-build-*
  exit
fi
WORK=${WORK_DIR:-$OUT/ffmpeg-build-$TARGET}
JOBS=$(getconf _NPROCESSORS_ONLN)
mkdir -p "$WORK"; cd "$WORK"

if [ "$TARGET" != host ]; then
  SDK=$(xcrun --sdk "$TARGET" --show-sdk-path)
  CC=$(xcrun --sdk "$TARGET" -f clang); export CC
  TRIPLE=arm64-apple-ios$MIN_IOS
  [ "$TARGET" = iphonesimulator ] && TRIPLE=$TRIPLE-simulator
  FLAGS="-target $TRIPLE -isysroot $SDK"
  LAME_ARGS=(--host=aarch64-apple-darwin)
  FF_ARGS=(--enable-cross-compile --target-os=darwin --arch=arm64 --sysroot="$SDK"
           --enable-videotoolbox --enable-audiotoolbox --enable-securetransport
           --enable-encoder=h264_videotoolbox)
else
  FLAGS="-fPIC"; LAME_ARGS=(); FF_ARGS=(--enable-pic --disable-x86asm)
fi

# --- LAME (MP3 encoder) ---
if [ ! -f lame/lib/libmp3lame.a ]; then
  curl -fsSL --retry 3 -o lame.tar.gz "$LAME_URL"
  echo "$LAME_SHA256  lame.tar.gz" | shasum -a 256 -c -
  rm -rf lame-src && mkdir lame-src && tar xzf lame.tar.gz -C lame-src --strip-components 1
  # LAME lists a symbol it doesn't define; newer linkers reject that.
  sed -i.bak '/lame_init_old/d' lame-src/include/libmp3lame.sym
  (cd lame-src && CFLAGS="$FLAGS -O2 -Wno-implicit-function-declaration" LDFLAGS="$FLAGS" \
    ./configure ${LAME_ARGS[@]+"${LAME_ARGS[@]}"} --prefix="$WORK/lame" --disable-shared --enable-static \
      --disable-frontend --disable-decoder --disable-gtktest >/dev/null
   make -j"$JOBS" >/dev/null && make install >/dev/null)
fi

# --- FFmpeg ---
if [ ! -d ffmpeg-src/.git ]; then
  rm -rf ffmpeg-src
  git clone -q --depth 1 -b "$FFMPEG_TAG" "${FFMPEG_REPO:-https://github.com/FFmpeg/FFmpeg}" ffmpeg-src
fi
cd ffmpeg-src
[ "$(git rev-parse HEAD)" = "$FFMPEG_COMMIT" ] || { echo "Unexpected FFmpeg commit" >&2; exit 1; }
git checkout -q -- fftools Makefile

# Turn main() into a function that can run again and again: the tool cleans up after itself since
# FFmpeg 7, but leaves its counters and option values behind.
perl -0pi -e 's/\nint main\(int argc, char \*\*argv\)\n/\nint freetube_ffmpeg_main(int argc, char **argv);\nint freetube_ffmpeg_main(int argc, char **argv)\n/' fftools/ffmpeg.c
perl -0pi -e 's/(\n    BenchmarkTimeStamps ti;\n)/$1\n    freetube_reset_state();\n/' fftools/ffmpeg.c
perl -0pi -e 's/(\nint freetube_ffmpeg_main\(int argc, char \*\*argv\);)/\nvoid freetube_reset_options(void);\nstatic void freetube_reset_state(void)\n{\n    nb_input_files = nb_output_files = nb_filtergraphs = nb_decoders = 0;\n    received_sigterm = received_nb_signals = ffmpeg_exited = 0;\n    atomic_store(&transcode_init_done, 0);\n    atomic_store(&nb_output_dumped, 0);\n    copy_ts_first_pts = AV_NOPTS_VALUE;\n    vstats_file = NULL;\n    freetube_reset_options();\n}\n$1/' fftools/ffmpeg.c
cat >> fftools/ffmpeg_opt.c <<'C'

void freetube_reset_options(void);
void freetube_reset_options(void)
{
    filter_hw_device = NULL;
    dts_delta_threshold = 10; dts_error_threshold = 3600*30; frame_drop_threshold = 0;
    do_benchmark = do_benchmark_all = do_hex_dump = do_pkt_dump = 0;
    copy_ts = start_at_zero = debug_ts = exit_on_error = abort_on_flags = 0;
    copy_tb = -1; print_stats = -1; stdin_interaction = 1; max_error_rate = 2.0/3;
    filter_complex_nbthreads = filter_buffered_frames = 0;
    vstats_version = 2; print_graphs = 0; auto_conversion_filters = 1; stats_period = 500000;
    file_overwrite = no_file_overwrite = 0;
    ignore_unknown_streams = copy_unknown_streams = recast_media = 0;
}
C
grep -q 'freetube_reset_state();' fftools/ffmpeg.c && ! grep -q '^int main' fftools/ffmpeg.c || { echo "Patch failed" >&2; exit 1; }
printf '\nfreetube-objs: $(OBJS-ffmpeg)\n\t@echo $(OBJS-ffmpeg) > freetube-objs.txt\n' >> Makefile

./configure --prefix="$WORK/ffmpeg" --cc="${CC:-cc}" \
  --extra-cflags="$FLAGS -I$WORK/lame/include" --extra-ldflags="$FLAGS -L$WORK/lame/lib" \
  --disable-shared --enable-static --disable-debug --disable-doc --disable-autodetect --enable-small \
  --disable-ffplay --disable-ffprobe --disable-avdevice \
  --disable-encoders --enable-encoder=aac,libmp3lame,mjpeg,png,pcm_s16le,mov_text,srt,webvtt \
  --enable-libmp3lame --enable-zlib "${FF_ARGS[@]}" > configure.log || { tail -30 configure.log ffbuild/config.log >&2; exit 1; }
make -j"$JOBS" libavcodec/libavcodec.a libavformat/libavformat.a libavfilter/libavfilter.a \
  libavutil/libavutil.a libswscale/libswscale.a libswresample/libswresample.a freetube-objs > make.log 2>&1 \
  || { tail -40 make.log >&2; exit 1; }

LIBS="libavcodec/libavcodec.a libavformat/libavformat.a libavfilter/libavfilter.a libavutil/libavutil.a libswscale/libswscale.a libswresample/libswresample.a"
if [ "$TARGET" != host ]; then
  for need in H264_VIDEOTOOLBOX_ENCODER SECURETRANSPORT LIBMP3LAME_ENCODER HTTPS_PROTOCOL; do
    cat config.h config_components.h | grep -q "define CONFIG_$need 1" || { echo "Missing $need" >&2; exit 1; }
  done
  mkdir -p "$OUT/$TARGET"
  # shellcheck disable=SC2046,SC2086
  xcrun libtool -static -no_warning_for_no_symbols -o "$OUT/$TARGET/libFFmpeg.a" \
    $LIBS $(cat freetube-objs.txt) "$WORK/lame/lib/libmp3lame.a"
else
  # shellcheck disable=SC2046,SC2086
  ld -r -o "$WORK/ffmpeg-host.o" $(cat freetube-objs.txt) --whole-archive $LIBS --no-whole-archive "$WORK/lame/lib/libmp3lame.a"
  cp "$WORK/ffmpeg-host.o" "$OUT/"
fi
echo "FFmpeg $FFMPEG_TAG ready for $TARGET"
