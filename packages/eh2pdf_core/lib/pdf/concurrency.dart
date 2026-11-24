import 'dart:io';
import 'dart:math' as math;

/// Independent limits for archive writers, CPU-intensive page work, and pages
/// buffered by one writer. The page workers are shared by all active archives.
class PdfConcurrency {
  const PdfConcurrency._(
      this.mobile, this.maxPacks, this.pageWorkers, this.pageWindow);

  factory PdfConcurrency.forDevice({
    required bool android,
    required int processors,
    int? memoryMiB,
    bool lowRam = false,
  }) {
    final cores = math.max(1, processors - 1);
    if (!android) {
      final workers = math.min(8, cores);
      return PdfConcurrency._(false, 16, workers, math.min(4, workers));
    }
    final memoryLimit = lowRam || (memoryMiB != null && memoryMiB <= 3072)
        ? 1
        : memoryMiB != null && memoryMiB >= 6144
            ? 4
            : 2;
    final workers = math.min(cores, memoryLimit);
    return PdfConcurrency._(true, workers, workers, math.min(2, workers));
  }

  static PdfConcurrency current = PdfConcurrency.forDevice(
      android: Platform.isAndroid, processors: Platform.numberOfProcessors);

  final bool mobile;
  final int maxPacks;
  final int pageWorkers;
  final int pageWindow;

  int effectivePacks(int requested) => requested.clamp(1, maxPacks);
}

int effectivePdfPackConcurrency(int configured, {bool? android}) {
  final current = PdfConcurrency.current;
  final policy = android == null || android == current.mobile
      ? current
      : PdfConcurrency.forDevice(
          android: android, processors: Platform.numberOfProcessors);
  return policy.effectivePacks(configured);
}
