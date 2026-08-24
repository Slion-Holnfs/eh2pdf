/// 类型化异常模型(移植自 JHenTai 的 EHParseException / EHSiteException /
/// EHImageException):让 coordinator 能按"站点错误"语义决定暂停单个/全部任务。
library;

/// 站点级错误(响应内容/状态码分类,移植自 eh_request.dart 的
/// _convertExceptionIfGalleryDeleted / _emitEHExceptionIfFailed)。
enum EHSiteExceptionType {
  cloudflare,
  blankBody,
  banned,
  exceedLimit,
  galleryDeleted,
  internalError,
  ehServerError,
}

class EHSiteException implements Exception {
  EHSiteException({
    required this.type,
    required this.message,
    this.referLink,
    this.shouldPauseAllDownloadTasks = true,
  });

  final EHSiteExceptionType type;
  final String message;
  final String? referLink;

  /// true 时(配额类错误)应暂停全部任务,避免继续空耗请求被风控。
  final bool shouldPauseAllDownloadTasks;

  @override
  String toString() => message;
}

/// 页面解析错误(移植自 EHParseException)。
enum EHParseExceptionType {
  exceedLimit,
  unsupportedImagePageStyle,
  tagSetExceedLimit,
  getMetaDataFailed,
}

class EHParseException implements Exception {
  EHParseException({
    required this.type,
    required this.message,
    this.shouldPauseAllDownloadTasks = true,
  });

  final EHParseExceptionType type;
  final String message;
  final bool shouldPauseAllDownloadTasks;

  @override
  String toString() => message;
}

/// 图片内容错误:下载到的是 EH 错误页而非图片(移植自 EHImageException)。
enum EHImageExceptionType {
  blankImage,
  peakHours,
  oldGallery,
  exceedLimit,
  invalidToken,
  serverError,
}

/// 错误后的处理建议(与 JHenTai 一致):重解析 / 暂停本任务 / 暂停全部任务。
enum EHImageExceptionAfterOperation { reParse, pause, pauseAll }

class EHImageException implements Exception {
  EHImageException({
    required this.type,
    required this.message,
    required this.operation,
  });

  final EHImageExceptionType type;
  final String message;
  final EHImageExceptionAfterOperation operation;

  @override
  String toString() => message;
}
