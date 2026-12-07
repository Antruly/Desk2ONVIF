#pragma once

/**
 * @file src/encoder/video_encoder.h
 * @brief H.264 编码（软编 libx264 / 硬编 nvenc·qsv·amf·mf）。
 *
 * 参数是按"给 NVR 看的实时流"选的，不是按"压得越小越好"选的：
 *
 *   preset=ultrafast     录制的是桌面，CPU 还要留给别的活；而且桌面内容
 *                        （文字、窗口边缘）在 slow preset 下收益很小
 *   tune=zerolatency     关掉前瞻和 B 帧排队，编完立刻出包。这一项对 RTSP 是
 *                        硬需求 —— 有帧重排就有额外的缓冲延迟
 *   bframes=0            同上，且 B 帧会让 RTP 的时间戳需要重排
 *   gop = fps * 2        关键帧太稀，NVR 断线重连要等很久才出画；太密则码率飙升
 *
 * 输出格式是 Annex-B（x264 的原生输出），SPS/PPS 走 extradata —— Phase 2 的
 * SDP 里那个 sprop-parameter-sets 就是从这里取的。
 *
 * ## 硬件编码（issue #1）
 *
 * `EncoderConfig::encoder` 选后端。**默认 `auto`：先试 libx264** ——
 * 软件编码器在每个平台上都真的存在，而硬件编码"注册了但打不开"是常态
 * （没有对应 GPU、驱动太旧、DLL 缺依赖）。自动选硬编的话，一台没有 NVENC 的
 * 机器会在第一次开编码器时失败，而失败点在采集管线深处，用户看到的是
 * "没有画面"。所以 auto 的语义是"软编，除非用户明确要硬编"。
 *
 * 显式给了硬编后端而它打不开时，**仍然回退 libx264** 并在 `open() 的 err/日志`
 * 里说清楚 —— 一个打不开的编码器不该让整台摄像机上不了线。
 *
 * 像素格式按编码器挑：qsv / mf 只吃 NV12，nvenc / amf 两种都行；选不出来时
 * 退回 YUV420P 让 `avcodec_open2` 自己拒绝（那句错误比猜一个更可信）。
 */

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

#include "capture/frame.h"

struct AVCodecContext;
struct AVFrame;
struct AVPacket;
struct SwsContext;

namespace d2o {

struct EncoderConfig {
  int width = 0;
  int height = 0;
  int fps = 30;
  int bitrate_kbps = 4000;
  int gop_seconds = 2;          ///< 关键帧间隔（秒），实际值是 fps * 这个数
  std::string preset = "ultrafast";
  std::string tune = "zerolatency";
  std::string profile = "main"; ///< baseline | main | high
  /// 编码线程数。<= 0 表示按"延迟优先"自动选（封顶 6，见 x264_encoder.cpp
  /// 里那段说明）—— **不要**直接用 x264 的 auto，那会取 核数*1.5，
  /// 帧级并行下等于同等的帧数延迟。
  int threads = 0;
  bool global_header = true;    ///< SPS/PPS 放 extradata（MP4 需要）；RTSP 另有安排

  /// 编码后端：`auto` / `libx264` / `nvenc` / `qsv` / `amf` / `mf`。
  ///
  /// `auto` = 软编。理由见文件头「硬件编码」那段：硬编"注册了但打不开"是常态，
  /// 而打开失败发生在采集管线深处，症状是"没有画面"。
  ///
  /// 其余四个是**明确要求**：打不开时回退 libx264 并说清楚（不会静默跑软编而
  /// 让人以为在用 GPU）。
  std::string encoder = "auto";

  int gop_size() const { return fps > 0 && gop_seconds > 0 ? fps * gop_seconds : 0; }
};

/// 把配置里的后端名翻译成 FFmpeg 的编码器名（`libx264` → `h264_nvenc` …）。
/// `auto` / 空串返回 `libx264`。**不做可用性检查** —— 那是 `open()` 的事。
///
/// 「哪些名字算认识」的判定在配置层（`d2o::is_known_encoder`，见
/// `common/config.h`）—— 那里要在 `validate_config` 里把打错的名字报出来，
/// 而配置层不该反过来依赖编码器层。
char const* codec_name_for_encoder(std::string const& encoder);

/// 编码产出的一个包。回调返回后包即失效，要用就得自己拷走/写出。
using PacketSink = std::function<void(AVPacket& pkt)>;

class X264Encoder {
 public:
  X264Encoder() = default;
  ~X264Encoder();

