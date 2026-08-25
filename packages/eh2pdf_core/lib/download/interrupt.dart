/// 下载中断信号(取消/暂停均立即中止在途请求)。
///
/// 触发方式:任务级 CancelToken 取消(coordinator 在 cancel/pause 时先设
/// 标志位再取消 token),各下载通道(direct 图片 / AAH / 官方归档)在
/// DioExceptionType.cancel 或流循环中检测后抛出本信号;
/// coordinator 的 catch 按 _cancelRequested/_pauseRequested 标志收尾
/// (对应取消/暂停)。已下载字节保存在 .part 文件中,恢复后断点续传
/// (与 JHenTai cancelToken + 部分文件保留语义一致)。
library;

class DownloadInterrupt implements Exception {
  const DownloadInterrupt();

  @override
  String toString() => 'DownloadInterrupt';
}
