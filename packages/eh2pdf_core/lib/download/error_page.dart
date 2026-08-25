/// 下载字节 → EH 错误页识别(移植自 JHenTai 的 EHImageExceptionMatcher)。
/// 匹配顺序敏感:更具体的模式在前;未命中且非图片内容 → 服务器错误兜底。
library;

import '../exceptions.dart';

class EHImageExceptionMatcher {
  static final List<
      ({
        String pattern,
        EHImageExceptionType type,
        String message,
        EHImageExceptionAfterOperation operation,
      })> _matchers = [
    (
      pattern:
          'Downloading original files of this gallery during peak hours requires GP, and you do not have enough.',
      type: EHImageExceptionType.peakHours,
      message: '高峰时段下载该图廊原图需要 GP,当前 GP 不足(可改归档模式或等待低峰时段)',
      operation: EHImageExceptionAfterOperation.pause,
    ),
    (
      pattern:
          'Downloading original files of this gallery requires GP, and you do not have enough.',
      type: EHImageExceptionType.oldGallery,
      message: '下载该图廊原图需要 GP,当前 GP 不足',
      operation: EHImageExceptionAfterOperation.pause,
    ),
    (
      pattern:
          'You have reached the image limit, and do not have sufficient GP to buy a download quota.',
      type: EHImageExceptionType.exceedLimit,
      message: '已达到图片配额上限,且 GP 不足以购买下载配额',
      operation: EHImageExceptionAfterOperation.pauseAll,
    ),
    (
      pattern: 'Invalid token',
      type: EHImageExceptionType.invalidToken,
      message: '图片 token 失效,需重新解析图廊',
      operation: EHImageExceptionAfterOperation.reParse,
    ),
    (
      pattern: 'Invalid request',
      type: EHImageExceptionType.serverError,
      message: '站点拒绝了请求(Invalid request),稍后重试',
      operation: EHImageExceptionAfterOperation.reParse,
    ),
    (
      pattern: 'An error has occurred',
      type: EHImageExceptionType.serverError,
      message: '站点返回错误页(An error has occurred),稍后重试',
      operation: EHImageExceptionAfterOperation.reParse,
    ),
  ];

  /// 识别 EH 错误页;空内容 → blankImage;未命中任何模式 → 兜底 serverError+pause
  /// (与 JHenTai 一致,调用方仅在"字节非图片"时才应调用本方法)。
  static EHImageException match(String imageFileData) {
    if (imageFileData.isEmpty) {
      return EHImageException(
        type: EHImageExceptionType.blankImage,
        message: '图片响应为空',
        operation: EHImageExceptionAfterOperation.reParse,
      );
    }
    // 归一化(小写 + 空白压缩)后匹配,避免站点文案大小写/换行导致的漏判
    final normalized =
        imageFileData.replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
    for (final m in _matchers) {
      if (normalized.contains(m.pattern.toLowerCase())) {
        return EHImageException(
          type: m.type,
          message: m.message,
          operation: m.operation,
        );
      }
    }
    return EHImageException(
      type: EHImageExceptionType.serverError,
      message: '站点返回了非图片内容(疑似错误页或风控页)',
      operation: EHImageExceptionAfterOperation.pause,
    );
  }
}