  X264Encoder(X264Encoder const&) = delete;
  X264Encoder& operator=(X264Encoder const&) = delete;

  bool open(EncoderConfig const& cfg, std::string& err);
  void close();
  bool is_open() const { return ctx_ != nullptr; }

  /// 把一帧 BGRA 编码成 0..n 个包（bframes=0 时是 1 个）。
  /// pts 用帧序号，时基是 1/fps。
  ///
  /// **输入尺寸不必等于 `EncoderConfig::width/height`** —— 不相等时由 swscale
  /// 缩放，子码流就是这么做的（同一个 2880x1920 的 BGRA，主编码器的目标是
  /// 2880x1920、子编码器的目标是 540x360）。尺寸比例一旦定下就不能再变，
  /// 变了会返回 false 并说明原因（那意味着显示器换了分辨率，得重开会话）。
  ///
  /// @param content_changed  像素是否与上一次不同。桌面静止时传 false，
  ///        编码器会**跳过 BGRA→YUV 的整帧转换**，直接复用上次的 YUV 缓冲 ——
  ///        1080p 一次转换约 4 ms，静止桌面（很常见）能省下这部分 CPU。
  ///        传 false 之前必须至少成功编码过一次 changed=true 的帧。
  bool encode(BgraFrame const& src, std::int64_t pts, bool content_changed,
              PacketSink const& sink, std::string& err);

  /// 冲刷编码器里剩下的帧。停止录制前必须调，否则最后几帧会丢。
  bool flush(PacketSink const& sink, std::string& err);

  /// 底层 FFmpeg 上下文。给封装器读流参数用（Mp4Writer 从它身上取 codecpar）。
  /// 除了"把参数拷走"之外不要拿它做别的 —— 编码器的状态归本类管。
  AVCodecContext const* codec_context() const { return ctx_; }

  /// 实际打开的编码器名（`libx264` / `h264_nvenc` …）。
  ///
  /// **不是配置里那个名字** —— 硬编找不到/打不开时会回退 libx264，这里报的是
  /// 真的在用的那个。日志、`--selfcheck` 和"到底吃的是 CPU 还是 GPU"都应该
  /// 以它为准。
  std::string const& codec_name() const { return codec_name_; }

  /// 配置要了硬编、实际却回退到了软编。
  bool fell_back_to_software() const { return fell_back_; }

  /// Annex-B 形式的 SPS/PPS（取自 libx264 的 extradata）。Phase 2 的 SDP 要用。
  std::vector<std::uint8_t> const& extradata() const { return extradata_; }

  /// 诊断用。
  std::uint64_t packets_out() const { return packets_out_; }
  std::uint64_t bytes_out() const { return bytes_out_; }
  std::uint64_t keyframes_out() const { return keyframes_out_; }

 private:
  bool receive_all(PacketSink const& sink, std::string& err);

  AVCodecContext* ctx_ = nullptr;
  AVFrame* frame_ = nullptr;
  AVPacket* pkt_ = nullptr;
  SwsContext* sws_ = nullptr;
  int sws_w_ = 0;
  int sws_h_ = 0;
  /// 第一帧的源尺寸。**记的是源，不是目标** —— 目标尺寸在 cfg_ 里，两者不等
  /// 是正常的（缩放），而源尺寸中途变了才是故障。拿它和 `ctx_->width/height`
  /// 比会把"配了一个缩放的编码器"误判成"分辨率变了"。
  int src_w_ = 0;
  int src_h_ = 0;
  bool have_converted_ = false;  ///< frame_ 里是否已经有有效的 YUV
  /// 实际在用的编码器名（`codec_name_for_encoder` 的结果，或回退后的 libx264）。
  std::string codec_name_ = "libx264";
  /// 配置要了硬编、实际回退了软编。日志已经说过一次，这里留着给调用方判断
  /// （比如 ONVIF 的 `GetVideoEncoderConfigurations` 不该报一个假的 `H264` 编码
  /// 器名，或者状态页要显示"当前：软件编码"）。
  bool fell_back_ = false;
  EncoderConfig cfg_{};
  std::vector<std::uint8_t> extradata_;
  std::uint64_t packets_out_ = 0;
  std::uint64_t bytes_out_ = 0;
  std::uint64_t keyframes_out_ = 0;
};

}  // namespace d2o
