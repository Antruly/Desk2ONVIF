/**
 * @file tests/encoder_backend_check.cpp
 * @brief `capture.encoder` 的后端名 → FFmpeg 编码器名映射，以及认识集合。
 *
 * 纯函数，**不需要 GPU、不需要真开编码器** —— 所以它能在任何机器上跑。
 * 真正"硬编能不能打开"只能上机验（`--selfcheck` + 实机 ffprobe），这一条
 * 管的是另一半：名字表本身不能漂，且"认识"与"能翻译"必须对同一组值成立。
 *
 * 编译（本机验证过）：
 *   g++ -std=c++17 -Isrc -Ithird_party/ffmpeg/include \
 *       tests/encoder_backend_check.cpp src/common/config.cpp \
 *       src/common/log.cpp src/encoder/x264_encoder.cpp \
 *       -Lthird_party/ffmpeg/lib -lavcodec -lavutil -lswscale
 *
 * （编码器实现只用到 `av_strerror`，链接那三个库即可；本机是 Linux 时
 *   用 mingw 交叉编译出 exe 来验链接，运行留到 Windows CI。）
 */
// 编码器后端映射的纯函数判据（不需要 FFmpeg / Windows）。
#include <cstdio>
#include <cstring>
#include <string>
#include "common/config.h"

namespace d2o {
char const* codec_name_for_encoder(std::string const& e);
}

int pass = 0, fail = 0;
void check(bool ok, char const* what) {
  if (ok) { ++pass; std::printf("[OK]   %s\n", what); }
  else { ++fail; std::printf("[FAIL] %s\n", what); }
}

int main() {
  check(std::strcmp(d2o::codec_name_for_encoder("auto"), "libx264") == 0, "auto → libx264");
  check(std::strcmp(d2o::codec_name_for_encoder("libx264"), "libx264") == 0, "libx264 → libx264");
  check(std::strcmp(d2o::codec_name_for_encoder("nvenc"), "h264_nvenc") == 0, "nvenc → h264_nvenc");
  check(std::strcmp(d2o::codec_name_for_encoder("qsv"), "h264_qsv") == 0, "qsv → h264_qsv");
  check(std::strcmp(d2o::codec_name_for_encoder("amf"), "h264_amf") == 0, "amf → h264_amf");
  check(std::strcmp(d2o::codec_name_for_encoder("mf"), "h264_mf") == 0, "mf → h264_mf");
  // 未知值落到软编（validate_config 会先把它改成 auto，这是第二道）
  check(std::strcmp(d2o::codec_name_for_encoder("bogus"), "libx264") == 0, "未知 → libx264（兜底）");
  check(std::strcmp(d2o::codec_name_for_encoder(""), "libx264") == 0, "空 → libx264");

  // is_known_encoder 与 codec_name_for_encoder 必须对同一组名字一致：
  // 认识的名字翻译后不能是 libx264（除了 libx264/auto 本身）。
  for (std::string const n : {"auto", "libx264", "nvenc", "qsv", "amf", "mf"}) {
    check(d2o::is_known_encoder(n), (n + " 是认识的").c_str());
  }
  check(!d2o::is_known_encoder("bogus"), "bogus 不认识");
  check(!d2o::is_known_encoder("NNVENC"), "大小写敏感：NNVENC 不认识");
  check(!d2o::is_known_encoder(""), "空串不认识（由 validate 改成 auto）");

  std::printf("----\n通过 %d 项，失败 %d 项。\n", pass, fail);
  return fail == 0 ? 0 : 1;
}
